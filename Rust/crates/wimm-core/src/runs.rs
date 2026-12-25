//! The texts of a recording, a picture or a document, and the earlier ones a new
//! reading replaced. Nothing is dropped when a note is read again: the text it had
//! goes to `previousRuns`, which keeps the newest of each kind however often the
//! note is read with the other one.

use std::path::Path;

use serde::Serialize;
use serde_json::{json, Value};

use crate::evidence::{objects, raw, text, trimmed, Object};
use crate::letters::{nfc, swift_trim};
use crate::store::{extension_lowercased, file_base, strip_derived_audio_suffix, AUDIO_EXTENSIONS};

pub(crate) const PREVIOUS: &str = "previousRuns";
/// Enough to compare a few models with each other; a note read in a loop must not grow without end.
const LIMIT: usize = 8;
const LOCAL_PROVIDERS: [&str; 8] =
    ["parakeet", "whisperkit", "native", "local", "mlx", "vision", "pdfkit", "plain_text"];

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TranscriptKind {
    /// Heard while recording.
    Realtime,
    Local,
    Cloud,
}

/// Whether a run was made on a device or in the cloud; `None` for a provider that is neither.
pub(crate) fn of_provider(provider: Option<&str>) -> Option<TranscriptKind> {
    let provider = swift_trim(provider?).to_lowercase();
    if LOCAL_PROVIDERS.contains(&provider.as_str()) || provider.starts_with("apple") || provider.contains("on-device") {
        Some(TranscriptKind::Local)
    } else if provider.starts_with("gemini") || provider.starts_with("openrouter") {
        Some(TranscriptKind::Cloud)
    } else {
        None
    }
}

pub(crate) fn of_model(model: &str) -> TranscriptKind {
    let model = swift_trim(model).to_lowercase();
    let is_parakeet = model.strip_prefix("parakeet:").is_some_and(|variant| !variant.is_empty());
    let is_local = is_parakeet
        || ["whisper:", "whisper/", "local/", "apple"].iter().any(|start| model.starts_with(start))
        || ["native", "vnrecognizetext", "vision", "pdfkit"].contains(&model.as_str());
    if is_local { TranscriptKind::Local } else { TranscriptKind::Cloud }
}

/// By the provider, else by the model's name.
pub(crate) fn kind_of(run: Option<&Object>) -> Option<TranscriptKind> {
    of_provider(text(run, "provider")).or_else(|| text(run, "model").map(of_model))
}

/// A transcript that only repeats the live text: no file run has replaced it yet.
pub(crate) fn is_realtime_copy(transcription: &Object) -> bool {
    let live = text(Some(transcription), "localTranscript");
    !transcription.contains_key("provider") && live.is_some() && text(Some(transcription), "transcript").map(nfc) == live.map(nfc)
}

/// A sidecar's `transcription`. An old iPhone wrote the live text alone, as a string:
/// it is then both the transcript and what was heard while recording.
pub(crate) fn transcription(value: Option<&Value>) -> Option<Object> {
    if let Some(Value::Object(fields)) = value {
        return Some(fields.clone());
    }
    let text = trimmed(value)?;
    json!({"transcript":text, "localTranscript":text, "speechStatus":"speech"}).as_object().cloned()
}

/// What a transcription says of its file runs.
pub(crate) struct Runs {
    pub is_no_speech: bool,
    /// The transcript is more than a copy of the live text.
    pub has_current: bool,
    pub has_earlier: bool,
}

pub(crate) fn needs_file_run(file: &Path, meta: &Object) -> bool {
    let runs = transcription(meta.get("transcription")).map(|transcription| Runs {
        is_no_speech: text(Some(&transcription), "speechStatus") == Some("no_speech"),
        has_current: text(Some(&transcription), "transcript").is_some() && !is_realtime_copy(&transcription),
        has_earlier: objects(Some(&transcription), PREVIOUS)
            .into_iter()
            .any(|run| text(Some(run), "transcript").or(text(Some(run), "text")).is_some()),
    });
    awaits_file_run(file, meta.get("duration").and_then(Value::as_f64), runs)
}

/// A recording that no file run has read yet. A verdict of no speech and a tap shorter
/// than a second are done.
pub(crate) fn awaits_file_run(file: &Path, seconds: Option<f64>, runs: Option<Runs>) -> bool {
    let base = file_base(file);
    is_audio(file)
        && strip_derived_audio_suffix(&base) == base
        && !seconds.is_some_and(|seconds| seconds < 1.0)
        && !runs.is_some_and(|runs| runs.is_no_speech || runs.has_current || runs.has_earlier)
}

pub(crate) fn is_audio(file: &Path) -> bool {
    AUDIO_EXTENSIONS.contains(&extension_lowercased(file).as_str())
}

/// The earlier texts are there, but not as a list. Writing one over them would drop them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct NotAList;

pub(crate) fn earlier(of: &Object, key: &str) -> Result<Vec<Value>, NotAList> {
    match of.get(key) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(runs)) if runs.iter().all(Value::is_object) => Ok(runs.clone()),
        Some(_) => Err(NotAList),
    }
}

/// Keeps the transcript that `new` is about to replace. Nothing is kept of an empty
/// one, of the same words, or of a copy of the live text, which stays where it is.
pub(crate) fn archive(transcription: &mut Object, new: &str, now: &str) -> Result<(), NotAList> {
    let Some(prior) = text(Some(transcription), "transcript").filter(|prior| !is_same(prior, new)) else {
        return Ok(());
    };
    if is_realtime_copy(transcription) {
        return Ok(());
    }
    let mut entry = Object::new();
    entry.insert("transcript".into(), json!(prior));
    entry.insert("replacedAt".into(), json!(now));
    for key in ["provider", "model", "startedAt", "speechStatus"] {
        if let Some(value) = raw(transcription, key) {
            entry.insert(key.into(), json!(value));
        }
    }
    if let Some(confidence) = transcription.get("confidence").and_then(Value::as_f64) {
        entry.insert("confidence".into(), json!(confidence));
    }
    if let Some(quality) = transcription.get("quality").filter(|quality| quality.is_object()) {
        entry.insert("quality".into(), quality.clone());
    }
    append(transcription, entry)
}

/// The same for the text of a picture or a document, which names who read it in keys of its own.
pub(crate) fn archive_extraction(
    of: &mut Object, new: &str, provider: &str, model: &str, now: &str,
) -> Result<(), NotAList> {
    let Some(prior) = text(Some(of), "text").filter(|prior| !is_same(prior, new)) else { return Ok(()) };
    let mut entry = Object::new();
    entry.insert("text".into(), json!(prior));
    entry.insert("replacedAt".into(), json!(now));
    for (name, key) in [("provider", provider), ("model", model), ("startedAt", "startedAt")] {
        if let Some(value) = text(Some(of), key) {
            entry.insert(name.into(), json!(value));
        }
    }
    append(of, entry)
}

fn append(to: &mut Object, entry: Object) -> Result<(), NotAList> {
    let mut runs = earlier(to, PREVIOUS)?;
    runs.push(Value::Object(entry));
    trim(&mut runs);
    to.insert(PREVIOUS.into(), Value::Array(runs));
    Ok(())
}

/// Drops the oldest, but never the newest of a kind: ten cloud runs must not push the
/// only text made on the device out of the note.
pub(crate) fn trim(runs: &mut Vec<Value>) {
    while runs.len() > LIMIT {
        let newest = |kind| {
            runs.iter().rposition(|run| of_provider(run.get("provider").and_then(Value::as_str)) == Some(kind))
        };
        let kept = [newest(TranscriptKind::Local), newest(TranscriptKind::Cloud)];
        let Some(oldest) = (0..runs.len()).find(|index| !kept.contains(&Some(*index))) else { break };
        runs.remove(oldest);
    }
}

/// Swift's idea of the same text.
fn is_same(prior: &str, new: &str) -> bool {
    nfc(prior) == nfc(swift_trim(new))
}
