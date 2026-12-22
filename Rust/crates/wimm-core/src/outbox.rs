//! Immutable messages. Only Mac publishes notes. The mirror is never a write target.
//!
//! Two kinds wait in a mirror's `Outbox/` for the Mac to import them:
//! - version 1, a Markdown note: the message itself carries the text;
//! - version 2, a recording: the message names an audio file that lies beside it
//!   with its sidecar. The message is written last, so a message means the audio
//!   is whole.
use crate::{library::stable_id, markdown, store::sidecar_path, Note, NoteKind, RecordingIdentity, Store};
use anyhow::{bail, ensure, Result};
use chrono::{DateTime, FixedOffset, Local};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Message {
    version: u8,
    id: String,
    created_at: String,
    title: String,
    markdown: String,
    source: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AudioMessage {
    version: u8,
    id: String,
    created_at: String,
    /// The audio file beside the message, under the name the note will have.
    file: String,
    source: String,
}

/// Audio a mirror may queue: what the recorder writes there.
const QUEUED_AUDIO_EXTENSIONS: [&str; 1] = ["opus"];
const AUDIO_SOURCE: &str = "recorder";

pub struct Saved {
    pub id: String,
    pub path: PathBuf,
    pub queued: bool,
}

pub(crate) fn directory(store: &Store) -> Result<Option<PathBuf>> {
    if let Some(raw) = std::env::var_os("WIMM_OUTBOX_DIR") {
        let path = PathBuf::from(raw);
        ensure!(path.is_absolute(), "WIMM_OUTBOX_DIR must be absolute");
        return Ok(Some(path));
    }
    Ok(store.base_dir().join(".wimm-outbox").try_exists()?.then(|| store.base_dir().join("Outbox")))
}

fn durable(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = fs::File::create_new(path)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    Ok(())
}

fn outside_recordings(store: &Store, dir: &Path) -> Result<()> {
    ensure!(
        !dir.canonicalize()?
            .starts_with(store.recordings_dir().canonicalize().unwrap_or(store.recordings_dir())),
        "Outbox must be outside Recordings"
    );
    Ok(())
}

fn publish_message(dir: &Path, id: &str, bytes: &[u8]) -> Result<PathBuf> {
    let path = dir.join(format!("{id}.json"));
    let tmp = path.with_extension("tmp");
    durable(&tmp, bytes)?;
    fs::rename(tmp, &path)?;
    Ok(path)
}

pub fn create(store: &Store, title: &str, body: &str, source: &str, date: DateTime<Local>) -> Result<Saved> {
    let Some(dir) = directory(store)? else {
        let path = markdown::save(store, title, body, source, date)?;
        return Ok(Saved { id: stable_id(store, &path), path, queued: false });
    };
    markdown::validate(title, body)?;
    let identity = RecordingIdentity::at(date);
    let msg = Message {
        version: 1,
        id: identity.id.to_string(),
        created_at: date.to_rfc3339(),
        title: title.trim().into(),
        markdown: body.into(),
        source: source.into(),
    };
    fs::create_dir_all(&dir)?;
    outside_recordings(store, &dir)?;
    let path = publish_message(&dir, &msg.id, &serde_json::to_vec(&msg)?)?;
    Ok(Saved {
        id: stable_id(store, &store.recordings_dir().join(identity.file_name("md", 32))),
        path,
        queued: true,
    })
}

// MARK: - Recordings

/// Where a mirror's recorder writes: the Outbox. `None` in an ordinary library,
/// which records into `Recordings/`.
pub fn audio_queue(store: &Store) -> Result<Option<PathBuf>> {
    let Some(dir) = directory(store)? else { return Ok(None) };
    fs::create_dir_all(&dir)?;
    outside_recordings(store, &dir)?;
    Ok(Some(dir))
}

/// Announces a finished recording that lies in the Outbox with its sidecar.
/// Returns the path the note will have in the library, which gives its id.
pub fn announce_audio(store: &Store, audio: &Path, identity: &RecordingIdentity) -> Result<PathBuf> {
    let (Some(dir), Some(file)) = (audio.parent(), audio.file_name().and_then(|name| name.to_str())) else {
        bail!("not a queued recording: {}", audio.display());
    };
    let msg = AudioMessage {
        version: 2,
        id: identity.id.to_string(),
        created_at: identity.created_at.to_rfc3339(),
        file: file.into(),
        source: AUDIO_SOURCE.into(),
    };
    let published = store.recordings_dir().join(file);
    if !dir.join(format!("{}.json", msg.id)).try_exists()? {
        publish_message(dir, &msg.id, &serde_json::to_vec(&msg)?)?;
    }
    Ok(published)
}

/// Announces recordings a crash or a failed stop left without a message: audio
/// with a sidecar identity that no process is writing any more. Returns how many.
pub fn recover_audio(store: &Store) -> Result<usize> {
    let Some(dir) = directory(store)? else { return Ok(0) };
    if !dir.try_exists()? {
        return Ok(0);
    }
    let mut recovered = 0;
    for entry in fs::read_dir(&dir)? {
        let path = entry?.path();
        if !queued_audio_name(&path) || fs::metadata(&path).map(|meta| meta.len() == 0).unwrap_or(true) {
            continue;
        }
        let Some(identity) = transit_identity(&path) else { continue };
        if dir.join(format!("{}.json", identity.id)).exists() || in_use(&path) {
            continue;
        }
        announce_audio(store, &path, &identity)?;
        recovered += 1;
    }
    Ok(recovered)
}

fn queued_audio_name(path: &Path) -> bool {
    let extension = crate::store::extension_lowercased(path);
    QUEUED_AUDIO_EXTENSIONS.contains(&extension.as_str())
        && path.file_name().and_then(|name| name.to_str()).is_some_and(|name| name.starts_with("Wimm_"))
}

/// The identity the recorder put on disk before the audio.
fn transit_identity(audio: &Path) -> Option<RecordingIdentity> {
    let meta = crate::sidecar::read(&sidecar_path(audio))?;
    let id = Uuid::parse_str(meta.get(crate::identity::RECORDING_ID_KEY)?.as_str()?).ok()?;
    let created = meta.get(crate::identity::CREATED_AT_KEY)?.as_str()?;
    let created_at = DateTime::parse_from_rfc3339(created).ok()?.with_timezone(&Local);
    Some(RecordingIdentity { id, created_at })
}

/// A recorder still holds the file. Windows refuses an exclusive open of a file
/// another handle writes; elsewhere a file changed in the last two minutes waits.
fn in_use(path: &Path) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        fs::OpenOptions::new().read(true).share_mode(0).open(path).is_err()
    }
    #[cfg(not(windows))]
    {
        fs::metadata(path)
            .and_then(|meta| meta.modified())
            .map(|modified| modified.elapsed().map_or(true, |age| age.as_secs() < 120))
            .unwrap_or(true)
    }
}

// MARK: - Reading messages

/// A message that passed every check, with what delivery needs.
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
enum Parsed {
    Text(Message),
    Audio(AudioMessage),
}

struct Read {
    parsed: Parsed,
    identity: RecordingIdentity,
    /// The note's file name in the library.
    name: String,
}

fn read(path: &Path) -> Result<Read> {
    let meta = fs::symlink_metadata(path)?;
    ensure!(meta.is_file() && meta.len() < 6_100_000, "invalid message file");
    let bytes = fs::read(path)?;
    let value: serde_json::Value = serde_json::from_slice(&bytes)?;
    let check = |id: &str, expected: u8, version: u8| -> Result<Uuid> {
        let uuid = Uuid::parse_str(id)?;
        ensure!(
            version == expected && id == uuid.to_string() && path.file_stem() == Some(id.as_ref()),
            "invalid version or UUID"
        );
        Ok(uuid)
    };
    if value.get("version").and_then(serde_json::Value::as_u64) == Some(2) {
        let msg: AudioMessage = serde_json::from_value(value)?;
        let id = check(&msg.id, 2, msg.version)?;
        ensure!(msg.source == AUDIO_SOURCE, "invalid source");
        let file = Path::new(&msg.file);
        ensure!(
            file.file_name().and_then(|name| name.to_str()) == Some(msg.file.as_str())
                && !msg.file.contains(['/', '\\'])
                && queued_audio_name(file),
            "invalid audio file name"
        );
        let date: DateTime<FixedOffset> = DateTime::parse_from_rfc3339(&msg.created_at)?;
        let name = msg.file.clone();
        return Ok(Read {
            parsed: Parsed::Audio(msg),
            identity: RecordingIdentity { id, created_at: date.with_timezone(&Local) },
            name,
        });
    }
    let msg: Message = serde_json::from_value(value)?;
    let id = check(&msg.id, 1, msg.version)?;
    ensure!(matches!(msg.source.as_str(), "cli" | "agent-discussion"), "invalid source");
    markdown::validate(&msg.title, &msg.markdown)?;
    let date: DateTime<FixedOffset> = DateTime::parse_from_rfc3339(&msg.created_at)?;
    // Keep the producer's wall clock in the filename so Swift's path ID survives delivery.
    let name = format!("Wimm_{}_{}.md", date.format("%Y-%m-%d_%H-%M-%S"), id.simple().to_string().to_uppercase());
    Ok(Read { parsed: Parsed::Text(msg), identity: RecordingIdentity { id, created_at: date.with_timezone(&Local) }, name })
}

/// Message files: `<uuid>.json`. A queued recording's sidecar is not one.
fn messages(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        let named = path.file_stem().and_then(|stem| stem.to_str()).is_some_and(|stem| Uuid::parse_str(stem).is_ok());
        if named && path.extension() == Some("json".as_ref()) {
            paths.push(path);
        }
    }
    Ok(paths)
}

pub fn pending(store: &Store) -> Result<Vec<Note>> {
    let Some(dir) = directory(store)? else { return Ok(vec![]) };
    if !dir.try_exists()? {
        return Ok(vec![]);
    }
    let mut notes = Vec::new();
    for path in messages(&dir)? {
        let Read { parsed, identity, name: file_name } = match read(&path) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("Skipping {}: {e}", path.display());
                continue;
            }
        };
        let id = stable_id(store, &store.recordings_dir().join(&file_name));
        let date = identity.created_at;
        match parsed {
            Parsed::Text(msg) => notes.push(Note {
                id,
                path,
                file_name,
                kind: NoteKind::Text,
                date,
                updated: date,
                title: Some(msg.title),
                text: msg.markdown.trim().into(),
                recording_id: Some(identity.uuid_string()),
                summary: None,
                live_text: None,
                ocr_text: None,
                duration: None,
                speech: None,
                device: None,
                audio_input: None,
                location: None,
            }),
            Parsed::Audio(_) => {
                // The queued file and its sidecar read like any note; only the id
                // is the one the note will have once the Mac has published it.
                let Some(mut note) = crate::load_note(store, &dir.join(&file_name)) else {
                    eprintln!("Skipping {}: its audio is missing", path.display());
                    continue;
                };
                note.id = id;
                note.date = date;
                // Nobody has tried to transcribe it yet.
                note.speech = note.speech.filter(|speech| speech != "failed");
                notes.push(note);
            }
        }
    }
    Ok(notes)
}

/// Who a text note waiting in the Outbox came from; `None` for any other note. Its `path` is the
/// message, not a text file, so an unreadable message gives an empty source.
pub(crate) fn queued_text_source(note: &Note) -> Option<String> {
    if note.kind != NoteKind::Text || note.path.extension().is_none_or(|ext| ext != "json") {
        return None;
    }
    match read(&note.path) {
        Ok(Read { parsed: Parsed::Text(message), .. }) => Some(message.source),
        _ => Some(String::new()),
    }
}

#[cfg(any(target_os = "macos", test))]
mod pull {
    use super::*;
    use sha2::{Digest, Sha256};

    /// Moves without ever replacing a Studio file.
    #[cfg(target_os = "macos")]
    fn publish(from: &Path, to: &Path) -> Result<()> {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let a = CString::new(from.as_os_str().as_bytes())?;
        let b = CString::new(to.as_os_str().as_bytes())?;
        // SAFETY: both C strings live through the call. Never replace a Studio file.
        if unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_EXCL) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }

    /// The tests' stand-in on other systems; delivery itself runs on the Mac.
    #[cfg(not(target_os = "macos"))]
    fn publish(from: &Path, to: &Path) -> Result<()> {
        ensure!(!to.try_exists()?, "destination occupied");
        fs::rename(from, to)?;
        Ok(())
    }

    fn copy_durable(from: &Path, to: &Path) -> Result<()> {
        let mut source = fs::File::open(from)?;
        let mut target = fs::File::create_new(to)?;
        std::io::copy(&mut source, &mut target)?;
        target.sync_all()?;
        Ok(())
    }

    /// Returns the batch files this message is made of, to acknowledge together.
    fn import_one(store: &Store, path: &Path, root: &Path) -> Result<Vec<PathBuf>> {
        let Read { parsed, identity, name } = read(path)?;
        let message = fs::read(path)?;
        let (id, parts) = match &parsed {
            Parsed::Text(msg) => (msg.id.clone(), vec![path.to_path_buf()]),
            Parsed::Audio(msg) => {
                let audio = path.with_file_name(&msg.file);
                let meta = sidecar_path(&audio);
                ensure!(fs::symlink_metadata(&audio)?.is_file() && fs::metadata(&audio)?.len() > 0, "audio missing");
                ensure!(transit_identity(&audio).as_ref().map(|found| found.id) == Some(identity.id), "sidecar missing");
                (msg.id.clone(), vec![path.to_path_buf(), audio, meta])
            }
        };
        let receipt = root.join(&id);
        let target = store.recordings_dir().join(&name);
        let digest = match &parsed {
            Parsed::Text(msg) => Sha256::digest(serde_json::to_vec(msg)?),
            Parsed::Audio(_) => {
                let mut hash = Sha256::new();
                hash.update(&message);
                std::io::copy(&mut fs::File::open(&parts[1])?, &mut hash)?;
                hash.finalize()
            }
        };
        if !receipt.try_exists()? {
            ensure!(!target.try_exists()? && !sidecar_path(&target).try_exists()?, "destination occupied");
            let stage = root.join(format!(".{}", Uuid::new_v4()));
            fs::create_dir(&stage)?;
            let body = stage.join(&name);
            durable(&stage.join("sha256"), &digest)?;
            match &parsed {
                Parsed::Text(msg) => {
                    durable(&body, msg.markdown.as_bytes())?;
                    markdown::stamp(&body, &msg.title, &format!("vic/{}", msg.source), &identity)?;
                    // Opened for writing: Windows refuses to flush a read-only handle.
                    fs::OpenOptions::new().append(true).open(sidecar_path(&body))?.sync_all()?;
                }
                Parsed::Audio(_) => {
                    copy_durable(&parts[1], &body)?;
                    copy_durable(&parts[2], &sidecar_path(&body))?;
                }
            }
            publish(&stage, &receipt)?;
        }
        ensure!(fs::read(receipt.join("sha256"))? == digest[..], "UUID reused with different content");
        // Each atomic move consumes its source. An empty receipt (except for
        // the hash) proves delivery even after a crash, edit or Studio deletion.
        let body = receipt.join(name);
        let meta = sidecar_path(&body);
        if meta.try_exists()? {
            ensure!(!target.try_exists()?, "destination occupied");
            publish(&meta, &sidecar_path(&target))?;
        }
        if body.try_exists()? {
            ensure!(
                crate::sidecar::read(&sidecar_path(&target)).and_then(|m| m.get("recordingId").cloned())
                    == Some(identity.uuid_string().into()),
                "missing or conflicting sidecar"
            );
            publish(&body, &target)?;
        }
        Ok(parts)
    }

    pub fn import(store: &Store, dir: &Path) -> Result<Vec<String>> {
        let imported = import_reporting(store, dir)?;
        for (name, reason) in &imported.retained {
            eprintln!("Retaining {}: {reason}", dir.join(name).display());
        }
        Ok(imported.ack)
    }

    /// `import`, with the messages it kept back and why, for a caller that shows them.
    pub fn import_reporting(store: &Store, dir: &Path) -> Result<Imported> {
        ensure!(directory(store)?.is_none(), "cannot import into a mirror");
        store.ensure_dirs()?;
        let root = store.base_dir().join("Import/receipts");
        fs::create_dir_all(&root)?;
        let lock = fs::File::create(root.join(".lock"))?;
        lock.lock()?;
        let mut imported = Imported::default();
        for path in messages(dir)? {
            match import_one(store, &path, &root) {
                Ok(parts) => {
                    imported.messages += 1;
                    imported
                        .ack
                        .extend(parts.iter().map(|part| part.file_name().unwrap().to_string_lossy().into_owned()))
                }
                Err(e) => imported
                    .retained
                    .push((path.file_name().unwrap().to_string_lossy().into_owned(), format!("{e:#}"))),
            }
        }
        Ok(imported)
    }
}
#[cfg(target_os = "macos")]
pub use pull::{import, import_reporting};

/// What one import took in: the file names that may leave the mirror's Outbox,
/// how many messages they make, and the messages kept back with the reason.
#[derive(Default)]
pub struct Imported {
    pub ack: Vec<String>,
    pub messages: usize,
    pub retained: Vec<(String, String)>,
}

#[cfg(test)]
mod tests {
    use super::pull::import;
    use super::*;
    use crate::Library;
    use serde_json::json;

    #[test]
    fn offline_then_mirrored() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let saved = create(&store, "Заголовок", "body", "cli", Local::now()).unwrap();
        assert!(saved.queued && !store.recordings_dir().exists());
        fs::write(saved.path.with_extension("tmp"), "partial").unwrap();
        let mut library = Library::new(store.clone());
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].id, saved.id);
        let target = store.recordings_dir().join(&notes[0].file_name);
        store.ensure_dirs().unwrap();
        fs::write(target, "Mac edit").unwrap();
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].text, "Mac edit");
    }

    #[test]
    fn replay_after_interruption_edit_and_deletion() {
        let dir = tempfile::tempdir().unwrap();
        let mirror = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let saved = create(&mirror, "Test", "content", "agent-discussion", Local::now()).unwrap();
        let queue = saved.path.parent().unwrap();
        fs::write(queue.join("bad.json"), "{").unwrap();
        let mac = Store::at(dir.path().join("mac"));
        let deliver = || {
            assert_eq!(import(&mac, queue).unwrap(), vec![saved.path.file_name().unwrap().to_str().unwrap()])
        };
        deliver();
        let mut lib = Library::new(mac.clone());
        let note = lib.refresh().unwrap()[0].clone();
        assert_eq!(note.id, saved.id);
        assert_eq!(note.title.as_deref(), Some("Test"));
        let path = &note.path;
        let receipt = mac.base_dir().join("Import/receipts").join(saved.path.file_stem().unwrap());
        fs::rename(path, receipt.join(&note.file_name)).unwrap();
        deliver();
        assert_eq!(fs::read_to_string(path).unwrap(), "content");
        fs::write(path, "edited").unwrap();
        deliver();
        assert_eq!(fs::read_to_string(path).unwrap(), "edited");
        fs::remove_file(path).unwrap();
        fs::remove_file(crate::store::sidecar_path(path)).unwrap();
        deliver();
        assert!(lib.refresh().unwrap().is_empty());
        let (Parsed::Text(mut msg), ..) = (read(&saved.path).unwrap().parsed,) else { panic!("a text message") };
        msg.markdown = "replacement".into();
        fs::write(&saved.path, serde_json::to_vec(&msg).unwrap()).unwrap();
        assert!(import(&mac, queue).unwrap().is_empty());
    }

    /// What the recorder leaves in a mirror's Outbox: the audio and its sidecar.
    fn queued_recording(mirror: &Store) -> (PathBuf, RecordingIdentity) {
        let queue = audio_queue(mirror).unwrap().expect("a mirror has an Outbox");
        let identity = RecordingIdentity::new();
        let audio = identity.new_file_path(&queue, "opus");
        identity.persist(&audio).unwrap();
        fs::write(&audio, b"OggS-not-really").unwrap();
        let mut stamp = crate::sidecar::Sidecar::new();
        stamp.insert("duration".into(), json!(12.5));
        stamp.insert("origin".into(), json!({"platform": "Windows", "device": "PC"}));
        crate::sidecar::upsert(&sidecar_path(&audio), stamp).unwrap();
        (audio, identity)
    }

    #[test]
    fn a_recording_waits_in_the_outbox_and_is_delivered_once() {
        let dir = tempfile::tempdir().unwrap();
        let mirror = Store::at(dir.path().join("mirror"));
        fs::create_dir_all(mirror.base_dir()).unwrap();
        fs::write(mirror.base_dir().join(".wimm-outbox"), "").unwrap();
        let (audio, identity) = queued_recording(&mirror);
        let queue = audio.parent().unwrap().to_path_buf();
        let name = audio.file_name().unwrap().to_str().unwrap().to_string();

        // Not announced yet: neither listed nor importable.
        let mac = Store::at(dir.path().join("mac"));
        assert!(pending(&mirror).unwrap().is_empty());
        assert!(import(&mac, &queue).unwrap().is_empty());

        let published = announce_audio(&mirror, &audio, &identity).unwrap();
        assert_eq!(published, mirror.recordings_dir().join(&name));
        let waiting = pending(&mirror).unwrap();
        assert_eq!(waiting.len(), 1);
        assert_eq!((waiting[0].kind, waiting[0].duration), (NoteKind::Audio, Some(12.5)));
        assert_eq!(waiting[0].speech, None, "not a failed transcription");
        assert!(!mirror.recordings_dir().join(&name).exists(), "a mirror publishes nothing itself");

        let mut ack = import(&mac, &queue).unwrap();
        ack.sort();
        let mut expected =
            vec![format!("{}.json", identity.id), name.clone(), format!("{}.meta.json", name.trim_end_matches(".opus"))];
        expected.sort();
        assert_eq!(ack, expected, "the message, the audio and its sidecar leave the Outbox together");

        let mut library = Library::new(mac.clone());
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].id, stable_id(&mac, &mac.recordings_dir().join(&name)));
        assert_eq!(notes[0].recording_id, Some(identity.uuid_string()));
        assert_eq!(fs::read(mac.recordings_dir().join(&name)).unwrap(), b"OggS-not-really");

        // A second pull of the same batch neither duplicates nor restores a deleted note.
        fs::remove_file(mac.recordings_dir().join(&name)).unwrap();
        fs::remove_file(sidecar_path(&mac.recordings_dir().join(&name))).unwrap();
        assert_eq!(import(&mac, &queue).unwrap().len(), 3);
        assert!(library.refresh().unwrap().is_empty());

        // The same id with other audio is refused.
        fs::write(&audio, b"OggS-something-else").unwrap();
        assert!(import(&mac, &queue).unwrap().is_empty());
    }

    #[test]
    fn a_recording_left_without_a_message_is_announced_later() {
        let dir = tempfile::tempdir().unwrap();
        let mirror = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let (audio, identity) = queued_recording(&mirror);
        let message = audio.with_file_name(format!("{}.json", identity.id));

        #[cfg(windows)]
        {
            // The recorder still writes: its handle keeps the file from being announced.
            let held = fs::OpenOptions::new().append(true).open(&audio).unwrap();
            assert_eq!(recover_audio(&mirror).unwrap(), 0);
            drop(held);
            assert_eq!(recover_audio(&mirror).unwrap(), 1);
            assert!(message.exists());
            assert_eq!(recover_audio(&mirror).unwrap(), 0, "announced once");
        }
        #[cfg(not(windows))]
        {
            assert_eq!(recover_audio(&mirror).unwrap(), 0, "a file changed just now may still be recorded");
            assert!(!message.exists());
        }

        // An audio file that is no queued recording is left alone, and a bad name is refused.
        fs::write(audio.with_file_name("Wimm_stray.opus"), b"x").unwrap();
        assert_eq!(recover_audio(&mirror).unwrap(), 0);
        let forged = audio.with_file_name(format!("{}.json", Uuid::new_v4()));
        let id = forged.file_stem().unwrap().to_str().unwrap().to_string();
        let body = json!({"version": 2, "id": id, "createdAt": "2026-12-17T10:00:00+01:00",
                          "file": "../Wimm_x.opus", "source": "recorder"});
        fs::write(&forged, body.to_string()).unwrap();
        assert!(read(&forged).is_err());
    }
}
