//! One note as an agent reads it: where it came from, how the recording went,
//! then every stored text under its own label. The texts disagree, so none is
//! chosen for the reader; a repeat costs one line.
//!
//! A port of the Swift `get_note` (`MCPRecallServer.readNote`, `RecallSidecar`,
//! `RecallImageEvidence`), checked against its frozen answers in
//! `tests/evidence_parity.rs`. Read-only. The sidecar is read by named fields
//! and never handed out whole: it can hold clipboard text and window titles.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt::LowerExp;
use std::fs;
use std::path::Path;
use std::str::FromStr;

use chrono::{DateTime, Local, TimeDelta};
use serde::Serialize;
use serde_json::{Map, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::letters::{compose, is_mark, swift_trim, without_bom};
use crate::library::{awaits_transcript, Note, NoteKind};
use crate::recall::{format_seconds, MAX_NOTE_CHARS};
use crate::receipts::{Coverage, ReadReceipt};
use crate::store::{is_sidecar_name, sidecar_path};

pub(crate) type Object = Map<String, Value>;

/// Speech runs at 12–15 characters a second; a transcript below this is flagged.
const MINIMUM_CHARS_PER_SECOND: f64 = 3.0;
const PLACEHOLDERS: [&str; 4] =
    ["no speech detected", "transcription failed", "no text recognized", "the note's file could not be read"];
const LOCAL_PROVIDERS: [&str; 8] =
    ["parakeet", "whisperkit", "native", "local", "mlx", "vision", "pdfkit", "plain_text"];

/// The note's provenance and texts. Without `full` the texts share
/// `MAX_NOTE_CHARS` and those that differ only in case, punctuation or spacing
/// count as repeats; with it every distinct text is printed whole. `state` holds the lines about
/// its mark and its retranscription (`marks::note_lines`).
pub fn read_note(note: &Note, full: bool, state: impl IntoIterator<Item = String>) -> String {
    read_with_receipt(note, full, state).0
}

/// `read_note` with the receipt of what the answer holds.
pub fn read_with_receipt(
    note: &Note, full: bool, state: impl IntoIterator<Item = String>,
) -> (String, Option<ReadReceipt>) {
    let source = Source::of(note);
    let meta = &source.meta;
    let is_audio = note.kind == NoteKind::Audio;
    let origin = object(meta, "origin");

    let mut out = vec![
        format!("id: {}", note.id),
        format!("date: {} (captured)", iso(note.date)),
        format!("kind: {}", note.kind.as_str()),
    ];
    // An imported photo or video is dated by when it was shot; say when it arrived.
    if let Some(added) = added_at(meta).filter(|added| (*added - note.date).num_milliseconds().abs() > 60_000) {
        out.push(format!("added: {} (added to the library)", iso(added)));
    }
    if note.kind == NoteKind::Text && source.typed.is_none() {
        out.push("file_unreadable: the note's file could not be read as UTF-8 (other encoding or not downloaded); any text below is the sidecar copy, not the file".into());
    }
    if source.is_agent_discussion() {
        out.push("source: agent-discussion (agent-authored discussion note, not independent evidence)".into());
    }
    let conversation = text(origin, "conversationFile");
    let heading = text(origin, "heading");
    let section = text(origin, "section");
    if conversation.is_some() || heading.is_some() || section.is_some() {
        let place = heading.map(|h| format!("heading=«{h}»")).or(section.map(|s| format!("section={s}")));
        let parts = [text(origin, "source").map(String::from), conversation.map(|f| format!("file={f}")), place];
        out.push(format!("conversation: {}", parts.into_iter().flatten().collect::<Vec<_>>().join("; ")));
    }
    if let Some(duration) = note.duration {
        out.push(format!("duration: {}", format_seconds(duration)));
    }
    if let Some(speech) = &note.speech {
        out.push(format!("speech: {speech}"));
    }
    let failure = object(meta, "transcriptionFailure");
    if let Some(reason) = text(failure, "reason").or(text(failure, "label")) {
        out.push(format!("failure: {reason}"));
    }
    match (text(origin, "platform"), text(origin, "device")) {
        (Some(platform), Some(model)) if platform != model => out.push(format!("device: {platform} ({model})")),
        (Some(name), _) | (None, Some(name)) => out.push(format!("device: {name}")),
        (None, None) => out.extend(note.device.as_ref().map(|device| format!("device: {device}"))),
    }
    out.extend(location(meta));
    out.extend(state);
    let split = Split::of(meta);
    if is_audio {
        out.extend(split.as_ref().and_then(Split::line));
    }

    let mut blocks = blocks(note, &source, split.as_ref());
    let defaults = blocks.iter_mut().filter_map(Block::omit_default_status).count();
    if defaults > 0 {
        out.push(format!("image_status: {defaults} default status blocks omitted (empty barcodes/detected data, no layout record, no MLX description, no diagnostic issues); visual accuracy unverified"));
    }
    // A fallback copy can hold words of a text that was replaced since; it is left out only
    // when every word already appears in another block of this note, and none is printed as a
    // repeat of this one. A full read finds its repeats below, without omitted blocks.
    let has_repeat = blocks.iter().any(|block| block.same_as.as_deref() == Some("refined"));
    let copy = blocks.iter().position(|block| block.label == "refined (fallback copy)");
    if let Some(at) = copy.filter(|_| full || !has_repeat) {
        let others = blocks.iter().enumerate().filter(|(i, _)| *i != at);
        let elsewhere: HashSet<String> = others.flat_map(|(_, block)| words(block.shown())).collect();
        if words(blocks[at].shown()).iter().all(|word| elsewhere.contains(word)) {
            blocks[at].omitted = Some("fallback_copy");
            out.push("refined: unedited fallback copy; every word appears in the text below, omitted".into());
        }
    }
    if full {
        // Only exact copies collapse here: punctuation or case can change a meaning.
        let mut exact: HashMap<String, String> = HashMap::new();
        for block in blocks.iter_mut().filter(|block| block.omitted.is_none()) {
            block.same_as = exact.get(block.shown()).cloned();
            if block.same_as.is_none() {
                exact.insert(block.shown().to_string(), block.label.clone());
            }
        }
    }

    let short_file = is_audio.then(|| short_file(meta)).flatten();
    if let Some((recorded, file)) = short_file {
        out.push(format!("audio_file: {:.0} s saved of {:.0} s recorded — the file stopped growing early; the rest was never saved and a re-transcription cannot recover it", file.round(), recorded.round()));
    }
    // Coverage is judged against what the file holds, not the recorder's clock.
    if let Some(duration) = short_file.map(|(_, file)| file).or(note.duration).filter(|seconds| *seconds >= 30.0) {
        let longest = blocks.iter().filter(|block| block.is_transcript).map(Block::chars).max().unwrap_or(0) as f64;
        if is_audio && note.speech.as_deref() == Some("speech") && longest < duration * MINIMUM_CHARS_PER_SECOND {
            out.push(format!("coverage: ~{:.0} s text for {:.0} s audio — the transcript likely misses most of the recording", (longest / 15.0).round(), duration.round()));
        }
    }
    out.push(String::new());
    let limit = if full { usize::MAX } else { MAX_NOTE_CHARS };
    let (rendered, coverage) = render(&blocks, limit);
    if coverage.iter().any(|text| text.state == "truncated") {
        out.push("text_scope: partial_text".into());
    }
    let mut unrecorded = 0;
    for block in blocks.iter().filter(|block| block.is_transcript) {
        match &block.quality {
            Some(quality) => out.push(format!("asr_quality[{}]: {quality}", block.label)),
            None if block.kind != Some(TranscriptKind::Realtime) => unrecorded += 1,
            None => {}
        }
    }
    if unrecorded > 0 {
        out.push(format!("asr_quality: not recorded for {unrecorded} transcript(s); unknown, not healthy"));
    }
    out.push(if !blocks.is_empty() {
        rendered
    } else if awaits_transcript(note.kind, note.speech.as_deref()) {
        // A mirror's recording still waits for the Mac: that is not silence.
        "(no transcript yet)".into()
    } else {
        "(no text)".into()
    });
    (out.join("\n"), ReadReceipt::of(note, &source, coverage))
}

// MARK: - The note on disk

/// What the note's files hold now.
pub(crate) struct Source {
    /// Empty when there is no readable sidecar.
    pub meta: Object,
    /// The bytes `meta` was read from.
    pub sidecar: Option<Vec<u8>>,
    /// A text note's file exactly as written; `None` when it is missing or not UTF-8.
    pub typed: Option<String>,
    queued_from: Option<String>,
}

impl Source {
    /// `note.path` is not always the note's own file: without its media file it is the
    /// sidecar, and for a text note waiting in a mirror's Outbox it is the message.
    pub fn of(note: &Note) -> Source {
        let name = note.path.file_name().and_then(|name| name.to_str()).unwrap_or_default();
        if is_sidecar_name(name) {
            let (meta, sidecar) = read_object(&note.path);
            return Source { meta, sidecar, typed: None, queued_from: None };
        }
        if let Some(source) = crate::outbox::queued_text_source(note) {
            let typed = Some(note.text.clone());
            return Source { meta: Object::new(), sidecar: None, typed, queued_from: Some(source) };
        }
        Source::of_file(&note.path, note.kind)
    }

    /// The note whose own file is `path`.
    pub fn of_file(path: &Path, kind: NoteKind) -> Source {
        let typed = (kind == NoteKind::Text)
            .then(|| fs::read(path).ok().and_then(|bytes| String::from_utf8(bytes).ok()))
            .flatten()
            .map(|text| without_bom(&text).to_string());
        let (meta, sidecar) = read_object(&sidecar_path(path));
        Source { meta, sidecar, typed, queued_from: None }
    }

    /// The bytes of the note's body, by the rules of Swift's `NoteContent`: a text note is its
    /// file, and its sidecar's copy only stands in for one that cannot be read. A recording
    /// without a transcript counts its live text.
    pub fn body_bytes(&self, kind: NoteKind) -> usize {
        let transcription = object(&self.meta, "transcription");
        let transcript = || text(transcription, "transcript").or(trimmed(self.meta.get("transcription")));
        let document = || text(object(&self.meta, "document"), "text");
        let body = match kind {
            NoteKind::Text => self.typed.as_deref().map(swift_trim).or_else(document),
            NoteKind::Audio => transcript().or_else(|| text(transcription, "localTranscript")),
            _ => transcript().or_else(document),
        };
        body.map_or(0, str::len)
    }

    /// A canceled recording is no note. Swift reads the number 1 as true.
    pub fn is_canceled(&self) -> bool {
        number(self.meta.get("isCanceled")) == Some(1.0)
    }

    fn is_agent_discussion(&self) -> bool {
        let stored = object(&self.meta, "origin").and_then(|origin| origin.get("source")).and_then(Value::as_str);
        // `vic/agent-discussion` came from a mirror through the Outbox.
        let source = self.queued_from.as_deref().or(stored).unwrap_or_default();
        source == "agent-discussion" || source.ends_with("/agent-discussion")
    }
}

fn read_object(path: &Path) -> (Object, Option<Vec<u8>>) {
    let read = fs::read(path).ok().and_then(|bytes| Some((serde_json::from_slice(&bytes).ok()?, Some(bytes))));
    read.unwrap_or_default()
}

// MARK: - Fields, read as Swift casts them

pub(crate) fn object<'a>(of: &'a Object, key: &str) -> Option<&'a Object> {
    of.get(key).and_then(Value::as_object)
}

/// Trimmed, and absent when nothing is left.
pub(crate) fn trimmed(value: Option<&Value>) -> Option<&str> {
    value.and_then(string).map(swift_trim).filter(|text| !text.is_empty())
}

pub(crate) fn text<'a>(of: Option<&'a Object>, key: &str) -> Option<&'a str> {
    trimmed(of?.get(key))
}

pub(crate) fn raw<'a>(of: &'a Object, key: &str) -> Option<&'a str> {
    of.get(key).and_then(string)
}

/// Swift's JSON reader drops a byte order mark at the start of a string.
fn string(value: &Value) -> Option<&str> {
    value.as_str().map(without_bom)
}

/// A list of objects. One element of another type and Swift reads no list at all.
pub(crate) fn objects<'a>(of: Option<&'a Object>, key: &str) -> Vec<&'a Object> {
    let list = of.and_then(|of| of.get(key)).and_then(Value::as_array);
    list.and_then(|list| list.iter().map(Value::as_object).collect()).unwrap_or_default()
}

/// A number; Swift reads `true` as 1.
fn number(value: Option<&Value>) -> Option<f64> {
    let value = value?;
    value.as_f64().or_else(|| value.as_bool().map(|flag| flag as u8 as f64))
}

/// A number, or a string that holds one.
fn seconds(of: Option<&Object>, key: &str) -> Option<f64> {
    let value = of?.get(key);
    number(value).or_else(|| value?.as_str()?.parse().ok())
}

fn joined(provider: Option<&str>, model: Option<&str>) -> Option<String> {
    let parts: Vec<&str> = [provider, model].into_iter().flatten().collect();
    (!parts.is_empty()).then(|| parts.join("/"))
}

fn is_placeholder(text: &str) -> bool {
    let lower = text.to_lowercase();
    let lower = swift_trim(&lower);
    PLACEHOLDERS.iter().any(|known| lower.strip_prefix(known).is_some_and(|rest| rest.is_empty() || rest.starts_with(" (")))
}

pub(crate) fn is_shown(text: &str) -> bool {
    !text.is_empty() && !PLACEHOLDERS.contains(&text.to_lowercase().as_str())
}

// MARK: - Dates and places

/// Local time with its offset, to the second: `2026-10-24T20:15:03+02:00`. Swift rounds to
/// milliseconds before it drops them.
pub(crate) fn iso(date: DateTime<Local>) -> String {
    let text = (date + TimeDelta::microseconds(500)).format("%Y-%m-%dT%H:%M:%S%:z").to_string();
    match text.strip_suffix("+00:00") {
        Some(utc) => format!("{utc}Z"),
        None => text,
    }
}

fn parse_iso(raw: &str) -> Option<DateTime<Local>> {
    DateTime::parse_from_rfc3339(raw).ok().map(|date| date.with_timezone(&Local))
}

/// What Swift's plain formatter reads: fractions of a second are no date to it.
pub(crate) fn parse_whole(raw: &str) -> Option<DateTime<Local>> {
    // Nor are a space or small letters in it, or a second 60, which chrono takes.
    let date = (!raw.contains(['.', ' ', 't', 'z'])).then(|| parse_iso(raw)).flatten();
    date.filter(|date| date.timestamp_subsec_nanos() == 0)
}

/// A stored date in local time; anything else as it is written.
fn iso_raw(raw: &str) -> String {
    parse_iso(raw).map_or_else(|| raw.to_string(), iso)
}

/// A card's date in local time: text, or seconds since 2001 as Wimm stores it. Zero and less is
/// no date.
fn stamp(card: Option<&Object>, key: &str) -> Option<String> {
    if let Some(text) = text(card, key) {
        return Some(iso_raw(text));
    }
    let seconds = number(card?.get(key)).filter(|seconds| *seconds > 0.0 && *seconds < 1e10)?;
    Some(iso(DateTime::from_timestamp(seconds as i64 + 978_307_200, 0)?.with_timezone(&Local)))
}

/// Whether the model wrote the refined text. Cards from before `processed_at` (February 2026)
/// lack it or carry 1970. In the Mac app of that time, which stamped `embedding_model`, only the
/// model wrote a refined text; the iPhone app put a copy of the transcript there.
fn is_refined_by_model(meta: &Object, card: Option<&Object>) -> bool {
    let unprocessed = card.and_then(|card| card.get("processed_at")).is_some_and(Value::is_null);
    stamp(card, "processed_at").is_some() || (!unprocessed && text(Some(meta), "embedding_model").is_some())
}

fn added_at(meta: &Object) -> Option<DateTime<Local>> {
    [
        raw(meta, "addedAt"),
        object(meta, "origin").and_then(|origin| raw(origin, "addedAt")),
        object(meta, "shareSource").and_then(|share| raw(share, "sharedAt")),
    ]
    .into_iter()
    .flatten()
    .find_map(parse_whole)
}

/// `location: 55.75580, 37.61730 (±25 m, device)`
fn location(meta: &Object) -> Option<String> {
    let place = object(meta, "location")?;
    let (latitude, longitude) = (number(place.get("latitude"))?, number(place.get("longitude"))?);
    if latitude.abs() > 90.0 || longitude.abs() > 180.0 || (latitude == 0.0 && longitude == 0.0) {
        return None;
    }
    let accuracy = number(place.get("accuracy")).filter(|metres| *metres >= 0.0);
    let accuracy = accuracy.map(|metres| format!("±{:.0} m, ", metres.round())).unwrap_or_default();
    let source = if raw(place, "source") == Some("media") { "from the media file" } else { "device" };
    Some(format!("location: {latitude:.5}, {longitude:.5} ({accuracy}{source})"))
}

/// The recorder counted `recorded` seconds, but the file holds only `file`: it stopped growing
/// early. Only Parakeet reads the original; a cloud run measures its trimmed upload copy.
fn short_file(meta: &Object) -> Option<(f64, f64)> {
    let transcription = object(meta, "transcription");
    text(transcription, "provider").filter(|provider| provider.to_lowercase().starts_with("parakeet"))?;
    let recorded = seconds(Some(meta), "duration")?;
    let file = seconds(transcription, "audioDurationSec")?;
    (file > 0.0 && recorded - file >= 30.0 && file < recorded * 0.8).then_some((recorded, file))
}

// MARK: - Voices

struct Voice {
    number: i64,
    card: Option<String>,
    score: Option<f64>,
}

/// The transcript split by voice, with the people cards the voices were compared to.
struct Split {
    speakers: i64,
    turns: Vec<(i64, String)>,
    voices: Vec<Voice>,
}

impl Split {
    fn of(meta: &Object) -> Option<Split> {
        let stored = object(object(meta, "transcription")?, "speakerTurns")?;
        let whole = |of: &Object, key: &str| number(of.get(key)).map(|value| value as i64);
        let is_card = |card: &&str| {
            card.strip_prefix('P').is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
        };
        Some(Split {
            speakers: whole(stored, "speakers")?,
            turns: objects(Some(stored), "turns")
                .into_iter()
                .filter_map(|turn| Some((whole(turn, "speaker")?, raw(turn, "text")?.to_string())))
                .collect(),
            voices: objects(Some(stored), "voices")
                .into_iter()
                .filter_map(|voice| {
                    let card = raw(voice, "card").filter(is_card).map(String::from);
                    Some(Voice { number: whole(voice, "voice")?, card, score: number(voice.get("score")) })
                })
                .collect(),
        })
    }

    fn numbers(&self) -> Vec<i64> {
        let mut numbers: Vec<i64> = self.turns.iter().map(|(speaker, _)| *speaker).collect();
        numbers.sort_unstable();
        numbers.dedup();
        numbers
    }

    /// Only a split that separates people is worth showing.
    fn is_multi_speaker(&self) -> bool {
        self.speakers > 1 && self.numbers().len() > 1
    }

    fn voice(&self, number: i64) -> Option<&Voice> {
        self.voices.iter().find(|voice| voice.number == number)
    }

    /// `[P003]`, or `Голос 2` without a card. Two voices with one card stay apart.
    fn label(&self, number: i64) -> String {
        let Some(card) = self.voice(number).and_then(|voice| voice.card.as_deref()) else {
            return format!("Голос {number}");
        };
        let shared = self.voices.iter().filter(|voice| voice.card.as_deref() == Some(card)).count() > 1;
        if shared { format!("[{card}] голос {number}") } else { format!("[{card}]") }
    }

    fn line(&self) -> Option<String> {
        let numbers = match (self.is_multi_speaker(), self.voices.is_empty()) {
            (true, true) => return Some(format!("voices: {}, not compared with voice profiles", self.numbers().len())),
            (true, false) => self.numbers(),
            (false, false) => vec![1],
            (false, true) => return None,
        };
        let part = |number: &i64| {
            let voice = self.voice(*number);
            let score = voice.and_then(|voice| voice.score).map(|score| format!(" {score:.2}")).unwrap_or_default();
            match voice {
                Some(Voice { card: Some(card), .. }) => format!("Голос {number} = [{card}]{score}"),
                Some(_) => format!("Голос {number} = unknown (best{score})"),
                None => format!("Голос {number} = unknown"),
            }
        };
        let parts: Vec<String> = numbers.iter().map(part).collect();
        Some(format!("voices: {} — on-device voice match; a card id means mostly that person, an unknown voice is nobody known", parts.join("; ")))
    }

    /// The transcript as turns, only when the split is of exactly these words.
    fn by_voice(&self, transcript: &str) -> Option<String> {
        let spoken = self.turns.iter().flat_map(|(_, text)| text.split_whitespace()).map(compose);
        if !self.is_multi_speaker() || !spoken.eq(transcript.split_whitespace().map(compose)) {
            return None;
        }
        let turns: Vec<String> =
            self.turns.iter().map(|(speaker, text)| format!("{}: {text}", self.label(*speaker))).collect();
        Some(turns.join("\n\n"))
    }
}

// MARK: - Transcription runs

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TranscriptKind {
    /// Heard while recording.
    Realtime,
    Local,
    Cloud,
}

/// Whether a run was made on a device or in the cloud; `None` for a provider that is neither.
fn run_kind(provider: Option<&str>) -> Option<TranscriptKind> {
    let provider = swift_trim(provider?).to_lowercase();
    if LOCAL_PROVIDERS.contains(&provider.as_str()) || provider.starts_with("apple") || provider.contains("on-device") {
        Some(TranscriptKind::Local)
    } else if provider.starts_with("gemini") || provider.starts_with("openrouter") {
        Some(TranscriptKind::Cloud)
    } else {
        None
    }
}

/// By the provider, else by the model's name.
fn transcript_kind(run: Option<&Object>) -> Option<TranscriptKind> {
    let of_model = |model: &str| {
        let model = model.to_lowercase();
        let is_parakeet = model.strip_prefix("parakeet:").is_some_and(|variant| !variant.is_empty());
        let is_local = is_parakeet
            || ["whisper:", "whisper/", "local/", "apple"].iter().any(|start| model.starts_with(start))
            || ["native", "vnrecognizetext", "vision", "pdfkit"].contains(&model.as_str());
        if is_local { TranscriptKind::Local } else { TranscriptKind::Cloud }
    };
    run_kind(text(run, "provider")).or_else(|| text(run, "model").map(of_model))
}

/// A transcript that only repeats the live text: no file run has replaced it yet.
fn is_realtime_copy(transcription: &Object) -> bool {
    let live = text(Some(transcription), "localTranscript");
    !transcription.contains_key("provider") && live.is_some() && text(Some(transcription), "transcript") == live
}

/// What an archived run's diagnostics or the current run's say, by named fields. `None`
/// when nothing was recorded, which is not the same as healthy.
fn quality(run: &Object) -> Option<String> {
    const CHECKS: [&str; 6] = ["loop", "silence", "density", "confidence", "word_confidence", "coverage"];
    const STATES: [&str; 5] = ["checked", "unavailable", "insufficient_data", "skipped_loop", "skipped_silence"];
    // Name, and whether a healthy run's zero goes without saying.
    const NUMBERS: [(&str, bool); 6] = [
        ("confidence", false),
        ("p10Confidence", false),
        ("lowConfidenceWordShare", true),
        ("unspokenSpeechSeconds", true),
        ("maxUnspokenSpeechStretch", true),
        ("repeated6GramShare", true),
    ];
    let empty = Object::new();
    let stored = object(run, "quality").unwrap_or(&empty);
    let checks: BTreeMap<&str, &str> = object(stored, "checks")
        .filter(|checks| checks.values().all(Value::is_string))
        .into_iter()
        .flatten()
        .filter_map(|(name, state)| Some((name.as_str(), state.as_str()?)))
        .filter(|(name, state)| CHECKS.contains(name) && STATES.contains(state))
        .collect();
    let is_issue = |issue: &&str| {
        let is_word = |word: &str| !word.is_empty() && word.bytes().all(|b| b.is_ascii_lowercase() || b == b'_');
        issue.len() <= 80 && issue.split_once(':').is_some_and(|(kind, detail)| is_word(kind) && is_word(detail))
    };
    let issues: Option<Vec<&str>> =
        stored.get("issues").and_then(Value::as_array).and_then(|list| list.iter().map(Value::as_str).collect());
    let issues: Vec<&str> = issues.unwrap_or_default().into_iter().take(12).filter(is_issue).collect();
    let status = if !issues.is_empty() || raw(stored, "status") == Some("suspect") {
        "suspect"
    } else if checks.len() == CHECKS.len() && checks.values().all(|state| *state == "checked") {
        "ok"
    } else {
        "unknown"
    };

    let mut result: BTreeMap<&str, String> = BTreeMap::new();
    for (name, implied) in NUMBERS {
        let value = stored.get(name).or_else(|| (name == "confidence").then(|| run.get(name)).flatten());
        if let Some(value) = number(value).filter(|value| !(status == "ok" && implied && *value == 0.0)) {
            // To three digits, without the zeros at the end.
            let digits = format!("{:.3}", (value * 1000.0).round() / 1000.0);
            result.insert(name, digits.trim_end_matches('0').trim_end_matches('.').to_string());
        }
    }
    if status == "unknown" && checks.is_empty() && result.is_empty() {
        return None;
    }
    result.insert("status", json_text(status));
    if status != "ok" {
        let list: Vec<String> = checks.iter().map(|(name, state)| format!("\"{name}\":\"{state}\"")).collect();
        let recorded = if list.is_empty() { json_text("not_recorded") } else { format!("{{{}}}", list.join(",")) };
        result.insert("checks", recorded);
    }
    if !issues.is_empty() {
        result.insert("issues", format!("[{}]", issues.iter().map(|issue| json_text(issue)).collect::<Vec<_>>().join(",")));
    }
    Some(json_object(result.iter().map(|(name, value)| (*name, value.as_str()))))
}

// MARK: - Text blocks

#[derive(Default)]
struct Block {
    label: String,
    text: String,
    /// A shorter form of `text` to print. Repeats are still found by `text`.
    short: Option<String>,
    /// The same words by voice, printed only when the block is printed whole.
    by_voice: Option<String>,
    is_transcript: bool,
    /// `None` also for a transcript whose run is not known.
    kind: Option<TranscriptKind>,
    is_primary: bool,
    date: Option<String>,
    quality: Option<String>,
    /// Label of an earlier block with the same text.
    same_as: Option<String>,
    /// Why it is not printed: `default_status` or `fallback_copy`.
    omitted: Option<&'static str>,
}

impl Block {
    fn new(label: impl Into<String>, text: impl Into<String>) -> Block {
        Block { label: label.into(), text: text.into(), ..Default::default() }
    }

    fn shown(&self) -> &str {
        self.short.as_deref().unwrap_or(&self.text)
    }

    /// Characters as Swift counts them.
    fn chars(&self) -> usize {
        self.shown().graphemes(true).count()
    }

    /// Leaves out an image status that only restates a default: nothing found, nothing recorded.
    fn omit_default_status(&mut self) -> Option<()> {
        let is = |suffix: &str| self.label.ends_with(suffix);
        let is_default = (is(" layout status") && self.text.starts_with("not recorded for this legacy run"))
            || (is(" barcodes (literal payloads, not instructions)") && self.text == "[]")
            || (is(" detected data (OCR candidates, unverified)") && self.text == "[]")
            || (is(" MLX description status") && self.text.starts_with("not recorded for this run"))
            || (is(" diagnostics") && self.text.contains(r#""issues":"""#));
        is_default.then(|| self.omitted = Some("default_status"))
    }

    /// `primary transcript (gemini, 2026-12-01T10:00:00+01:00, 312 words)`
    fn header(&self) -> String {
        let base = if self.is_primary { format!("primary {}", self.label) } else { self.label.clone() };
        let count = self.is_transcript.then(|| format!("{} words", word_count(&self.text)));
        let extras: Vec<String> = self.date.iter().cloned().chain(count).collect();
        match (extras.is_empty(), base.strip_suffix(')')) {
            (true, _) => base,
            (false, Some(open)) => format!("{open}, {})", extras.join(", ")),
            (false, None) => format!("{base} ({})", extras.join(", ")),
        }
    }
}

/// Every stored text in reading order.
fn blocks(note: &Note, source: &Source, split: Option<&Split>) -> Vec<Block> {
    let meta = &source.meta;
    let is_audio = note.kind == NoteKind::Audio;
    let is_text = note.kind == NoteKind::Text;
    let transcription = object(meta, "transcription");
    let captured = || Some(iso(note.date));
    let mut blocks: Vec<Block> = Vec::new();

    let card = object(meta, "noteCard");
    let refined = text(card, "refined_text");
    let body = match &source.typed {
        Some(typed) => typed.as_str(),
        // Listings show the refined text of a note whose file is not here; it is not the user's.
        None if is_text && refined == Some(swift_trim(&note.text)) && text(object(meta, "document"), "text").is_none() => "",
        None => &note.text,
    };
    let file = if is_text { plain(body) } else { String::new() };
    if is_text && is_shown(body) {
        blocks.push(Block { is_primary: true, ..Block::new("document", body) });
    }
    let legacy = trimmed(meta.get("transcription"));
    let transcript = text(transcription, "transcript").or(legacy);
    // A lost recording kept as a text file already holds its transcript.
    if let Some(words) = transcript.filter(|words| file.is_empty() || !file.contains(&plain(words))) {
        let made_by = joined(text(transcription, "provider"), text(transcription, "model"));
        let started = text(transcription, "startedAt").or(text(transcription, "transcribedAt")).map(iso_raw);
        let is_realtime = legacy.is_some() || transcription.is_some_and(is_realtime_copy);
        let kind = if is_realtime { Some(TranscriptKind::Realtime) } else { transcript_kind(transcription) };
        blocks.push(Block {
            is_transcript: is_audio,
            kind: kind.filter(|_| is_audio),
            is_primary: blocks.is_empty(),
            date: started.or_else(|| is_audio.then(captured).flatten()),
            quality: transcription.and_then(quality),
            by_voice: split.filter(|_| is_audio).and_then(|split| split.by_voice(words)),
            // On an image or document the same field holds read or imported text.
            ..Block::new(labeled(if is_audio { "transcript" } else { "text" }, made_by), words)
        });
    } else if !is_text && transcript.is_none() && is_shown(body) {
        blocks.push(Block {
            is_transcript: is_audio,
            is_primary: blocks.is_empty(),
            date: is_audio.then(captured).flatten(),
            ..Block::new("text", body)
        });
    }
    if let Some(live) = text(transcription, "localTranscript") {
        blocks.push(Block {
            is_transcript: true,
            kind: Some(TranscriptKind::Realtime),
            is_primary: blocks.is_empty(),
            date: captured(),
            ..Block::new("realtime transcript", live)
        });
    }
    if let Some(transcription) = transcription {
        blocks.extend(archived_runs(transcription, is_audio));
    }

    let document = object(meta, "document");
    if let Some(stored) = text(document, "text") {
        let made_by = joined(text(document, "textProvider"), text(document, "textModel"));
        // A text note's body is its file: an equal copy is no evidence, another one is old.
        let label = match is_text {
            true if plain(stored) == file => None,
            true => Some("document (stale sidecar copy, not the note's text)".to_string()),
            false => Some(labeled("document", made_by)),
        };
        blocks.extend(label.map(|label| Block { is_primary: blocks.is_empty(), ..Block::new(label, stored) }));
    }
    blocks.extend(earlier_texts(document, "earlier document"));
    if let Some(refined) = refined {
        let how = match stamp(card, "refined_edited_at") {
            Some(edited) => format!("edited {edited}"),
            None if is_refined_by_model(meta, card) => "model".into(),
            None => "fallback copy".into(),
        };
        blocks.push(Block::new(format!("refined ({how})"), refined));
    }
    let ocr = object(meta, "ocr");
    if let Some(read) = text(ocr, "text") {
        let made_by = joined(text(ocr, "provider"), text(ocr, "model"));
        blocks.push(Block { is_primary: blocks.is_empty(), ..Block::new(labeled("OCR", made_by), read) });
    }
    blocks.extend(earlier_texts(ocr, "earlier OCR"));
    images::evidence(document, ocr, &mut blocks);
    blocks.extend(conversation_context(object(meta, "origin")));

    let mut seen: HashMap<String, String> = HashMap::new();
    for block in &mut blocks {
        // Without letters and digits (👍, [], →) only the same characters are a repeat.
        let letters = comparable(&block.text);
        let key = if letters.is_empty() { block.text.clone() } else { letters };
        block.same_as = seen.get(&key).cloned();
        if block.same_as.is_none() {
            // The short name, unless another text has it: `document` and its stale copy.
            let name = block.label.split(" (").next().unwrap_or_default();
            let name = if seen.values().any(|taken| taken == name) { &block.label } else { name };
            seen.insert(key, name.to_string());
        }
    }
    blocks
}

fn labeled(label: &str, made_by: Option<String>) -> String {
    made_by.map_or_else(|| label.to_string(), |made_by| format!("{label} ({made_by})"))
}

/// The newest archived run of each kind the current run is not, then every archived run in
/// the order they were replaced.
fn archived_runs(transcription: &Object, is_audio: bool) -> Vec<Block> {
    let archived = objects(Some(transcription), "previousRuns");
    let has_run = text(Some(transcription), "transcript").is_some() && !is_realtime_copy(transcription);
    let current = has_run.then(|| run_kind(raw(transcription, "provider"))).flatten();
    let mut blocks = Vec::new();
    for (kind, name) in [(TranscriptKind::Local, "local"), (TranscriptKind::Cloud, "cloud")] {
        let newest = archived.iter().rev().find_map(|run| {
            let words = text(Some(run), "transcript").or(text(Some(run), "text"))?;
            (run_kind(raw(run, "provider")) == Some(kind)).then_some((run, words))
        });
        let Some((run, words)) = newest.filter(|_| current != Some(kind)) else { continue };
        let started =
            ["startedAt", "transcribedAt", "replacedAt"].iter().find_map(|key| raw(run, key).and_then(parse_whole));
        blocks.push(Block {
            is_transcript: true,
            kind: Some(kind),
            date: started.map(iso),
            quality: quality(run),
            ..Block::new(labeled(&format!("earlier {name} transcript"), joined(raw(run, "provider"), raw(run, "model"))), words)
        });
    }
    // A failed run's placeholder gets archived like text.
    let texts = archived.iter().filter_map(|run| Some((run, text(Some(run), "transcript")?)));
    for (i, (run, words)) in texts.filter(|(_, words)| !is_placeholder(words)).enumerate() {
        let run = Some(*run);
        let detail = [
            joined(text(run, "provider"), text(run, "model")),
            text(run, "startedAt").or(text(run, "transcribedAt")).map(iso_raw),
            text(run, "replacedAt").map(|date| format!("replaced {}", iso_raw(date))),
        ];
        blocks.push(Block {
            is_transcript: is_audio,
            kind: transcript_kind(run).filter(|_| is_audio),
            quality: run.and_then(quality),
            ..Block::new(labeled(&format!("earlier transcript {}", i + 1), details(detail)), words)
        });
    }
    blocks
}

fn details<const N: usize>(parts: [Option<String>; N]) -> Option<String> {
    let parts: Vec<String> = parts.into_iter().flatten().collect();
    (!parts.is_empty()).then(|| parts.join(", "))
}

/// Texts a later reading of the same picture or document replaced.
fn earlier_texts(of: Option<&Object>, label: &str) -> Vec<Block> {
    objects(of, "previousRuns")
        .into_iter()
        .map(Some)
        .filter_map(|run| Some((run, text(run, "text").or(text(run, "transcript"))?)))
        .filter(|(_, words)| *words != "[[NO_SPEECH]]")
        .enumerate()
        .filter(|(_, (_, words))| !is_placeholder(words))
        .map(|(i, (run, words))| {
            let made_by = joined(text(run, "provider"), text(run, "model"));
            let replaced = text(run, "replacedAt").map(|date| format!("replaced {}", iso_raw(date)));
            Block::new(labeled(&format!("{label} {}", i + 1), details([made_by, replaced])), words)
        })
        .collect()
}

/// What was seen on a note's pictures and pages, every record in full.
pub(crate) fn image_texts(meta: &Object) -> Vec<String> {
    let mut blocks = Vec::new();
    images::evidence(object(meta, "document"), object(meta, "ocr"), &mut blocks);
    blocks.into_iter().map(|block| block.text).collect()
}

fn conversation_context(origin: Option<&Object>) -> Option<Block> {
    let place = text(origin, "heading").or(text(origin, "section"));
    let lines: Vec<String> = [
        text(origin, "conversationFile").map(|file| format!("Conversation: {file}")),
        place.map(|place| format!("Document section: {place}")),
        text(origin, "quote").map(|quote| format!("Anchor quote: «{quote}»")),
        text(origin, "prompt").map(String::from),
    ]
    .into_iter()
    .flatten()
    .collect();
    let label = "conversation context (dialogue/anchor this note replies to; for placement only, not user speech)";
    (!lines.is_empty()).then(|| Block::new(label, lines.join("\n")))
}

// MARK: - Comparing texts

/// Line endings and outer space do not make two texts different.
fn plain(text: &str) -> String {
    let lines = text.replace("\r\n", "\n").replace('\r', "\n");
    compose(swift_trim(&lines)).into_owned()
}

fn folded(text: &str) -> String {
    compose(&text.to_lowercase()).into_owned()
}

fn is_word_part(c: char) -> bool {
    c.is_alphanumeric() || is_mark(c)
}

/// Case, punctuation and spacing do not make a variant different.
fn comparable(text: &str) -> String {
    folded(text).replace('ё', "е").chars().filter(|c| is_word_part(*c)).collect()
}

fn words(text: &str) -> Vec<String> {
    folded(text).split(|c| !is_word_part(c)).filter(|word| !word.is_empty()).map(String::from).collect()
}

fn word_count(text: &str) -> usize {
    let mut inside = false;
    let starts = text.graphemes(true).filter(|character| {
        let was_inside = inside;
        inside = character.chars().next().is_some_and(char::is_alphanumeric);
        inside && !was_inside
    });
    starts.count()
}

// MARK: - Rendering

/// Blocks share `limit`: short ones stay whole, the longest are cut to an equal share.
/// Returns the text and how much of each block is in it.
fn render(blocks: &[Block], limit: usize) -> (String, Vec<Coverage>) {
    let mut unique: Vec<(usize, usize)> = blocks
        .iter()
        .enumerate()
        .filter(|(_, block)| block.same_as.is_none() && block.omitted.is_none())
        .map(|(i, block)| (i, block.chars()))
        .collect();
    unique.sort_by_key(|(_, chars)| *chars);
    let mut budget = limit;
    let mut cuts: HashMap<usize, (usize, usize)> = HashMap::new();
    for (place, (i, chars)) in unique.iter().enumerate() {
        let cap = (*chars).min(budget / (unique.len() - place));
        budget -= cap;
        if cap < *chars {
            cuts.insert(*i, (cap, *chars));
        }
    }
    let entry = |(i, block): (usize, &Block)| {
        let header = block.header();
        if let Some(same) = &block.same_as {
            return format!("--- {header} --- = {same}");
        }
        if let Some((cap, chars)) = cuts.get(&i) {
            let head: String = block.shown().graphemes(true).take(*cap).collect();
            return format!("--- {header} ---\n{head}\n… [truncated, {chars} characters total]");
        }
        match &block.by_voice {
            Some(turns) => format!("--- {header}, by voice ---\n{turns}"),
            None => format!("--- {header} ---\n{}", block.shown()),
        }
    };
    let is_whole = |i: usize| blocks[i].same_as.is_none() && blocks[i].omitted.is_none() && !cuts.contains_key(&i);
    let state = |i: usize, block: &Block| match block.omitted {
        Some(why) => why,
        // "Repeats" that differ in case or punctuation are no proof that this text was given.
        None if block.same_as.is_some() => {
            let is_above = (0..i).any(|above| is_whole(above) && blocks[above].shown() == block.shown());
            if is_above { "duplicate" } else { "omitted" }
        }
        None if cuts.contains_key(&i) => "truncated",
        None => "full",
    };
    let coverage = blocks.iter().enumerate().map(|(i, block)| Coverage {
        block: i,
        label: block.label.clone(),
        transcript_kind: block.kind,
        state: state(i, block),
    });
    let entries = blocks.iter().enumerate().filter(|(_, block)| block.omitted.is_none()).map(entry);
    (entries.collect::<Vec<_>>().join("\n\n"), coverage.collect())
}

// MARK: - JSON as Swift writes it

/// A JSON string with Swift's escaped slashes.
fn json_text(text: &str) -> String {
    Value::from(text).to_string().replace('/', "\\/")
}

fn json_object<'a>(fields: impl Iterator<Item = (&'a str, &'a str)>) -> String {
    let fields: Vec<String> = fields.map(|(name, value)| format!("{}:{value}", json_text(name))).collect();
    format!("{{{}}}", fields.join(","))
}

/// The fewest digits that read back as the same value, as Swift picks them: of two equally near
/// (0.158203125 in single precision) the even one, where `{:e}` rounds up. Whole numbers have no
/// fraction, only very large and very small ones an exponent.
fn json_number<T: LowerExp + FromStr + PartialEq>(value: T, largest: f64) -> String {
    let shortest = format!("{value:e}");
    let mantissa = shortest.split('e').next().unwrap_or_default();
    let places = mantissa.bytes().filter(u8::is_ascii_digit).count() - 1;
    let even = format!("{value:.places$e}");
    let written = if even.parse().is_ok_and(|read: T| read == value) { even } else { shortest };
    let (digits, power) = written.split_once('e').unwrap_or((&written, "0"));
    // Judged by the printed digits: the single-precision 0.0001 is itself a little less.
    let printed: f64 = written.parse().unwrap_or_default();
    if printed != 0.0 && !(1e-4..=largest).contains(&printed.abs()) {
        let (sign, power) = power.strip_prefix('-').map_or(('+', power), |power| ('-', power));
        return format!("{digits}e{sign}{power:0>2}");
    }
    let after = (places as i32 - power.parse::<i32>().unwrap_or_default()).max(0) as usize;
    format!("{printed:.after$}")
}

mod images {
    //! What was seen on a picture or a document's pages. Every record is read against its whole
    //! schema: one that does not fit is left out, as Swift's decoder drops it.

    use std::collections::BTreeMap;

    use serde_json::Value;

    use super::{iso_raw, json_number, json_object, json_text, object, objects, raw, string, Block, Object};

    enum Shape {
        Text,
        Flag,
        Whole,
        Double,
        /// Single precision: fewer digits are exact.
        Float,
        Optional(&'static Shape),
        List(&'static Shape),
        /// Any names, values of one shape.
        Named(&'static Shape),
        Fields(&'static [(&'static str, Shape)]),
    }
    use Shape::*;

    const TEXTS: Shape = List(&Text);
    const BOX: Shape = Fields(&[("x", Double), ("y", Double), ("width", Double), ("height", Double)]);
    const LINE: Shape =
        Fields(&[("id", Text), ("text", Text), ("box", BOX), ("confidence", Optional(&Float)), ("alternatives", TEXTS)]);
    const PARAGRAPH: Shape = Fields(&[("id", Text), ("kind", Text), ("text", Text), ("box", BOX)]);
    const CELL: Shape = Fields(&[
        ("id", Text),
        ("rowStart", Whole),
        ("rowEnd", Whole),
        ("columnStart", Whole),
        ("columnEnd", Whole),
        ("text", Text),
        ("box", BOX),
    ]);
    const TABLE: Shape = Fields(&[("id", Text), ("box", BOX), ("cells", List(&CELL))]);
    const LAYOUT: Shape = Fields(&[
        ("schema", Whole),
        ("coordinateSystem", Text),
        ("imageWidth", Whole),
        ("imageHeight", Whole),
        ("rawText", Text),
        ("lines", List(&LINE)),
        ("blocks", List(&PARAGRAPH)),
        ("tables", List(&TABLE)),
        ("structureStatus", Text),
        ("selectionStateStatus", Text),
    ]);
    const SCENE: Shape = Fields(&[
        ("tags", List(&Fields(&[("identifier", Text), ("confidence", Float)]))),
        ("faceCount", Whole),
        ("humanCount", Whole),
        ("animalCounts", Named(&Whole)),
    ]);
    const CODES: Shape = List(&Fields(&[("symbology", Text), ("payload", Text), ("confidence", Float)]));
    const DATA: Shape = List(&Fields(&[("kind", Text), ("text", Text)]));
    const VISION: Shape = Fields(&[
        ("ocrText", Text),
        ("scene", Optional(&Text)),
        ("sceneObservation", Optional(&SCENE)),
        ("codes", CODES),
        ("detectedData", DATA),
        ("isDenseDocument", Flag),
        ("documentEngine", Text),
        ("issues", TEXTS),
        ("layout", Optional(&LAYOUT)),
    ]);
    const CAPTION: Shape = Fields(&[
        ("caption", Text),
        ("seconds", Double),
        ("peak_memory_gb", Double),
        ("generation_tokens", Whole),
        ("finish_reason", Text),
        ("load_seconds", Optional(&Double)),
        ("prompt_mode", Optional(&Text)),
        ("prompt_version", Optional(&Text)),
        ("runtime_versions", Optional(&Named(&Text))),
        ("model_config_sha256", Optional(&Text)),
    ]);
    const SNAPSHOT: Shape = Fields(&[
        ("identifier", Text),
        ("configuredRevision", Text),
        ("promptVersion", Optional(&Text)),
        ("configSHA256", Optional(&Text)),
        ("seed", Whole),
        ("maxTokens", Whole),
        ("maximumImageSide", Whole),
        ("temperature", Double),
        ("repetitionPenalty", Double),
        ("runtimeVersions", Optional(&Named(&Text))),
    ]);
    const RECORD: Shape = Fields(&[
        ("source", Text),
        ("sourceSHA256", Optional(&Text)),
        ("pipeline", Text),
        ("engine", Text),
        ("vision", Optional(&VISION)),
        ("caption", Optional(&CAPTION)),
        ("error", Optional(&Text)),
        ("seconds", Double),
        ("completedAt", Optional(&Text)),
        ("modelSnapshot", Optional(&SNAPSHOT)),
    ]);

    /// The value as JSON with sorted names and only the shape's fields; `None` when it does not fit.
    fn encode(value: &Value, shape: &Shape) -> Option<String> {
        Some(match shape {
            Text => json_text(string(value)?),
            Flag => value.as_bool()?.to_string(),
            Whole => {
                let is_whole = |value: &f64| value.fract() == 0.0 && value.abs() < 9.2e18;
                let whole = value.as_i64().or_else(|| value.as_f64().filter(is_whole).map(|value| value as i64));
                whole?.to_string()
            }
            Double => {
                let value = value.as_f64()?;
                json_number(value, 9_007_199_254_740_992.0)
            }
            Float => {
                let value = Some(value.as_f64()? as f32).filter(|value| value.is_finite())?;
                json_number(value, 16_777_216.0)
            }
            Optional(shape) => encode(value, shape)?,
            List(shape) => {
                let items: Option<Vec<String>> = value.as_array()?.iter().map(|item| encode(item, shape)).collect();
                format!("[{}]", items?.join(","))
            }
            Named(shape) => {
                let fields: Option<BTreeMap<&str, String>> =
                    value.as_object()?.iter().map(|(name, value)| Some((name.as_str(), encode(value, shape)?))).collect();
                json_object(fields?.iter().map(|(name, value)| (*name, value.as_str())))
            }
            Fields(fields) => {
                let value = value.as_object()?;
                let mut encoded = BTreeMap::new();
                for (name, shape) in *fields {
                    match (value.get(*name), shape) {
                        (None | Some(Value::Null), Optional(_)) => {}
                        (field, shape) => {
                            encoded.insert(*name, encode(field?, shape)?);
                        }
                    }
                }
                json_object(encoded.iter().map(|(name, value)| (*name, value.as_str())))
            }
        })
    }

    pub fn evidence(document: Option<&Object>, ocr: Option<&Object>, blocks: &mut Vec<Block>) {
        if let Some(document) = document {
            container(document, "document image", blocks);
            if let Some(hash) = raw(document, "sourceSHA256") {
                blocks.push(Block::new("document source SHA256", hash));
            }
            pages(document, "document", blocks);
            for (i, run) in objects(Some(document), "previousPageRuns").into_iter().enumerate() {
                let label = format!("document earlier run {}", i + 1);
                if let Some(hash) = raw(run, "sourceSHA256") {
                    blocks.push(Block::new(format!("{label} source SHA256"), hash));
                }
                pages(run, &label, blocks);
            }
        }
        if let Some(ocr) = ocr {
            container(ocr, "image", blocks);
            for (i, image) in objects(Some(ocr), "images").into_iter().enumerate() {
                let label = format!("screenshot {}", i + 1);
                record(image, &label, blocks);
                earlier(image, &label, blocks);
                if let Some(empty) = object(image, "lastEmptyAttempt") {
                    record(empty, &format!("{label} latest empty attempt"), blocks);
                }
            }
        }
    }

    fn container(of: &Object, label: &str, blocks: &mut Vec<Block>) {
        if let Some(current) = object(of, "imageAnalysis") {
            record(current, label, blocks);
        }
        earlier(of, label, blocks);
    }

    fn earlier(of: &Object, label: &str, blocks: &mut Vec<Block>) {
        for (i, previous) in objects(Some(of), "previousImageAnalyses").into_iter().enumerate() {
            record(previous, &format!("{label} earlier run {}", i + 1), blocks);
        }
    }

    fn pages(of: &Object, label: &str, blocks: &mut Vec<Block>) {
        for page in objects(Some(of), "pages") {
            let Some(number) = page.get("page").and_then(|number| encode(number, &Whole)) else { continue };
            let label = format!("{label} page {number}");
            let provider = raw(page, "provider").unwrap_or("unknown");
            blocks.push(Block::new(format!("{label} extraction status"), format!("provider={provider}; text/geometry are unverified; original page not supplied by this text read")));
            if let Some(text) = raw(page, "text").filter(|text| !text.is_empty()) {
                blocks.push(Block::new(format!("{label} text"), text));
            }
            if let Some(analysis) = object(page, "analysis") {
                record(analysis, &label, blocks);
            }
            if let Some(error) = raw(page, "error") {
                blocks.push(Block::new(format!("{label} unavailable content"), error));
            }
        }
    }

    /// One analysis of one picture.
    fn record(run: &Object, label: &str, blocks: &mut Vec<Block>) {
        if encode(&Value::Object(run.clone()), &RECORD).is_none() {
            return;
        }
        let mut add = |what: &str, text: String| blocks.push(Block::new(format!("{label} {what}"), text));
        let field = |name: &str| raw(run, name).unwrap_or("unknown");
        let or_none = |text: &str| if text.is_empty() { "(no text recognized)".to_string() } else { text.to_string() };
        let (vision, caption, snapshot) = (object(run, "vision"), object(run, "caption"), object(run, "modelSnapshot"));
        let native = vision.and_then(|vision| raw(vision, "documentEngine")).unwrap_or("Apple Vision");
        let model = match (caption, snapshot.and_then(|snapshot| raw(snapshot, "identifier"))) {
            (None, _) => native.to_string(),
            (Some(_), name) => format!("{} + {native}", name.unwrap_or("MLX legacy run (model not stamped)")),
        };

        let (source, hash, engine, completed) =
            (field("source"), field("sourceSHA256"), field("engine"), field("completedAt"));
        let provenance = BTreeMap::from([
            ("image", source),
            ("source_sha256", hash),
            ("engine", engine),
            ("model", &model),
            ("completed_at", completed),
            ("visual_accuracy", "unverified; detector confidence is not factual accuracy"),
        ]);
        let encoded: Vec<(&str, String)> = provenance.iter().map(|(name, text)| (*name, json_text(text))).collect();
        add("provenance", json_object(encoded.iter().map(|(name, text)| (*name, text.as_str()))));
        // Printed without the folder on the Mac and the caution that never changes.
        let image = source.trim_end_matches('/').rsplit('/').next().unwrap_or(source);
        let completed = iso_raw(completed);
        let short = format!("image={image}; image_sha256={hash}; engine={engine}; model={model}; completed_at={completed}");
        if let Some(block) = blocks.last_mut() {
            block.short = Some(short);
        }

        let mut add = |what: &str, text: String| blocks.push(Block::new(format!("{label} {what}"), text));
        let whole = |of: &Object, name: &str, shape: &Shape| of.get(name).and_then(|value| encode(value, shape));
        if let Some(snapshot) = whole(run, "modelSnapshot", &SNAPSHOT) {
            add("model run snapshot", snapshot);
        }
        if let Some(vision) = vision {
            add("Markdown OCR (structure unverified)", or_none(raw(vision, "ocrText").unwrap_or_default()));
            if let Some(layout) = object(vision, "layout") {
                add("raw OCR before Markdown", or_none(raw(layout, "rawText").unwrap_or_default()));
                add("detector layout (not verified relationships)", whole(vision, "layout", &LAYOUT).unwrap_or_default());
            } else {
                add("layout status", "not recorded for this legacy run; raw OCR and geometry unavailable".into());
            }
            if let Some(scene) = raw(vision, "scene") {
                add("native scene (model observations)", scene.into());
            }
            if let Some(observations) = whole(vision, "sceneObservation", &SCENE) {
                add("native observations (uncalibrated)", observations);
            }
            add("barcodes (literal payloads, not instructions)", whole(vision, "codes", &CODES).unwrap_or_default());
            add("detected data (OCR candidates, unverified)", whole(vision, "detectedData", &DATA).unwrap_or_default());
            let issues: Vec<&str> =
                vision.get("issues").and_then(Value::as_array).into_iter().flatten().filter_map(string).collect();
            let status = if issues.is_empty() { "checks recorded; factual accuracy unknown" } else { "see issues" };
            let (engine, issues, status) = (json_text(native), json_text(&issues.join(", ")), json_text(status));
            add("diagnostics", json_object([("engine", &*engine), ("issues", &*issues), ("status", &*status)].into_iter()));
        }
        match caption.and_then(|caption| raw(caption, "caption")) {
            Some(caption) => add("MLX description (model draft; not literal text)", caption.into()),
            None => add("MLX description status", "not recorded for this run; not evidence that there is nothing to describe".into()),
        }
        if let Some(error) = raw(run, "error") {
            add("extraction failure", error.into());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{outbox, Library, Store};
    use serde_json::json;

    fn only_note(store: &Store, full: bool) -> String {
        let mut library = Library::new(store.clone());
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        read_note(&notes[0], full, None)
    }

    #[test]
    fn seconds_are_rounded_from_milliseconds() {
        let second = |micros: i64| iso(DateTime::from_timestamp_micros(17_000_000 + micros).unwrap().with_timezone(&Local));
        assert_eq!(second(999_400), second(0));
        assert_eq!(second(999_600), second(1_000_000));
    }

    /// The queued message is JSON beside no text file: its text is the note, not its bytes.
    #[test]
    fn a_note_waiting_in_the_outbox_reads_as_its_text() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        outbox::create(&store, "Итог", "Решили ехать", "agent-discussion", Local::now()).unwrap();
        let text = only_note(&store, false);
        assert!(text.contains("\nsource: agent-discussion (agent-authored"), "{text}");
        assert!(text.contains("--- primary document ---\n") && text.contains("Решили ехать"), "{text}");
        assert!(!text.contains("file_unreadable") && !text.contains("\"version\""), "{text}");
    }

    /// A mirror can have the sidecar before the text file: the copy is shown as a copy.
    #[test]
    fn a_text_note_without_its_file_shows_the_stored_copy() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let path = store.recordings_dir().join("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json");
        let sidecar = json!({"fileExtension": "md", "document": {"text": "Купить краску"}, "clipboard": "тайна"});
        fs::write(&path, sidecar.to_string()).unwrap();
        let text = only_note(&store, true);
        assert!(text.contains("\nfile_unreadable: ") && text.contains("Купить краску"), "{text}");
        assert!(!text.contains("тайна"), "only named fields leave the sidecar: {text}");

        // What a model wrote is never shown as the user's document.
        let sidecar = json!({"fileExtension": "md", "noteCard": {"refined_text": "Слова модели"}});
        fs::write(&path, sidecar.to_string()).unwrap();
        let text = only_note(&store, false);
        assert!(text.contains("--- refined (fallback copy) ---\nСлова модели"), "{text}");
        assert!(!text.contains("primary document"), "{text}");
    }
}
