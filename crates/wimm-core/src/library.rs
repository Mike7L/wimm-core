//! Reads the note library: one note per file in `Recordings`, with its sidecar.
//!
//! Read-only. The rules follow the Swift reader (`FileRepository`, `NoteContent`,
//! `RecallNote`): derived files fold into their note, a text note's body is its
//! file, any other note's body comes from the sidecar.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

use anyhow::{Context, Result};
use chrono::{DateTime, Local};
use md5::{Digest, Md5};

use crate::identity::date_from_file_name;
use crate::store::{
    extension_lowercased, file_base, is_sidecar_name, preview_image_session_base, sidecar_base,
    strip_derived_audio_suffix, Store, AUDIO_EXTENSIONS, IMAGE_EXTENSIONS, TEXT_EXTENSIONS,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoteKind {
    Audio,
    Text,
    Pdf,
    Image,
    Document,
}

impl NoteKind {
    pub fn of(path: &Path) -> NoteKind {
        let ext = extension_lowercased(path);
        let ext = ext.as_str();
        if AUDIO_EXTENSIONS.contains(&ext) {
            NoteKind::Audio
        } else if ext == "pdf" {
            NoteKind::Pdf
        } else if IMAGE_EXTENSIONS.contains(&ext) {
            NoteKind::Image
        } else if TEXT_EXTENSIONS.contains(&ext) {
            NoteKind::Text
        } else {
            NoteKind::Document
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            NoteKind::Audio => "audio",
            NoteKind::Text => "text",
            NoteKind::Pdf => "pdf",
            NoteKind::Image => "image",
            NoteKind::Document => "document",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Note {
    /// Stable id: MD5 of the path relative to the library, printed as a UUID
    /// (the Swift `URL.stableUUID`), so both implementations cite the same id.
    pub id: String,
    pub path: PathBuf,
    pub file_name: String,
    pub kind: NoteKind,
    /// When the thing was made: from the file name, else the sidecar, else the file.
    pub date: DateTime<Local>,
    /// When the file or its sidecar last changed.
    pub updated: DateTime<Local>,
    pub title: Option<String>,
    pub summary: Option<String>,
    /// The body: the file itself for a text note, else the transcript or document text.
    pub text: String,
    /// Text heard while recording, when it differs from the body.
    pub live_text: Option<String>,
    /// Text read off an image or scan, when it is not already the body.
    pub ocr_text: Option<String>,
    pub duration: Option<f64>,
    /// `speech`, `no_speech`, `failed`, … as the transcription stored it.
    pub speech: Option<String>,
    pub device: Option<String>,
    pub audio_input: Option<String>,
    pub recording_id: Option<String>,
    pub location: Option<(f64, f64)>,
}

impl Note {
    /// Characters of readable text: for audio only a real transcript counts.
    pub fn chars(&self) -> usize {
        if self.kind == NoteKind::Audio && self.speech.as_deref().is_some_and(|s| s != "speech") {
            return 0;
        }
        self.text.chars().count()
    }

    /// Nothing worth reading: a silent, skipped or failed recording, or audio with no text.
    pub fn is_empty(&self) -> bool {
        if self.speech.as_deref().is_some_and(|s| s != "speech") {
            return true;
        }
        self.kind == NoteKind::Audio && self.chars() == 0
    }
}

pub fn stable_id(store: &Store, path: &Path) -> String {
    let rel = canonical_legacy_note_path(&store.relative_path(path));
    let digest = Md5::digest(rel.as_bytes());
    uuid::Uuid::from_bytes(digest.into()).hyphenated().to_string().to_uppercase()
}

/// Restores the legacy `Recordings/recording_YYYY-MM-DDTHH:MM:SSZ...` spelling
/// before MD5 hashing so migrated files keep the exact Swift `stableUUID`.
fn canonical_legacy_note_path(rel_path: &str) -> String {
    let Some(name) = rel_path.strip_prefix("Recordings/") else {
        return rel_path.to_string();
    };
    if name.contains('/') || !name.starts_with("recording_") {
        return rel_path.to_string();
    }
    let bytes = name.as_bytes();
    if bytes.len() < 30 {
        return rel_path.to_string();
    }
    if bytes.len() > 30 && bytes[30] != b'.' && bytes[30] != b'_' {
        return rel_path.to_string();
    }
    let s = &bytes[10..30];
    let valid = s[0..4].iter().all(u8::is_ascii_digit)
        && s[4] == b'-'
        && s[5..7].iter().all(u8::is_ascii_digit)
        && s[7] == b'-'
        && s[8..10].iter().all(u8::is_ascii_digit)
        && s[10] == b'T'
        && s[11..13].iter().all(u8::is_ascii_digit)
        && s[13] == b'-'
        && s[14..16].iter().all(u8::is_ascii_digit)
        && s[16] == b'-'
        && s[17..19].iter().all(u8::is_ascii_digit)
        && s[19] == b'Z';
    if !valid {
        return rel_path.to_string();
    }
    let mut restored = bytes.to_vec();
    restored[23] = b':';
    restored[26] = b':';
    format!("Recordings/{}", String::from_utf8_lossy(&restored))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Stamp {
    #[cfg(unix)]
    file_identity: Option<(u64, i64, i64)>,
    #[cfg(unix)]
    sidecar_identity: Option<(u64, i64, i64)>,
    file_modified: Option<SystemTime>,
    file_len: u64,
    sidecar_modified: Option<SystemTime>,
    sidecar_len: u64,
}

/// The library kept warm between calls: a note is rebuilt only when its file or
/// sidecar changed since the last `refresh`.
pub struct Library {
    store: Store,
    cache: HashMap<PathBuf, (Stamp, Arc<Note>)>,
    notes: Vec<Arc<Note>>,
}

impl Library {
    pub fn new(store: Store) -> Library {
        Library { store, cache: HashMap::new(), notes: Vec::new() }
    }

    pub fn store(&self) -> &Store {
        &self.store
    }

    /// Notes, newest first, as of the last `refresh`.
    pub fn notes(&self) -> &[Arc<Note>] {
        &self.notes
    }

    /// Lists the library again and rebuilds what changed.
    pub fn refresh(&mut self) -> Result<&[Arc<Note>]> {
        let pending = crate::outbox::pending(&self.store)?;
        self.notes = refresh_entries(&self.store, &mut self.cache, build_note)?;
        if !pending.is_empty() {
            let mirrored: HashSet<_> = self.notes.iter().map(|n| n.id.clone()).collect();
            self.notes.extend(pending.into_iter().filter(|n| !mirrored.contains(&n.id)).map(Arc::new));
        }
        self.notes.sort_by(|a, b| b.date.cmp(&a.date).then_with(|| b.file_name.cmp(&a.file_name)));
        Ok(&self.notes)
    }
}

/// One cache per Studio library. Refresh only at exchange boundaries, never
/// between pages. Exclusions belong to the snapshot, not to the cache.
#[cfg(target_os = "macos")]
pub(crate) struct StudioLibrary {
    store: Store,
    entries: HashMap<PathBuf, (Stamp, Arc<crate::recall::SearchEntry>)>,
}

#[cfg(target_os = "macos")]
impl StudioLibrary {
    pub(crate) fn new(store: Store) -> Self {
        Self { store, entries: HashMap::new() }
    }

    pub(crate) fn snapshot(&mut self, excluded: &str) -> Result<crate::recall::SearchSnapshot> {
        use crate::recall::{SearchEntry, SearchSnapshot};
        let mut entries = refresh_entries(&self.store, &mut self.entries,
            |store, file| SearchEntry::new(build_note(store, file)))?;
        entries.retain(|entry| {
            let n = &entry.note;
            n.file_name != excluded && n.path.file_name().and_then(|name| name.to_str())
                .is_some_and(|name| !is_sidecar_name(name))
        });
        Ok(SearchSnapshot::new(entries))
    }
}

/// Lists `store`'s library and rebuilds with `build` only the entries whose file
/// or sidecar changed since the last call; `cache` carries the rest over.
fn refresh_entries<T: Send + Sync>(
    store: &Store,
    cache: &mut HashMap<PathBuf, (Stamp, Arc<T>)>,
    build: impl Fn(&Store, &NoteFile) -> T + Sync,
) -> Result<Vec<Arc<T>>> {
    let dir = store.recordings_dir();
    let files = match list_note_files(&dir) {
        Ok(files) => files,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(error) => return Err(error).with_context(|| format!("listing {}", dir.display())),
    };

    let mut kept: HashMap<PathBuf, (Stamp, Arc<T>)> = HashMap::with_capacity(files.len());
    let mut stale: Vec<(NoteFile, Stamp)> = Vec::new();
    for file in files {
        let stamp = file.stamp();
        let key = file.cache_key();
        match cache.remove(key) {
            Some((old, entry)) if old == stamp => {
                kept.insert(key.to_path_buf(), (stamp, entry));
            }
            _ => stale.push((file, stamp)),
        }
    }

    let workers = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).min(8);
    let chunk = stale.len().div_ceil(workers).max(1);
    let build = &build;
    let built: Vec<(PathBuf, Stamp, T)> = std::thread::scope(|scope| {
        let handles: Vec<_> = stale
            .chunks(chunk)
            .map(|part| {
                scope.spawn(move || {
                    part.iter()
                        .map(|(file, stamp)| {
                            (file.cache_key().to_path_buf(), stamp.clone(), build(store, file))
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        handles.into_iter().flat_map(|h| h.join().unwrap_or_default()).collect()
    });
    for (path, stamp, entry) in built {
        kept.insert(path, (stamp, Arc::new(entry)));
    }

    *cache = kept;
    Ok(cache.values().map(|(_, entry)| entry.clone()).collect())
}

/// What a listing needs of a note, and nothing of its text beyond a short
/// preview: a library of thousands stays small. `load_note` reads the rest.
#[derive(Debug, Clone)]
pub struct NoteHead {
    pub path: PathBuf,
    pub file_name: String,
    pub kind: NoteKind,
    pub date: DateTime<Local>,
    /// The summary, else the first characters of the text, on one line.
    pub preview: String,
    pub duration: Option<f64>,
    pub speech: Option<String>,
}

/// Characters of preview a `NoteHead` keeps; a row shows far fewer.
pub const HEAD_PREVIEW_CHARS: usize = 120;

impl NoteHead {
    /// The same id the full `Note` carries.
    pub fn id(&self, store: &Store) -> String {
        let id_path = self
            .path
            .parent()
            .map(|dir| dir.join(&self.file_name))
            .unwrap_or_else(|| self.path.clone());
        stable_id(store, &id_path)
    }
}

/// Builds a head the way `build_note` builds a note, but reads only what a
/// listing shows: the sidecar is walked once as `Meta<Cut>` without keeping the
/// texts, and a text note's file is read for its first few kilobytes.
fn build_head(_store: &Store, file: &NoteFile) -> NoteHead {
    let meta: Meta<Cut> = file
        .sidecar
        .as_deref()
        .and_then(|p| fs::File::open(p).ok())
        .map(|f| Meta::from_reader(std::io::BufReader::with_capacity(64 * 1024, f)))
        .unwrap_or_default();
    let target = resolve_target(file, &meta);

    // A text note's body is its file, even an empty one; the sidecar's copy
    // stands in only when the file cannot be read.
    let file_text: Option<Option<Cut>> = (target.kind == NoteKind::Text)
        .then(|| file.path.as_deref())
        .flatten()
        .and_then(|path| read_prefix(path).ok());
    let text: Option<&Cut> = match &file_text {
        Some(read) => read.as_ref(),
        None => meta.body(target.kind),
    };
    let summary = meta.note_card.0.summary.0.as_ref();
    let ocr = meta.ocr.0.text.0.as_ref();
    let preview = summary.or(text).or(ocr).map(Cut::preview).unwrap_or_default();

    let file_meta = file.path.as_deref().and_then(|p| fs::metadata(p).ok());
    let sidecar_meta = file.sidecar.as_deref().and_then(|p| fs::metadata(p).ok());
    let file_modified = file_meta.as_ref().and_then(|m| m.modified().ok());
    let sidecar_modified = sidecar_meta.as_ref().and_then(|m| m.modified().ok());
    let updated = file_modified.into_iter().chain(sidecar_modified).max().unwrap_or(SystemTime::UNIX_EPOCH);
    let created_at = meta.created_at.0.as_ref().map(|created| created.head.clone());
    let date = note_date(&target.date_path, created_at, file_meta.as_ref().or(sidecar_meta.as_ref()), updated);

    NoteHead {
        path: target.disk_path,
        file_name: target.file_name,
        kind: target.kind,
        date,
        preview,
        duration: meta.duration(target.kind),
        speech: meta.speech(target.kind),
    }
}

/// A trimmed text cut to what a preview shows, with whether more followed.
#[derive(Debug, Default, Clone, PartialEq)]
struct Cut {
    head: String,
    more: bool,
}

impl Cut {
    fn of(raw: &str) -> Option<Cut> {
        let text = raw.trim();
        if text.is_empty() {
            return None;
        }
        let mut end = text.len();
        let mut more = false;
        for (count, (index, _)) in text.char_indices().enumerate() {
            if count == HEAD_PREVIEW_CHARS {
                end = index;
                more = true;
                break;
            }
        }
        Some(Cut { head: text[..end].to_string(), more })
    }

    fn preview(&self) -> String {
        let mut out: String = self.head.chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
        if self.more {
            out.push('…');
        }
        out
    }
}

/// The start of a text file, cut like a sidecar text: `Err` when the file
/// cannot be read, `Ok(None)` when it holds no text.
fn read_prefix(path: &Path) -> std::io::Result<Option<Cut>> {
    use std::io::Read;
    const PREFIX_BYTES: u64 = 8 * 1024;
    let file = fs::File::open(path)?;
    let length = file.metadata()?.len();
    let mut bytes = Vec::new();
    file.take(PREFIX_BYTES).read_to_end(&mut bytes)?;
    let Some(mut cut) = Cut::of(&String::from_utf8_lossy(&bytes)) else {
        return Ok(None);
    };
    cut.more |= length > PREFIX_BYTES && cut.head.chars().count() < HEAD_PREVIEW_CHARS;
    Ok(Some(cut))
}

mod meta {
    //! The sidecar as the library reads it: one schema and one set of rules for
    //! a listing and for a note in full. Fields of the wrong type read as
    //! absent and a sidecar that is not a JSON object reads as empty, as the
    //! Swift reader treats them.
    //!
    //! A listing reads `Meta<Cut>`: every text is cut as it is parsed, so a
    //! sidecar of megabytes never exists in memory. A full note reads
    //! `Meta<String>`.

    use super::{normalize_speech, Cut, NoteKind};
    use serde::de::{Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
    use std::fmt;
    use std::marker::PhantomData;

    /// How a reader keeps a sidecar string: whole or cut to preview size.
    /// Either way trimmed, and absent when nothing is left.
    pub trait Kept: Default {
        fn keep(raw: &str) -> Option<Self>;
        fn as_str(&self) -> &str;
    }

    impl Kept for String {
        fn keep(raw: &str) -> Option<String> {
            let text = raw.trim();
            (!text.is_empty()).then(|| text.to_string())
        }
        fn as_str(&self) -> &str {
            self
        }
    }

    impl Kept for Cut {
        fn keep(raw: &str) -> Option<Cut> {
            Cut::of(raw)
        }
        fn as_str(&self) -> &str {
            &self.head
        }
    }

    /// A string; anything else reads as absent.
    #[derive(Default)]
    pub struct Text<S>(pub Option<S>);

    /// A number; anything else reads as absent.
    #[derive(Default)]
    pub struct Num(pub Option<f64>);

    /// An object read as `T`; anything else reads as `T::default()`.
    #[derive(Default)]
    pub struct Obj<T>(pub T);

    macro_rules! skip_other {
        () => {
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> { Ok(Default::default()) }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> { Ok(Default::default()) }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> { Ok(Default::default()) }
            fn visit_unit<E>(self) -> Result<Self::Value, E> { Ok(Default::default()) }
            fn visit_none<E>(self) -> Result<Self::Value, E> { Ok(Default::default()) }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(Default::default())
            }
        };
    }

    impl<'de, S: Kept> Deserialize<'de> for Text<S> {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct V<S>(PhantomData<S>);
            impl<'de, S: Kept> Visitor<'de> for V<S> {
                type Value = Text<S>;
                fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result { f.write_str("a string") }
                fn visit_str<E>(self, value: &str) -> Result<Text<S>, E> { Ok(Text(S::keep(value))) }
                fn visit_f64<E>(self, _: f64) -> Result<Text<S>, E> { Ok(Text(None)) }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Text<S>, A::Error> {
                    while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                    Ok(Text(None))
                }
                skip_other!();
            }
            deserializer.deserialize_any(V(PhantomData))
        }
    }

    impl<'de> Deserialize<'de> for Num {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct V;
            impl<'de> Visitor<'de> for V {
                type Value = Num;
                fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result { f.write_str("a number") }
                fn visit_f64<E>(self, value: f64) -> Result<Num, E> { Ok(Num(Some(value))) }
                fn visit_i64<E>(self, value: i64) -> Result<Num, E> { Ok(Num(Some(value as f64))) }
                fn visit_u64<E>(self, value: u64) -> Result<Num, E> { Ok(Num(Some(value as f64))) }
                fn visit_str<E>(self, _: &str) -> Result<Num, E> { Ok(Num(None)) }
                fn visit_bool<E>(self, _: bool) -> Result<Num, E> { Ok(Num(None)) }
                fn visit_unit<E>(self) -> Result<Num, E> { Ok(Num(None)) }
                fn visit_none<E>(self) -> Result<Num, E> { Ok(Num(None)) }
                fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Num, A::Error> {
                    while seq.next_element::<IgnoredAny>()?.is_some() {}
                    Ok(Num(None))
                }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Num, A::Error> {
                    while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                    Ok(Num(None))
                }
            }
            deserializer.deserialize_any(V)
        }
    }

    impl<'de, T: Deserialize<'de> + Default> Deserialize<'de> for Obj<T> {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct V<T>(PhantomData<T>);
            impl<'de, T: Deserialize<'de> + Default> Visitor<'de> for V<T> {
                type Value = Obj<T>;
                fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result { f.write_str("an object") }
                fn visit_str<E>(self, _: &str) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_f64<E>(self, _: f64) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Obj<T>, A::Error> {
                    T::deserialize(serde::de::value::MapAccessDeserializer::new(map)).map(Obj)
                }
                fn visit_bool<E>(self, _: bool) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_i64<E>(self, _: i64) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_u64<E>(self, _: u64) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_unit<E>(self) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_none<E>(self) -> Result<Obj<T>, E> { Ok(Obj(T::default())) }
                fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Obj<T>, A::Error> {
                    while seq.next_element::<IgnoredAny>()?.is_some() {}
                    Ok(Obj(T::default()))
                }
            }
            deserializer.deserialize_any(V(PhantomData))
        }
    }

    /// `transcription`: an object, or (from an iPhone) the transcript itself.
    #[derive(Default)]
    pub struct Transcription<S> {
        pub transcript: Text<S>,
        pub local_transcript: Text<S>,
        pub speech_status: Text<S>,
        pub duration: Num,
        pub is_string: bool,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, rename_all = "camelCase", bound(deserialize = "S: Kept"))]
    struct TranscriptionObject<S> {
        transcript: Text<S>,
        local_transcript: Text<S>,
        speech_status: Text<S>,
        #[serde(rename = "audioDurationSec")]
        duration: Num,
    }

    impl<'de, S: Kept> Deserialize<'de> for Transcription<S> {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct V<S>(PhantomData<S>);
            impl<'de, S: Kept> Visitor<'de> for V<S> {
                type Value = Transcription<S>;
                fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result { f.write_str("a transcription") }
                fn visit_str<E>(self, value: &str) -> Result<Transcription<S>, E> {
                    let transcript = Text(S::keep(value));
                    Ok(Transcription { is_string: transcript.0.is_some(), transcript, ..Default::default() })
                }
                fn visit_f64<E>(self, _: f64) -> Result<Transcription<S>, E> { Ok(Default::default()) }
                fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Transcription<S>, A::Error> {
                    let object =
                        TranscriptionObject::<S>::deserialize(serde::de::value::MapAccessDeserializer::new(map))?;
                    Ok(Transcription {
                        transcript: object.transcript,
                        local_transcript: object.local_transcript,
                        speech_status: object.speech_status,
                        duration: object.duration,
                        is_string: false,
                    })
                }
                skip_other!();
            }
            deserializer.deserialize_any(V(PhantomData))
        }
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, bound(deserialize = "S: Kept"))]
    pub struct NoteCard<S> {
        pub title: Text<S>,
        pub summary: Text<S>,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, bound(deserialize = "S: Kept"))]
    pub struct Document<S> {
        pub title: Text<S>,
        pub text: Text<S>,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, bound(deserialize = "S: Kept"))]
    pub struct Ocr<S> {
        pub text: Text<S>,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, bound(deserialize = "S: Kept"))]
    pub struct Origin<S> {
        pub platform: Text<S>,
        pub device: Text<S>,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default, bound(deserialize = "S: Kept"))]
    pub struct AudioInput<S> {
        pub name: Text<S>,
    }

    #[derive(Default, serde::Deserialize)]
    #[serde(default)]
    pub struct Location {
        pub latitude: Num,
        pub longitude: Num,
    }

    /// The top level of a sidecar, as far as the library reads it.
    #[derive(Default, serde::Deserialize)]
    #[serde(default, rename_all = "camelCase", bound(deserialize = "S: Kept"))]
    pub struct Meta<S> {
        pub transcription: Transcription<S>,
        pub duration: Num,
        pub title: Text<S>,
        pub note_card: Obj<NoteCard<S>>,
        pub document: Obj<Document<S>>,
        pub ocr: Obj<Ocr<S>>,
        pub origin: Obj<Origin<S>>,
        pub audio_input: Obj<AudioInput<S>>,
        pub location: Obj<Location>,
        pub created_at: Text<S>,
        pub recording_id: Text<S>,
        pub file_extension: Text<String>,
        #[serde(rename = "recordingURL")]
        pub recording_url: Text<String>,
        pub audio_path: Text<String>,
        pub source_path: Text<String>,
    }

    fn clean_ext(raw: &str) -> Option<String> {
        let ext = raw.trim().trim_start_matches('.').to_lowercase();
        (!ext.is_empty() && ext != "json" && !ext.contains(['/', '\\'])).then_some(ext)
    }

    fn ext_from_stored_path(raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let file_part = trimmed.rsplit(['/', '\\']).next()?;
        let (_, ext) = file_part.rsplit_once('.')?;
        clean_ext(ext)
    }

    impl<S: Kept> Meta<S> {
        /// Empty when `bytes` are not a JSON object.
        pub fn from_slice(bytes: &[u8]) -> Meta<S> {
            serde_json::from_slice::<Obj<Meta<S>>>(bytes).map(|object| object.0).unwrap_or_default()
        }

        /// As `from_slice`, without holding the whole sidecar in memory.
        pub fn from_reader(reader: impl std::io::Read) -> Meta<S> {
            serde_json::from_reader::<_, Obj<Meta<S>>>(reader).map(|object| object.0).unwrap_or_default()
        }

        /// The body the sidecar holds, by the Swift `NoteContent.resolve`
        /// rules: the transcript, then `document.text` for anything but audio.
        /// For a text note the body is its file, and this is only the copy to
        /// fall back on when the file cannot be read.
        pub fn body(&self, kind: NoteKind) -> Option<&S> {
            let transcript = self.transcription.transcript.0.as_ref();
            let document = self.document.0.text.0.as_ref();
            match kind {
                NoteKind::Text => document,
                NoteKind::Audio => transcript,
                _ => transcript.or(document),
            }
        }

        /// `speech`, `no_speech`, `failed`, … for audio; a legacy plain-string
        /// transcription is speech.
        pub fn speech(&self, kind: NoteKind) -> Option<String> {
            if kind != NoteKind::Audio {
                return None;
            }
            match &self.transcription.speech_status.0 {
                Some(status) => Some(normalize_speech(status.as_str())),
                None => self.transcription.is_string.then(|| "speech".to_string()),
            }
        }

        /// Seconds of audio, when the sidecar knows them.
        pub fn duration(&self, kind: NoteKind) -> Option<f64> {
            if kind != NoteKind::Audio {
                return None;
            }
            self.transcription.duration.0.or(self.duration.0).filter(|seconds| *seconds > 0.0)
        }

        /// Original file extension inferred from explicit `fileExtension`, then legacy path hints.
        pub fn inferred_extension(&self) -> Option<String> {
            self.file_extension
                .0
                .as_deref()
                .and_then(clean_ext)
                .or_else(|| self.recording_url.0.as_deref().and_then(ext_from_stored_path))
                .or_else(|| self.audio_path.0.as_deref().and_then(ext_from_stored_path))
                .or_else(|| self.source_path.0.as_deref().and_then(ext_from_stored_path))
        }

        /// Best-effort kind when neither an original file nor an extension hint is present.
        pub fn inferred_kind(&self) -> NoteKind {
            if self.transcription.transcript.0.is_some()
                || self.transcription.local_transcript.0.is_some()
                || self.transcription.speech_status.0.is_some()
                || self.transcription.duration.0.is_some()
                || self.duration.0.is_some()
            {
                NoteKind::Audio
            } else if self.ocr.0.text.0.is_some() {
                NoteKind::Image
            } else if self.document.0.text.0.is_some() {
                NoteKind::Document
            } else {
                NoteKind::Audio
            }
        }
    }
}
use meta::Meta;

/// The library's listing kept warm between calls, without note texts.
pub struct Index {
    store: Store,
    cache: HashMap<PathBuf, (Stamp, Arc<NoteHead>)>,
    heads: Vec<Arc<NoteHead>>,
}

impl Index {
    pub fn new(store: Store) -> Index {
        Index { store, cache: HashMap::new(), heads: Vec::new() }
    }

    pub fn store(&self) -> &Store {
        &self.store
    }

    /// Heads, newest first, as of the last `refresh`.
    pub fn heads(&self) -> &[Arc<NoteHead>] {
        &self.heads
    }

    /// Lists the library again and rebuilds what changed.
    pub fn refresh(&mut self) -> Result<&[Arc<NoteHead>]> {
        self.heads = refresh_entries(&self.store, &mut self.cache, |store, file| {
            build_head(store, file)
        })?;
        self.heads.sort_by(|a, b| b.date.cmp(&a.date).then_with(|| b.file_name.cmp(&a.file_name)));
        Ok(&self.heads)
    }
}

/// Reads one note in full from its file and sidecar (or from the sidecar alone).
pub fn load_note(store: &Store, path: &Path) -> Option<Note> {
    if path.file_name().and_then(|n| n.to_str()).is_some_and(is_sidecar_name) {
        fs::metadata(path).ok()?;
        return Some(build_note(store, &NoteFile { path: None, sidecar: Some(path.to_path_buf()) }));
    }
    let dir = path.parent()?;
    let base = file_base(path);
    let sidecar = [format!("{base}.meta.json"), format!("{base}.metadata.json")]
        .into_iter()
        .map(|name| dir.join(name))
        .find(|candidate| candidate.is_file());
    if path.is_file() {
        Some(build_note(store, &NoteFile { path: Some(path.to_path_buf()), sidecar }))
    } else if let Some(sidecar) = sidecar {
        Some(build_note(store, &NoteFile { path: None, sidecar: Some(sidecar) }))
    } else {
        None
    }
}

struct NoteFile {
    path: Option<PathBuf>,
    sidecar: Option<PathBuf>,
}

impl NoteFile {
    fn cache_key(&self) -> &Path {
        self.path.as_deref().or(self.sidecar.as_deref()).expect("NoteFile has path or sidecar")
    }

    fn stamp(&self) -> Stamp {
        let file = self.path.as_deref().and_then(|p| fs::metadata(p).ok());
        let sidecar = self.sidecar.as_deref().and_then(|p| fs::metadata(p).ok());
        // Atomic replacement can preserve size and mtime. ctime also covers
        // in-place edits followed by restoring the previous timestamp.
        #[cfg(unix)]
        fn identity(meta: &fs::Metadata) -> (u64, i64, i64) {
            use std::os::unix::fs::MetadataExt;
            (meta.ino(), meta.ctime(), meta.ctime_nsec())
        }
        Stamp {
            #[cfg(unix)]
            file_identity: file.as_ref().map(identity),
            #[cfg(unix)]
            sidecar_identity: sidecar.as_ref().map(identity),
            file_modified: file.as_ref().and_then(|m| m.modified().ok()),
            file_len: file.as_ref().map(|m| m.len()).unwrap_or(0),
            sidecar_modified: sidecar.as_ref().and_then(|m| m.modified().ok()),
            sidecar_len: sidecar.as_ref().map(|m| m.len()).unwrap_or(0),
        }
    }
}

/// Every entry in `dir` that is a note of its own: not hidden, not a derived file
/// (`_micro`/`_mini` audio, a preview image) of another note, and pairing each
/// primary file with its sidecar (or keeping sidecar-only notes when originals
/// are absent).
fn list_note_files(dir: &Path) -> std::io::Result<Vec<NoteFile>> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    let mut sidecars: HashMap<String, PathBuf> = HashMap::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        if entry.file_type().map(|t| t.is_dir()).unwrap_or(true) {
            continue;
        }
        let entry_path = entry.path();
        if is_sidecar_name(&name) {
            if let Some(base) = sidecar_base(&entry_path) {
                let replace = match sidecars.get(&base) {
                    None => true,
                    Some(existing) => {
                        name.ends_with(".meta.json")
                            && existing
                                .file_name()
                                .and_then(|n| n.to_str())
                                .is_some_and(|n| n.ends_with(".metadata.json"))
                    }
                };
                if replace {
                    sidecars.insert(base, entry_path);
                }
            }
            continue;
        }
        candidates.push(entry_path);
    }

    let is_derived_audio = |path: &Path| {
        let base = file_base(path);
        NoteKind::of(path) == NoteKind::Audio && strip_derived_audio_suffix(&base) != base
    };
    // Bases that have a primary file on disk: neither derived audio nor shaped
    // like a preview image. Only real files on disk suppress preview images;
    // sidecars alone must not suppress a standalone image note that has a sidecar.
    let primary_bases: HashSet<String> = candidates
        .iter()
        .filter(|path| !is_derived_audio(path) && preview_image_session_base(path).is_none())
        .map(|path| file_base(path))
        .collect();
    let non_derived_sidecar_bases: HashSet<String> = sidecars
        .keys()
        .filter(|base| strip_derived_audio_suffix(base) == base.as_str())
        .cloned()
        .collect();

    let mut files = Vec::with_capacity(candidates.len() + sidecars.len());
    for path in candidates {
        let base = file_base(&path);
        // Old `_micro` files remain and some are a note's only audio: fold one
        // only while its original is there.
        if is_derived_audio(&path) && primary_bases.contains(strip_derived_audio_suffix(&base)) {
            continue;
        }
        if let Some(session) = preview_image_session_base(&path) {
            if primary_bases.contains(&session) {
                continue;
            }
        }
        let sidecar = sidecars.remove(&base);
        files.push(NoteFile { path: Some(path), sidecar });
    }
    for (base, sidecar_path) in sidecars {
        let stripped = strip_derived_audio_suffix(&base);
        if stripped != base
            && (primary_bases.contains(stripped) || non_derived_sidecar_bases.contains(stripped))
        {
            continue;
        }
        files.push(NoteFile { path: None, sidecar: Some(sidecar_path) });
    }
    Ok(files)
}

struct ResolvedTarget {
    id_path: PathBuf,
    disk_path: PathBuf,
    date_path: PathBuf,
    file_name: String,
    kind: NoteKind,
}

fn resolve_target<S: meta::Kept>(file: &NoteFile, meta: &Meta<S>) -> ResolvedTarget {
    if let Some(path) = &file.path {
        return ResolvedTarget {
            id_path: path.clone(),
            disk_path: path.clone(),
            date_path: path.clone(),
            file_name: path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            kind: NoteKind::of(path),
        };
    }
    let sidecar_path = file.sidecar.as_ref().expect("NoteFile has path or sidecar");
    let dir = sidecar_path.parent().unwrap_or_else(|| Path::new(""));
    let base = sidecar_base(sidecar_path).unwrap_or_else(|| file_base(sidecar_path));
    if let Some(ext) = meta.inferred_extension() {
        let file_name = format!("{base}.{ext}");
        let virtual_path = dir.join(&file_name);
        let kind = NoteKind::of(&virtual_path);
        ResolvedTarget {
            id_path: virtual_path.clone(),
            disk_path: sidecar_path.clone(),
            date_path: virtual_path,
            file_name,
            kind,
        }
    } else {
        let kind = meta.inferred_kind();
        let file_name =
            sidecar_path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        ResolvedTarget {
            id_path: sidecar_path.clone(),
            disk_path: sidecar_path.clone(),
            date_path: dir.join(format!("{base}.sidecar")),
            file_name,
            kind,
        }
    }
}

fn build_note(store: &Store, file: &NoteFile) -> Note {
    let meta: Meta<String> = file
        .sidecar
        .as_deref()
        .and_then(|p| fs::read(p).ok())
        .map(|bytes| Meta::from_slice(&bytes))
        .unwrap_or_default();
    let target = resolve_target(file, &meta);

    // A text note's body is its file, even an empty one; the sidecar's copy
    // stands in only when the file cannot be read.
    let file_text = (target.kind == NoteKind::Text)
        .then(|| file.path.as_deref())
        .flatten()
        .and_then(|path| fs::read(path).ok())
        .map(|bytes| String::from_utf8_lossy(&bytes).trim().to_string());
    let text = file_text.unwrap_or_else(|| meta.body(target.kind).cloned().unwrap_or_default());
    let speech = meta.speech(target.kind);
    let duration = meta.duration(target.kind);

    let file_meta = file.path.as_deref().and_then(|p| fs::metadata(p).ok());
    let sidecar_meta = file.sidecar.as_deref().and_then(|p| fs::metadata(p).ok());
    let file_modified = file_meta.as_ref().and_then(|m| m.modified().ok());
    let sidecar_modified = sidecar_meta.as_ref().and_then(|m| m.modified().ok());
    let updated = file_modified.into_iter().chain(sidecar_modified).max().unwrap_or(SystemTime::UNIX_EPOCH);

    let (note_card, document, origin, location) =
        (meta.note_card.0, meta.document.0, meta.origin.0, meta.location.0);
    let date = note_date(&target.date_path, meta.created_at.0, file_meta.as_ref().or(sidecar_meta.as_ref()), updated);

    Note {
        id: stable_id(store, &target.id_path),
        file_name: target.file_name,
        path: target.disk_path,
        kind: target.kind,
        date,
        updated: DateTime::<Local>::from(updated),
        title: meta.title.0.or(note_card.title.0).or(document.title.0),
        summary: note_card.summary.0,
        live_text: meta.transcription.local_transcript.0.filter(|live| *live != text),
        ocr_text: meta.ocr.0.text.0.filter(|ocr| *ocr != text),
        text,
        duration,
        speech,
        device: origin.platform.0.or(origin.device.0),
        audio_input: meta.audio_input.0.name.0,
        recording_id: meta.recording_id.0,
        location: location.latitude.0.zip(location.longitude.0),
    }
}

/// When the thing was made: from the file name, else the sidecar's `createdAt`,
/// else the file's creation time, else its last change.
fn note_date(
    path: &Path,
    created_at: Option<String>,
    metadata: Option<&fs::Metadata>,
    updated: SystemTime,
) -> DateTime<Local> {
    date_from_file_name(path)
        .or_else(|| {
            created_at
                .and_then(|raw| DateTime::parse_from_rfc3339(&raw).ok())
                .map(|date| date.with_timezone(&Local))
        })
        .or_else(|| {
            metadata
                .and_then(|m| m.created().ok())
                .filter(|&created| created <= updated)
                .map(DateTime::<Local>::from)
        })
        .unwrap_or_else(|| DateTime::<Local>::from(updated))
}

/// The sidecar spells it `noSpeech` in some builds; listings print `no_speech`.
fn normalize_speech(raw: &str) -> String {
    match raw {
        "noSpeech" | "no-speech" => "no_speech".to_string(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn write(dir: &Path, name: &str, body: &str) {
        fs::write(dir.join(name), body).unwrap();
    }

    fn library() -> (tempfile::TempDir, Library) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        (dir, Library::new(store))
    }

    #[test]
    fn folds_derived_files_and_reads_bodies() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.aac", "audio");
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA_micro.m4a", "derived");
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA_screen1.heic", "screen");
        write(
            &rec,
            "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json",
            &json!({
                "recordingId": "R1",
                "origin": {"platform": "macOS", "device": "Mac"},
                "transcription": {"transcript": "Купить молоко", "localTranscript": "купить молоко",
                                  "speechStatus": "speech", "audioDurationSec": 12.5}
            })
            .to_string(),
        );
        write(&rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.md", "# План\n\nПозвонить Ивану\n");
        write(&rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.meta.json", r#"{"title":"План"}"#);
        write(&rec, "Скан.pdf", "%PDF");
        write(&rec, "Скан.heic", "preview");
        write(&rec, "Скан.meta.json", r#"{"document":{"text":"Договор аренды"}}"#);
        write(&rec, "Только_micro.m4a", "orphan derived audio stays a note");
        write(&rec, ".hidden.txt", "no");

        let notes = library.refresh().unwrap().to_vec();
        let names: Vec<&str> = notes.iter().map(|n| n.file_name.as_str()).collect();
        assert_eq!(notes.len(), 4, "{names:?}");
        // Dated names sort newest first; undated files carry their creation time (now).
        let dated: Vec<&str> = names.iter().copied().filter(|n| n.starts_with("Wimm_")).collect();
        assert_eq!(dated, ["Wimm_2026-11-02_09-00-00_BBBBBBBB.md", "Wimm_2026-11-01_10-00-00_AAAAAAAA.aac"]);

        let text = notes.iter().find(|n| n.kind == NoteKind::Text).unwrap();
        assert_eq!((text.kind, text.title.as_deref()), (NoteKind::Text, Some("План")));
        assert_eq!(text.text, "# План\n\nПозвонить Ивану");

        let audio = notes.iter().find(|n| n.file_name.ends_with(".aac")).unwrap();
        assert_eq!(audio.text, "Купить молоко");
        assert_eq!(audio.live_text.as_deref(), Some("купить молоко"));
        assert_eq!(audio.duration, Some(12.5));
        assert_eq!(audio.speech.as_deref(), Some("speech"));
        assert_eq!(audio.device.as_deref(), Some("macOS"));
        assert!(!audio.is_empty());

        let pdf = notes.iter().find(|n| n.file_name == "Скан.pdf").unwrap();
        assert_eq!((pdf.kind, pdf.text.as_str()), (NoteKind::Pdf, "Договор аренды"));
        assert!(notes.iter().any(|n| n.file_name == "Только_micro.m4a"));
    }

    #[test]
    fn stable_id_is_md5_of_the_relative_path() {
        let (_dir, library) = library();
        let path = library.store().recordings_dir().join("a.txt");
        // md5("Recordings/a.txt") = 49962b66050c4f89817a236c0a85b379
        assert_eq!(stable_id(library.store(), &path), "49962B66-050C-4F89-817A-236C0A85B379");
        assert_ne!(stable_id(library.store(), &path), stable_id(library.store(), &path.with_extension("md")));
    }

    #[test]
    fn refresh_rebuilds_only_what_changed() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.txt", "первая");
        write(&rec, "Wimm_2026-11-02_10-00-00_BBBBBBBB.txt", "вторая");
        let before: Vec<_> = library.refresh().unwrap().to_vec();
        let after: Vec<_> = library.refresh().unwrap().to_vec();
        assert!(Arc::ptr_eq(&before[0], &after[0]) && Arc::ptr_eq(&before[1], &after[1]));

        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.txt", "первая, исправленная");
        fs::remove_file(rec.join("Wimm_2026-11-02_10-00-00_BBBBBBBB.txt")).unwrap();
        let changed = library.refresh().unwrap();
        assert_eq!(changed.len(), 1);
        assert_eq!(changed[0].text, "первая, исправленная");
    }


    /// What a listing line shows, worked out from a full note.
    fn expected_preview(note: &Note) -> String {
        let source = match &note.summary {
            Some(summary) => summary.as_str(),
            None if note.text.is_empty() => note.ocr_text.as_deref().unwrap_or(""),
            None => note.text.as_str(),
        };
        let flat: String = source.chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
        if flat.chars().count() > HEAD_PREVIEW_CHARS {
            flat.chars().take(HEAD_PREVIEW_CHARS).collect::<String>() + "…"
        } else {
            flat
        }
    }

    #[test]
    fn the_index_lists_what_the_library_does() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();
        let long = "слово ".repeat(100);
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.aac", "audio");
        write(
            &rec,
            "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json",
            &json!({"noteCard": {"summary": "Про молоко"}, "ignored": {"deep": [1, {"x": long}]},
                    "transcription": {"transcript": long, "speechStatus": "noSpeech", "audioDurationSec": 7}})
            .to_string(),
        );
        write(&rec, "Wimm_2026-11-01_11-00-00_BBBBBBBB.aac", "audio");
        write(&rec, "Wimm_2026-11-01_11-00-00_BBBBBBBB.meta.json", r#"{"transcription":"сказано\nдва","duration":3}"#);
        write(&rec, "Wimm_2026-11-01_12-00-00_CCCCCCCC.md", &format!("\n\n  # План\n{long}"));
        // An empty text note stays empty: the sidecar's copy is not its body.
        write(&rec, "Wimm_2026-11-01_13-00-00_DDDDDDDD.txt", "  \n");
        write(&rec, "Wimm_2026-11-01_13-00-00_DDDDDDDD.meta.json", r#"{"document":{"text":"старая копия"}}"#);
        write(&rec, "Массив.pdf", "%PDF");
        write(&rec, "Массив.meta.json", r#"["не объект", 1]"#);
        write(&rec, "Скан.pdf", "%PDF");
        write(&rec, "Скан.meta.json", r#"{"document":{"text":"Договор\nаренды"},"createdAt":"2026-10-30T08:00:00Z"}"#);
        write(&rec, "Фото.heic", "img");
        write(&rec, "Фото.meta.json", r#"{"ocr":{"text":"текст с фото"},"transcription":42,"noteCard":[1,2],"duration":"x"}"#);
        write(&rec, "Битый.txt", "x");
        write(&rec, "Битый.meta.json", "{ not json");

        let notes = library.refresh().unwrap().to_vec();
        let mut index = Index::new(Store::at(library.store().base_dir()));
        let heads = index.refresh().unwrap().to_vec();
        assert_eq!(heads.len(), notes.len());
        for (head, note) in heads.iter().zip(&notes) {
            assert_eq!(head.file_name, note.file_name);
            assert_eq!(head.kind, note.kind, "{}", note.file_name);
            assert_eq!(head.date, note.date, "{}", note.file_name);
            assert_eq!(head.preview, expected_preview(note), "{}", note.file_name);
            assert_eq!(head.speech, note.speech, "{}", note.file_name);
            assert_eq!(head.duration, note.duration, "{}", note.file_name);
            assert_eq!(head.id(index.store()), note.id);
            let loaded = load_note(index.store(), &head.path).unwrap();
            assert_eq!((loaded.text, loaded.id), (note.text.clone(), note.id.clone()));
        }
        // A second look reuses what did not change.
        let again = index.refresh().unwrap();
        assert!(Arc::ptr_eq(&heads[0], &again[0]));
    }

    #[test]
    fn sidecar_fields_of_the_wrong_type_read_as_absent() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.aac", "audio");
        write(
            &rec,
            "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json",
            &json!({
                "title": 7, "noteCard": {"title": "  ", "summary": ["x"]}, "document": {"title": " Из документа "},
                "origin": {"platform": null, "device": "iPhone"}, "audioInput": {"name": "AirPods"},
                "location": {"latitude": 52.5, "longitude": 13},
                "recordingId": "R2", "ocr": "x",
                "transcription": {"transcript": "Текст", "localTranscript": " Текст ", "audioDurationSec": "7"},
                "duration": 9
            })
            .to_string(),
        );
        write(&rec, "Wimm_2026-11-01_11-00-00_BBBBBBBB.heic", "img");
        write(
            &rec,
            "Wimm_2026-11-01_11-00-00_BBBBBBBB.meta.json",
            r#"{"location":{"latitude":52.5},"ocr":{"text":"с фото"},"transcription":{"speechStatus":"speech"}}"#,
        );

        let notes = library.refresh().unwrap();
        let audio = &notes[1];
        assert_eq!(audio.title.as_deref(), Some("Из документа"));
        assert_eq!((audio.summary.as_deref(), audio.live_text.as_deref()), (None, None));
        assert_eq!((audio.device.as_deref(), audio.audio_input.as_deref()), (Some("iPhone"), Some("AirPods")));
        assert_eq!((audio.location, audio.recording_id.as_deref()), (Some((52.5, 13.0)), Some("R2")));
        assert_eq!((audio.duration, audio.speech.as_deref()), (Some(9.0), None));

        let image = &notes[0];
        assert_eq!((image.text.as_str(), image.ocr_text.as_deref()), ("", Some("с фото")));
        assert_eq!((image.location, image.speech.as_deref(), image.duration), (None, None, None));
    }

    #[test]
    fn silent_audio_is_empty() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();
        write(&rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.aac", "audio");
        write(
            &rec,
            "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json",
            r#"{"transcription":{"transcript":"[[NO_SPEECH]]","speechStatus":"noSpeech"}}"#,
        );
        write(&rec, "Wimm_2026-11-01_11-00-00_CCCCCCCC.aac", "not transcribed yet");
        let notes = library.refresh().unwrap();
        assert!(notes.iter().all(|n| n.is_empty()));
        let silent = notes.iter().find(|n| n.speech.is_some()).unwrap();
        assert_eq!(silent.speech.as_deref(), Some("no_speech"));
        assert_eq!(silent.chars(), 0);
    }

    #[test]
    fn canonical_legacy_note_path_matches_swift_stable_id() {
        let (_dir, library) = library();
        let migrated = library.store().recordings_dir().join("recording_2026-05-21T18-34-24Z.m4a");
        let expected_legacy = Md5::digest(b"Recordings/recording_2026-05-21T18:34:24Z.m4a");
        let expected = uuid::Uuid::from_bytes(expected_legacy.into()).hyphenated().to_string().to_uppercase();
        assert_eq!(stable_id(library.store(), &migrated), expected);
        assert_eq!(
            canonical_legacy_note_path("Recordings/recording_2026-05-21T18-34-24Z_seg.m4a"),
            "Recordings/recording_2026-05-21T18:34:24Z_seg.m4a"
        );
        // Must leave non-matching prefixes untouched.
        assert_eq!(
            canonical_legacy_note_path("Recordings/Wimm_2026-05-21T18-34-24Z.m4a"),
            "Recordings/Wimm_2026-05-21T18-34-24Z.m4a"
        );
    }

    #[test]
    fn sidecar_only_mirror_matches_full_library_and_fallbacks() {
        let (_full_dir, mut full) = library();
        let full_rec = full.store().recordings_dir();
        write(&full_rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.m4a", "audio");
        let audio_meta = json!({
            "fileExtension": "m4a",
            "title": "Встреча",
            "noteCard": {"summary": "Короткое резюме"},
            "transcription": {
                "transcript": "Обсудили план",
                "localTranscript": "обсудили план",
                "speechStatus": "speech",
                "audioDurationSec": 45.0
            }
        })
        .to_string();
        write(&full_rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json", &audio_meta);

        write(&full_rec, "Скан.pdf", "%PDF");
        let pdf_meta = json!({
            "fileExtension": "pdf",
            "document": {"text": "Договор"},
            "ocr": {"text": "OCR текст"}
        })
        .to_string();
        write(&full_rec, "Скан.meta.json", &pdf_meta);

        write(&full_rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.md", "Текст заметки");
        write(&full_rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.meta.json", r#"{"fileExtension":"md","title":"Заметка"}"#);

        let full_notes = full.refresh().unwrap().to_vec();

        // Mirror contains only sidecars + .md (no .m4a or .pdf).
        let (_mirror_dir, mut mirror) = library();
        let mirror_rec = mirror.store().recordings_dir();
        write(&mirror_rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json", &audio_meta);
        // Derived _micro sidecar is folded when primary sidecar exists.
        write(&mirror_rec, "Wimm_2026-11-01_10-00-00_AAAAAAAA_micro.meta.json", &audio_meta);
        write(&mirror_rec, "Скан.meta.json", &pdf_meta);
        write(&mirror_rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.md", "Текст заметки");
        write(&mirror_rec, "Wimm_2026-11-02_09-00-00_BBBBBBBB.meta.json", r#"{"fileExtension":"md","title":"Заметка"}"#);

        let mirror_notes = mirror.refresh().unwrap().to_vec();
        assert_eq!(mirror_notes.len(), full_notes.len());

        let mut mirror_index = Index::new(Store::at(mirror.store().base_dir()));
        let mirror_heads = mirror_index.refresh().unwrap().to_vec();
        assert_eq!(mirror_heads.len(), mirror_notes.len());

        for ((m, f), h) in mirror_notes.iter().zip(&full_notes).zip(&mirror_heads) {
            assert_eq!(m.id, f.id);
            assert_eq!(h.id(mirror.store()), m.id);
            assert_eq!(m.kind, f.kind);
            assert_eq!(m.file_name, f.file_name);
            assert_eq!(m.title, f.title);
            assert_eq!(m.summary, f.summary);
            assert_eq!(m.text, f.text);
            assert_eq!(m.live_text, f.live_text);
            assert_eq!(m.ocr_text, f.ocr_text);
            assert_eq!(m.duration, f.duration);
            assert_eq!(m.speech, f.speech);
        }

        // load_note works by sidecar path or absent media path.
        let sidecar_path = mirror_rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json");
        let missing_media = mirror_rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.m4a");
        let audio_full_id = &full_notes.iter().find(|n| n.file_name.ends_with(".m4a")).unwrap().id;
        assert_eq!(load_note(mirror.store(), &sidecar_path).unwrap().text, "Обсудили план");
        assert_eq!(&load_note(mirror.store(), &missing_media).unwrap().id, audio_full_id);
    }

    #[test]
    fn sidecar_only_extension_fallbacks_and_heuristics() {
        let (_dir, mut library) = library();
        let rec = library.store().recordings_dir();

        write(&rec, "a.meta.json", r#"{"recordingURL":"Recordings/a.m4a","transcription":{"transcript":"из URL"}}"#);
        write(&rec, "b.meta.json", r#"{"audioPath":"b.aac","transcription":{"transcript":"из audioPath"}}"#);
        write(
            &rec,
            "c.meta.json",
            &json!({"sourcePath": format!("/Users/test/{}/doc.pdf", "x".repeat(150)), "document": {"text": "длинный путь"}}).to_string(),
        );
        write(&rec, "d.meta.json", r#"{"ocr":{"text":"только ocr"}}"#);
        write(&rec, "e.meta.json", r#"{"document":{"text":"только документ"}}"#);

        let notes = library.refresh().unwrap().to_vec();
        let by_name = |name: &str| notes.iter().find(|n| n.file_name == name).unwrap();

        assert_eq!(by_name("a.m4a").kind, NoteKind::Audio);
        assert_eq!(by_name("b.aac").kind, NoteKind::Audio);
        let pdf = by_name("c.pdf");
        assert_eq!(pdf.kind, NoteKind::Pdf);
        assert_eq!(pdf.text, "длинный путь");
        assert_eq!(by_name("d.meta.json").kind, NoteKind::Image);
        assert_eq!(by_name("e.meta.json").kind, NoteKind::Document);

        // Index head id matches full Note id even with >120 char sourcePath.
        let mut index = Index::new(Store::at(library.store().base_dir()));
        let heads = index.refresh().unwrap();
        let pdf_head = heads.iter().find(|h| h.file_name == "c.pdf").unwrap();
        assert_eq!(pdf_head.id(library.store()), pdf.id);
    }

    #[test]
    fn note_date_ignores_copy_birthtime_newer_than_mtime() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("copied.meta.json");
        let file = fs::File::create(&path).unwrap();
        let older_mtime = SystemTime::now() - std::time::Duration::from_secs(48 * 3600);
        file.set_modified(older_mtime).unwrap();
        drop(file);

        let meta = fs::metadata(&path).unwrap();
        let resolved = note_date(&path, None, Some(&meta), older_mtime);
        assert_eq!(resolved, DateTime::<Local>::from(older_mtime));
    }
}
