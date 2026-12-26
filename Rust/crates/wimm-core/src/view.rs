//! One note as Studio and the iPhone show it: which of its texts is on the screen, what state it is in, and what a
//! list draws of it. Read-only.
//!
//! A row and an open note are read by the same rules. A row keeps only the beginning and the length of a text
//! (`Start`), so a list of thousands stays small; an open note keeps the texts as they are stored (`Exact`).

use std::fs::{self, File};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{self, BufReader, ErrorKind, Read};
use std::path::Path;

use chrono::{DateTime, Local};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use unicode_segmentation::{GraphemeCursor, UnicodeSegmentation};

use crate::document::LINE_ENDS;
use crate::evidence::{self, is_placeholder, object, objects, parse_whole, raw, text, Object, Place, Split};
use crate::letters::{nfc, swift_trim, without_bom};
use crate::library::meta::{Kept, Meta};
use crate::library::{normalize_speech, stable_id, NoteFile, NoteKind};
use crate::runs::{self, awaits_file_run, is_realtime_copy, of_model, of_provider, Runs, TranscriptKind};
use crate::store::{is_sidecar_name, Store};
use crate::sessions;

/// Characters of a preview, as Swift counts them.
const PREVIEW: usize = 120;
/// Calibrated reading speed; a note is drawn at least as wide as ten seconds.
const CHARACTERS_PER_MINUTE: f64 = 700.0;
const SHORTEST_MINUTES: f64 = 10.0 / 60.0;
/// A sidecar above this has a step of its own.
pub(crate) const LARGE_SIDECAR: u64 = 1_000_000;
/// Above this one is read as a stream, which is several times slower but holds none of it in memory. The iPhone has less.
const STREAMED_SIDECAR: u64 = if cfg!(any(test, target_os = "ios")) { 8_000_000 } else { 32_000_000 };
/// Between the reference dates of Swift and of Unix.
const REFERENCE_SECONDS: f64 = 978_307_200.0;

// MARK: - Texts

/// What the rules ask of a stored text, however much of it is kept.
pub(crate) trait Words: Kept {
    /// Whether `text` begins with it.
    fn begins(&self, text: &str) -> bool;
    fn is_same(&self, other: &Self) -> bool;
    fn characters(&self) -> usize;
}

fn clean(raw: &str) -> Option<&str> {
    Some(swift_trim(without_bom(raw))).filter(|text| !text.is_empty())
}

/// Whether a character ends at `at`, as Swift counts them: its texts begin with and contain whole characters only.
fn is_edge(text: &str, at: usize) -> bool {
    GraphemeCursor::new(at, text.len(), true).is_boundary(text, 0).unwrap_or(true)
}

/// The beginning of a text, its length, and a hash to know it again by.
#[derive(Default)]
pub(crate) struct Start {
    head: String,
    /// Length and hash are those of the joined spelling (`nfc`).
    bytes: usize,
    characters: usize,
    hash: u64,
}

fn hash(text: &[u8]) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

impl Kept for Start {
    fn keep(raw: &str) -> Option<Start> {
        let text = clean(raw)?;
        // One more than is shown tells whether something follows.
        let head = text[..end_of(text, PREVIEW + 1).unwrap_or(text.len())].to_string();
        let joined = nfc(text);
        Some(Start { head, bytes: joined.len(), characters: characters(text), hash: hash(joined.as_bytes()) })
    }

    fn as_str(&self) -> &str {
        &self.head
    }
}

impl Words for Start {
    fn begins(&self, text: &str) -> bool {
        let text = nfc(text);
        text.as_bytes().get(..self.bytes).is_some_and(|start| hash(start) == self.hash) && is_edge(&text, self.bytes)
    }

    fn is_same(&self, other: &Start) -> bool {
        (self.bytes, self.hash) == (other.bytes, other.hash)
    }

    fn characters(&self) -> usize {
        self.characters
    }
}

/// A text as it is stored; `as_str` is its trimmed form.
#[derive(Default)]
pub(crate) struct Exact(String);

impl Kept for Exact {
    fn keep(raw: &str) -> Option<Exact> {
        clean(raw).map(|_| Exact(without_bom(raw).to_string()))
    }

    fn as_str(&self) -> &str {
        swift_trim(&self.0)
    }
}

impl Words for Exact {
    fn begins(&self, text: &str) -> bool {
        let (text, start) = (nfc(text), nfc(self.as_str()));
        text.starts_with(&*start) && is_edge(&text, start.len())
    }

    fn is_same(&self, other: &Exact) -> bool {
        nfc(self.as_str()) == nfc(other.as_str())
    }

    fn characters(&self) -> usize {
        characters(self.as_str())
    }
}

/// Finding the characters of a text is slow, and those of these blocks never join another one of them.
fn stands_alone(c: char) -> bool {
    matches!(c, '\n' | '\t' | ' '..='~' | '\u{A0}'..='\u{AC}' | '\u{AE}'..='\u{2FF}' | '\u{400}'..='\u{482}'
        | '\u{48A}'..='\u{52F}' | '\u{2010}'..='\u{2027}' | '\u{20AC}' | '\u{2116}')
}

/// Swift's `count`. Between two characters that stand alone one always ends, so only the pieces with another one in them
/// are looked at the slow way: an arrow or an emoji in a chat of megabytes must not cost a second.
fn characters(text: &str) -> usize {
    // `is_plain`: the piece is one character that stands alone.
    let (mut count, mut start) = (0, 0);
    let (mut was_alone, mut is_plain) = (false, true);
    for (at, c) in text.char_indices() {
        let is_alone = stands_alone(c);
        if is_alone && was_alone {
            count += if is_plain { 1 } else { text[start..at].graphemes(true).count() };
            (start, is_plain) = (at, true);
        }
        is_plain &= is_alone;
        was_alone = is_alone;
    }
    count + text[start..].graphemes(true).count()
}

/// Where the first `count` characters end, when something follows them.
fn end_of(text: &str, count: usize) -> Option<usize> {
    // The one that follows could still join them.
    let is_plain = text.chars().take(count + 1).all(stands_alone);
    if is_plain { text.char_indices().nth(count).map(|(at, _)| at) } else { text.grapheme_indices(true).nth(count).map(|(at, _)| at) }
}

/// What older versions stored in place of a missing text. It is never shown as one.
pub(crate) fn is_status(text: &str) -> bool {
    let start: String = text.chars().take(64).collect();
    let start = start.to_lowercase();
    is_placeholder(&start) || is_placeholder(start.strip_prefix("import ").unwrap_or_default()) || start == "[[no_speech]]"
}

/// The first characters of a text on one line; `None` when there is nothing worth showing.
fn preview(text: &str) -> Option<String> {
    let body = text.trim_start();
    let end = end_of(body, PREVIEW);
    let line = body[..end.unwrap_or(body.len())].split_whitespace().collect::<Vec<_>>().join(" ");
    let lowered = line.to_lowercase();
    if line.is_empty() || is_failure(&lowered) || lowered == "[[no_speech]]" {
        return None;
    }
    Some(if end.is_some() { line + "…" } else { line })
}

/// Words about a text that is missing, which nobody wants pasted. `lowered` is in small letters.
fn is_failure(lowered: &str) -> bool {
    lowered.starts_with("transcription failed") || lowered == "no text recognized" || lowered == "no speech detected"
}

/// How many characters of `preview` are the first line of its text, when that line is a Markdown heading.
fn heading(text: &str, preview: &str) -> usize {
    let body = text.trim_start();
    let line = body.split(LINE_ENDS).next().unwrap_or_default();
    let marks = line.bytes().take_while(|byte| *byte == b'#').count();
    if !(1..=6).contains(&marks) || !line[marks..].starts_with(char::is_whitespace) {
        return 0;
    }
    let flat = line.split_whitespace().collect::<Vec<_>>().join(" ");
    let shared = flat.graphemes(true).zip(preview.graphemes(true)).take_while(|(a, b)| a == b).count();
    let is_cut = || shared > 0 && preview.ends_with('…') && shared + 1 == preview.graphemes(true).count();
    if shared == flat.graphemes(true).count() || is_cut() { shared } else { 0 }
}

// MARK: - The rules

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum State {
    Text,
    NoSpeech,
    /// The silence gate kept the recording from being transcribed.
    Skipped,
    Failed,
    NoText,
    /// The file of a typed note. An editor that opened it would save over what it could not show.
    Unreadable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Shown {
    Text,
    Refined,
    Live,
}

/// Which texts a note has, and which one of them is shown.
struct Facts<'a, S> {
    state: State,
    /// The text of record: the typed file, the transcript, the text of a document.
    text: Option<&'a S>,
    /// Heard while recording, unless it is the text of record too.
    live: Option<&'a S>,
    shown: Option<(Shown, &'a S)>,
    transcript: Option<&'static str>,
    duration: Option<f64>,
    needs_run: bool,
}

impl<'a, S: Words> Facts<'a, S> {
    /// `typed` is the file of a typed note, and `None` when it cannot be read; `words` is what is kept of it.
    fn of(path: &Path, meta: &'a Meta<S>, typed: Option<&str>, words: Option<&'a S>) -> Facts<'a, S> {
        let kind = NoteKind::of(path);
        let is_typed = kind == NoteKind::Text;
        let run = &meta.transcription.0;
        let status = run.speech_status.0.as_ref().map(|status| status.as_str());
        let is_silent = kind == NoteKind::Audio && status.is_some_and(|status| normalize_speech(status) == "no_speech");

        let stored = if is_typed && typed.is_some() { None } else { meta.body(kind) };
        let text = match words {
            Some(words) => Some(words),
            // The verdict is newer than any words a model wrote before it.
            None if is_silent => None,
            None => stored.filter(|text| !is_status(text.as_str())),
        };
        let is_copy = run.provider.is_none()
            && run.transcript.0.as_ref().zip(run.local_transcript.0.as_ref()).is_some_and(|(one, live)| one.is_same(live));
        let live = run.local_transcript.0.as_ref().filter(|live| {
            !is_typed && !is_status(live.as_str()) && !text.is_some_and(|text| text.is_same(live))
        });
        // The card of a long shared file holds only its beginning.
        let card = &meta.note_card.0;
        let is_beginning = |refined: &S| {
            card.refined_edited_at.is_none() && typed.is_some_and(|typed| refined.begins(swift_trim(typed)))
        };
        let refined = card.refined_text.0.as_ref().filter(|refined| !is_beginning(refined));
        let shown = refined.map(|refined| (Shown::Refined, refined))
            .or(text.map(|text| (Shown::Text, text)))
            .or(live.filter(|_| kind == NoteKind::Audio && !is_silent).map(|live| (Shown::Live, live)));

        let says_silence = || stored.is_some_and(|text| {
            let lowered = text.as_str().to_lowercase();
            lowered.starts_with("no speech detected") || lowered == "[[no_speech]]"
        });
        let state = if is_typed && typed.is_none() {
            State::Unreadable
        } else if shown.is_some() {
            State::Text
        } else if kind != NoteKind::Audio {
            State::NoText
        } else if is_silent || says_silence() {
            State::NoSpeech
        } else if meta.is_streaming_skipped.0 || meta.streaming_skip_reason.0.is_some() {
            State::Skipped
        } else {
            State::Failed
        };

        let transcript = if is_typed {
            None
        } else if matches!(shown, Some((Shown::Live, _))) || (is_copy && text.is_some()) {
            Some("live")
        } else if text.is_some() && run.transcript.0.is_some() {
            let provider = run.provider.as_ref().and_then(Value::as_str);
            Some(match of_provider(provider).or_else(|| run.model.0.as_deref().map(of_model)) {
                Some(TranscriptKind::Local) => "local",
                Some(TranscriptKind::Cloud) => "cloud",
                _ => "other",
            })
        } else {
            None
        };
        let runs = Runs {
            is_no_speech: status == Some("no_speech"),
            has_current: run.transcript.0.is_some() && !is_copy,
            has_earlier: run.previous_runs.0,
        };
        let needs_run = awaits_file_run(path, meta.duration.number(), Some(runs));
        Facts { state, text, live, shown, transcript, duration: meta.duration(kind), needs_run }
    }

    fn shown_text(&self) -> &'a str {
        self.shown.map(|(_, words)| words.as_str()).unwrap_or_default()
    }

    /// The width of the note on the timeline: how long it takes to hear or read.
    fn minutes(&self) -> f64 {
        let minutes = match self.duration {
            Some(seconds) => seconds / 60.0,
            None => self.shown.map_or(0, |(_, words)| words.characters()) as f64 / CHARACTERS_PER_MINUTE,
        };
        minutes.max(SHORTEST_MINUTES)
    }
}

/// A file that is not text is an answer; one that cannot be opened now is not, and is read again later.
fn read_typed(path: &Path) -> io::Result<Option<String>> {
    let bytes = fs::read(path)?;
    Ok(String::from_utf8(bytes).ok().map(|text| match text.strip_prefix('\u{FEFF}') {
        Some(text) => text.to_string(),
        None => text,
    }))
}

fn milliseconds(raw: Option<&str>) -> Option<i64> {
    DateTime::parse_from_rfc3339(raw?).ok().map(|date| date.timestamp_millis())
}

// MARK: - A row

/// Which of the two names it has: `.meta.json`, or the older `.metadata.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Sidecar {
    Meta,
    Metadata,
}

/// What a list draws of a note, without its name and date.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Face {
    pub preview: Option<String>,
    pub heading: usize,
    pub minutes: f64,
    pub duration: Option<f64>,
    pub needs_run: bool,
    pub is_chat: bool,
    pub state: State,
    pub trashed_at: Option<i64>,
    pub sidecar: Option<Sidecar>,
    /// What `library_find` looks through, only where it is asked for.
    pub folded: Option<String>,
}

/// A note as read for a list.
pub(crate) struct Reading {
    /// Milliseconds.
    pub date: i64,
    /// `None` for a canceled recording, which no list shows.
    pub face: Option<Face>,
    /// Whether its files could be opened. If not, `face` is what could be read.
    pub is_whole: bool,
}

/// What a list needs of a note beyond its row.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct Wanted {
    pub trashed_at: bool,
    pub folded: bool,
}

pub(crate) fn read(path: &Path, file: &NoteFile, wanted: Wanted) -> Reading {
    // Only a search needs whole texts.
    if wanted.folded { read_as::<Exact>(path, file, wanted) } else { read_as::<Start>(path, file, wanted) }
}

fn read_as<S: Words>(path: &Path, file: &NoteFile, wanted: Wanted) -> Reading {
    let is_gone = |error: &io::Error| error.kind() == ErrorKind::NotFound;
    let mut is_whole = true;
    let meta: Meta<S> = file.sidecar().map(read_meta).unwrap_or(Ok(Meta::default())).unwrap_or_else(|error| {
        is_whole &= is_gone(&error);
        Meta::default()
    });
    let created_at = meta.created_at.0.as_ref().map(|created| created.as_str().to_string());
    let date = file.date(created_at).timestamp_millis();
    if meta.is_canceled.0 {
        return Reading { date, face: None, is_whole };
    }
    let typed = if NoteKind::of(path) != NoteKind::Text { None } else {
        read_typed(path).unwrap_or_else(|error| {
            is_whole &= is_gone(&error);
            None
        })
    };
    let words = typed.as_deref().and_then(S::keep);
    let facts = Facts::of(path, &meta, typed.as_deref(), words.as_ref());
    let preview = preview(facts.shown_text());
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let folded = wanted.folded.then(|| {
        let card = &meta.note_card.0;
        let stored = [&card.summary, &card.refined_text].map(|text| text.0.as_ref().map(|text| text.as_str()));
        fold(&[preview.as_deref(), stored[0], stored[1], Some(&name)].into_iter().flatten().collect::<Vec<_>>().join("\0"))
    });
    let trashed_at = || {
        let changed = || Some(DateTime::<Local>::from(fs::metadata(path).ok()?.modified().ok()?).timestamp_millis());
        milliseconds(meta.trashed_at.0.as_deref()).or_else(changed)
    };
    Reading {
        date,
        face: Some(Face {
            heading: preview.as_deref().map_or(0, |preview| heading(facts.shown_text(), preview)),
            minutes: facts.minutes(),
            duration: facts.duration,
            needs_run: facts.needs_run,
            is_chat: is_chat(path, meta.origin.0.source.0.as_deref(), typed.as_deref()),
            state: facts.state,
            trashed_at: if wanted.trashed_at { trashed_at() } else { None },
            sidecar: sidecar_kind(file),
            preview,
            folded,
        }),
        is_whole,
    }
}

fn read_meta<S: Kept>(sidecar: &Path) -> io::Result<Meta<S>> {
    let mut file = File::open(sidecar)?;
    let length = file.metadata()?.len();
    if length > STREAMED_SIDECAR {
        return Ok(Meta::from_reader(BufReader::with_capacity(64 * 1024, file)));
    }
    let mut bytes = Vec::with_capacity(length as usize + 1);
    file.read_to_end(&mut bytes)?;
    Ok(Meta::from_slice(&bytes))
}

/// The iPhone's list matches letters as they are typed, whatever their size and spelling.
pub(crate) fn fold(text: &str) -> String {
    nfc(&swift_trim(text).to_lowercase()).into_owned()
}

/// Whether folded `words` hold a folded query. A letter with a mark of its own is not the letter without it.
pub(crate) fn holds(words: &str, query: &str) -> bool {
    !query.is_empty() && words.match_indices(query).any(|(at, _)| is_edge(words, at) && is_edge(words, at + query.len()))
}

/// A chat with an agent that Studio imported. Older imports say so only in their first lines.
fn is_chat(path: &Path, source: Option<&str>, typed: Option<&str>) -> bool {
    NoteKind::of(path) == NoteKind::Text
        && (source == Some(sessions::ORIGIN)
            || path.extension().is_some_and(|end| end.eq_ignore_ascii_case("txt"))
                && typed.is_some_and(|typed| sessions::session_of(typed).is_some()))
}

fn sidecar_kind(file: &NoteFile) -> Option<Sidecar> {
    let name = file.sidecar()?.to_str()?;
    is_sidecar_name(name).then(|| if name.ends_with(".meta.json") { Sidecar::Meta } else { Sidecar::Metadata })
}

// MARK: - An open note

/// The note of `path` with its texts, or `None` when its file is gone. `pictures` are the names of its pictures.
pub(crate) fn note(store: &Store, path: &Path, pictures: &[String], more: bool) -> Option<Value> {
    if !path.is_file() {
        return None;
    }
    let file = NoteFile::of(path.to_path_buf());
    let bytes = file.sidecar().and_then(|sidecar| fs::read(sidecar).ok()).unwrap_or_default();
    let meta: Meta<Exact> = Meta::from_slice(&bytes);
    let kind = NoteKind::of(path);
    let typed = if kind == NoteKind::Text { read_typed(path).ok().flatten() } else { None };
    let words = typed.as_deref().and_then(Exact::keep);
    let facts = Facts::of(path, &meta, typed.as_deref(), words.as_ref());

    let name = path.file_name()?.to_string_lossy();
    let shown = facts.shown.map(|(shown, _)| shown);
    let preview = preview(facts.shown_text());
    let string = |words: Option<&Exact>| words.map(|words| words.as_str().to_string());
    let created_at = string(meta.created_at.0.as_ref());
    let (card, document) = (&meta.note_card.0, &meta.document.0);
    let title = card.title.0.as_ref().or(document.title.0.as_ref());
    let fields: Object = if more { serde_json::from_slice(&bytes).unwrap_or_default() } else { Object::new() };
    let edited = card.refined_text.0.as_ref().filter(|_| shown == Some(Shown::Refined)).map(|refined| refined.0.clone());
    // Exactly as stored: an editor gives it back to say what it changed. `fields` is empty where `meta` reads more than
    // strict JSON, and what is shown must be there all the same.
    let stored = object(&fields, "noteCard").and_then(|card| raw(card, "refined_text")).map(String::from);
    let refined = stored.or(edited);
    let is_insertable = facts.state == State::Text && !facts.shown_text().is_empty() && !is_failure(&facts.shown_text().to_lowercase());
    Some(json!({
        "file":name,
        "id":stable_id(store, path),
        "date":file.date(created_at).timestamp_millis(),
        "kind":kind.as_str(),
        "sidecar":sidecar_kind(&file),
        "state":facts.state,
        "text":string(facts.text),
        "refined":refined,
        "shown":shown,
        "live":string(facts.live),
        "edited_at":card.refined_edited_at.as_ref().and_then(edited_at),
        "title":string(title),
        "summary":string(card.summary.0.as_ref()),
        "duration":facts.duration,
        "transcript":facts.transcript,
        "head":preview.as_deref().map_or(0, |preview| heading(facts.shown_text(), preview)),
        "preview":preview,
        "origin":origin(&meta, &name),
        "pictures":pictures,
        "is_insertable":is_insertable,
        "more":more.then(|| further(&fields)),
        "typed":typed.filter(|_| more),
    }))
}

/// A card has seconds since 2001, as Swift writes a date.
fn edited_at(stored: &Value) -> Option<i64> {
    stored.as_f64().map(|seconds| ((seconds + REFERENCE_SECONDS) * 1000.0).round() as i64).or_else(|| milliseconds(stored.as_str()))
}

/// `iPhone · iPhone16,1 · AirPods`. Before there was an origin, only the iPhone named its files `recording_`.
fn origin(meta: &Meta<Exact>, name: &str) -> Option<String> {
    let known = |text: &'_ Option<Exact>| text.as_ref().map(|text| text.as_str().to_string());
    let (platform, device) = (known(&meta.origin.0.platform.0), known(&meta.origin.0.device.0));
    let device = device.filter(|device| platform.as_ref() != Some(device));
    let made_on: Vec<String> = [platform, device].into_iter().flatten().collect();
    let made_on = if made_on.is_empty() && name.starts_with("recording_") { vec!["iPhone".to_string()] } else { made_on };
    let parts: Vec<String> = made_on.into_iter().chain(known(&meta.audio_input.0.name.0)).collect();
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// What only an open note shows.
fn further(meta: &Object) -> Value {
    let place = Place::of(meta).map(|place| {
        let fixed_at = object(meta, "location").and_then(|place| milliseconds(raw(place, "fixedAt")));
        json!({"latitude":place.latitude, "longitude":place.longitude, "accuracy":place.accuracy,
               "source":if place.is_from_media { "media" } else { "device" }, "fixed_at":fixed_at})
    });
    let share = object(meta, "shareSource").map(|share| {
        let known = |key| text(Some(share), key);
        json!({"app":known("app"), "url":known("url"), "file_name":known("fileName"), "title":known("title"),
               "date":milliseconds(known("date")), "date_basis":known("dateBasis").filter(|basis| ["embedded", "file"].contains(basis)),
               "shared_at":milliseconds(known("sharedAt"))})
    });
    json!({
        "document_text":text(object(meta, "document"), "text"),
        "ocr_text":text(object(meta, "ocr"), "text"),
        "variants":variants(meta),
        "speakers":Split::of(meta),
        "place":place,
        "added_at":evidence::added_at(meta).map(|date| date.timestamp_millis()),
        "microphone":text(object(meta, "audioInput"), "name"),
        "share":share,
    })
}

// MARK: - Every reading of a note

/// One reading of a recording, a picture or a document.
struct Run<'a> {
    text: &'a str,
    provider: Option<&'a str>,
    model: Option<&'a str>,
    date: Option<i64>,
    is_current: bool,
    /// Its place among the earlier runs, which names it.
    index: usize,
}

fn moment(run: &Object, keys: &[&str]) -> Option<i64> {
    keys.iter().find_map(|key| parse_whole(raw(run, key)?)).map(|date| date.timestamp_millis())
}

/// The earlier runs of `of`, newest first.
fn earlier(of: &Object) -> impl Iterator<Item = Run<'_>> {
    objects(Some(of), runs::PREVIOUS).into_iter().enumerate().rev().filter_map(|(index, run)| {
        let words = text(Some(run), "transcript").or(text(Some(run), "text"))?;
        let date = moment(run, &["startedAt", "transcribedAt", "replacedAt"]);
        Some(Run { text: words, provider: text(Some(run), "provider"), model: text(Some(run), "model"), date, is_current: false, index })
    })
}

/// The text of a picture or a document, then those it replaced.
fn extractions<'a>(of: &'a Object, provider: &str, model: &str) -> Vec<Run<'a>> {
    let current = text(Some(of), "text").map(|words| Run {
        text: words, provider: text(Some(of), provider), model: text(Some(of), model),
        date: moment(of, &["startedAt"]), is_current: true, index: 0,
    });
    current.into_iter().chain(earlier(of)).collect()
}

/// Every reading that the note still has: a current one of unknown make, what was heard while recording, the split by
/// voice, the newest made on a device, the newest from the cloud, then the rest.
fn variants(meta: &Object) -> Vec<Value> {
    let transcription = runs::transcription(meta.get("transcription"));
    let transcription = transcription.as_ref();
    let mut runs: Vec<Run> = Vec::new();
    if let Some(run) = transcription {
        let words = text(Some(run), "transcript").filter(|_| !is_realtime_copy(run));
        runs.extend(words.map(|words| Run {
            text: words, provider: raw(run, "provider"), model: raw(run, "model"),
            date: moment(run, &["startedAt", "transcribedAt"]), is_current: true, index: 0,
        }));
        runs.extend(earlier(run));
    }
    let document = object(meta, "document").map(|of| extractions(of, "textProvider", "textModel"));
    // The words in a recording's screenshots are not another reading of the recording.
    let ocr = object(meta, "ocr").filter(|ocr| raw(ocr, "source") != Some("screenshot"));
    let ocr = ocr.map(|of| extractions(of, "provider", "model"));
    let mut next = runs.iter().filter(|run| !run.is_current).map(|run| run.index + 1).max().unwrap_or(0);
    let mut others = Vec::new();
    for mut run in document.into_iter().chain(ocr).flatten() {
        if runs.iter().chain(&others).any(|known: &Run| known.text == run.text) {
            continue;
        }
        run.is_current &= !runs.iter().chain(&others).any(|known| known.is_current);
        if !run.is_current {
            run.index = next;
            next += 1;
        }
        others.push(run);
    }
    runs.append(&mut others);

    let told = |id: &str, kind: &str, run: &Run| {
        json!({"id":id, "kind":kind, "text":run.text, "provider":run.provider, "model":run.model, "date":run.date, "is_current":run.is_current})
    };
    let mut answer = Vec::new();
    if let Some(at) = runs.iter().position(|run| run.is_current && of_provider(run.provider).is_none()) {
        answer.push(told("current", "current", &runs.remove(at)));
    }
    if let Some(run) = transcription {
        if let Some(live) = text(Some(run), "localTranscript") {
            answer.push(json!({"id":"realtime", "kind":"realtime", "text":live, "provider":null, "model":null, "date":null,
                               "is_current":is_realtime_copy(run)}));
        }
        // Its text is in `speakers`: what a voice is called is a word of the screen's language.
        if let (Some(split), true) = (object(run, "speakerTurns"), Split::of(meta).is_some_and(|split| split.is_multi_speaker())) {
            answer.push(json!({"id":"speakers", "kind":"speakers", "text":null, "provider":"parakeet", "model":raw(split, "engine"),
                               "date":moment(split, &["createdAt"]), "is_current":false}));
        }
    }
    for (kind, name) in [(TranscriptKind::Local, "local"), (TranscriptKind::Cloud, "cloud")] {
        if let Some(at) = runs.iter().position(|run| of_provider(run.provider) == Some(kind)) {
            answer.push(told(name, name, &runs.remove(at)));
        }
    }
    answer.extend(runs.iter().map(|run| told(&format!("previous-{}", run.index), "previous", run)));
    answer
}

#[cfg(test)]
mod tests;
