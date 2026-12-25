//! Who speaks in a recording. All of it belongs to one transcript, and is written only
//! while the note still has that one.

use std::fs;
use std::path::PathBuf;

use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

use super::transcript::{is_still, of, put};
use super::{Done, Note, Outcome};
use crate::evidence::{object, parse_whole, raw, text, Object};
use crate::letters::swift_trim;
use crate::library::{files_with_media, is_derived_audio, SnapshotError};
use crate::runs::is_audio;
use crate::sidecar::Sidecar;
use crate::store::sidecar_path;
use crate::Store;

const SPLIT: &str = "speakerTurns";
const SKIPPED: &str = "speakerTurnsSkipped";
const SPEECH: &str = "speechClassification";
const OTHER_TEXT: Done = Done::Kept("other_text");

pub(super) fn split(meta: &mut Sidecar, transcript: &str, split: Object) -> Outcome {
    let mut transcription = of(meta);
    if !is_still(&transcription, transcript) {
        return Ok(OTHER_TEXT);
    }
    transcription.insert(SPLIT.into(), Value::Object(split));
    transcription.remove(SPEECH);
    transcription.remove(SKIPPED);
    put(meta, transcription);
    Ok(Done::Changed)
}

/// Counts the attempts for this transcript, so that whoever tries again can stop. Without
/// an `error` it was only interrupted.
pub(super) fn failed(meta: &mut Sidecar, transcript: &str, error: Option<&str>, note: &Note) -> Outcome {
    let mut transcription = of(meta);
    if !is_still(&transcription, transcript) || transcription.contains_key(SPLIT) {
        return Ok(OTHER_TEXT);
    }
    let hash = hash(transcript);
    let before = object(&transcription, SKIPPED).filter(|before| raw(before, "transcriptSHA256") == Some(&hash));
    let count = |key: &str| before.and_then(|before| before.get(key)).and_then(Value::as_i64).unwrap_or(0);
    let (mut attempts, mut interrupted) = (count("attempts"), count("interrupted"));
    *(if error.is_some() { &mut attempts } else { &mut interrupted }) += 1;
    let reason = if attempts > 0 { "failed" } else { "interrupted" };
    let mut marker = json!({"transcriptSHA256":hash, "reason":reason, "at":note.stamp(), "attempts":attempts});
    if let Some(error) = error {
        marker["error"] = json!(error.graphemes(true).take(300).collect::<String>());
    }
    if interrupted > 0 {
        marker["interrupted"] = json!(interrupted);
    }
    transcription.insert(SKIPPED.into(), marker);
    put(meta, transcription);
    Ok(Done::Changed)
}

pub(super) fn skipped(meta: &mut Sidecar, transcript: &str, reason: &str, note: &Note) -> Outcome {
    let mut transcription = of(meta);
    if !is_still(&transcription, transcript) || transcription.contains_key(SPLIT) {
        return Ok(OTHER_TEXT);
    }
    let marker = json!({"transcriptSHA256":hash(transcript), "reason":reason, "at":note.stamp()});
    transcription.insert(SKIPPED.into(), marker);
    put(meta, transcription);
    Ok(Done::Changed)
}

/// Whose voices they are, for the split of that moment.
pub(super) fn voices(meta: &mut Sidecar, created_at: &str, voices: Vec<Value>) -> Outcome {
    let mut transcription = of(meta);
    let Some(split) = transcription.get_mut(SPLIT).and_then(Value::as_object_mut) else { return Ok(OTHER_TEXT) };
    let date = |text: &str| parse_whole(text).map(|date| date.timestamp());
    if raw(split, "createdAt").and_then(date).is_none_or(|made| Some(made) != date(created_at)) {
        return Ok(OTHER_TEXT);
    }
    if voices.is_empty() {
        split.remove("voices");
    } else {
        split.insert("voices".into(), Value::Array(voices));
    }
    put(meta, transcription);
    Ok(Done::Changed)
}

/// How many speak, and whether it is the owner. A label that the user has set stays.
pub(super) fn speech(meta: &mut Sidecar, transcript: Option<&str>, status: Option<&str>, found: Object) -> Outcome {
    let mut transcription = of(meta);
    if meta.contains_key("audioSpeechLabelOverride")
        || raw(&transcription, "transcript") != transcript
        || raw(&transcription, "speechStatus") != status
    {
        return Ok(OTHER_TEXT);
    }
    transcription.insert(SPEECH.into(), Value::Object(found));
    put(meta, transcription);
    Ok(Done::Changed)
}

pub(crate) fn hash(transcript: &str) -> String {
    Sha256::digest(swift_trim(transcript)).iter().map(|byte| format!("{byte:02x}")).collect()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Waiting {
    /// Only these, by name; all originals if not given.
    files: Option<Vec<String>>,
    /// A shorter recording is not split.
    min_seconds: f64,
}

/// The recordings that can still be split, by name.
pub(crate) fn waiting(store: &Store, asked: &Waiting) -> Result<Value, SnapshotError> {
    let mut paths: Vec<PathBuf> = match &asked.files {
        Some(files) => files.iter().filter(|name| !name.contains('/')).map(|name| store.recordings_dir().join(name)).collect(),
        None => files_with_media(store)?.into_iter().map(|(path, _)| path).filter(|path| is_audio(path) && !is_derived_audio(path)).collect(),
    };
    paths.sort();
    let of = |path: &PathBuf| {
        let meta = fs::read_to_string(sidecar_path(path)).ok()?;
        // Most recordings were read by another model: those are not parsed.
        let meta: Value = meta.contains("\"parakeet\"").then(|| serde_json::from_str(&meta).ok())??;
        let mut found = candidate(meta.get("transcription")?.as_object()?)?;
        if found["seconds"].as_f64().is_some_and(|seconds| seconds < asked.min_seconds) {
            return None;
        }
        found["file"] = json!(path.file_name()?.to_string_lossy());
        Some(found)
    };
    Ok(json!({"waiting":paths.iter().filter_map(of).collect::<Vec<_>>()}))
}

/// A recording that Parakeet has read and nobody has split: its text, model and length.
pub(super) fn candidate(transcription: &Object) -> Option<Value> {
    if raw(transcription, "provider") != Some("parakeet")
        || transcription.contains_key(SPLIT)
        || raw(transcription, "speechStatus") == Some("no_speech")
    {
        return None;
    }
    let words = text(Some(transcription), "transcript").filter(|words| !words.contains("[[NO_SPEECH]]"))?;
    let seconds = transcription.get("audioDurationSec").and_then(Value::as_f64);
    if let Some(before) = object(transcription, SKIPPED).filter(|before| raw(before, "transcriptSHA256") == Some(&hash(words))) {
        let reason = raw(before, "reason");
        let count = |key: &str| before.get(key).and_then(Value::as_i64);
        let attempts = count("attempts").unwrap_or(if reason == Some("failed") { 3 } else { 0 });
        if !matches!(reason, Some("failed" | "interrupted")) || attempts >= 3 || count("interrupted").unwrap_or(0) >= 3 {
            return None;
        }
    }
    let model = text(Some(transcription), "model").map_or_else(|| "ultra".into(), str::to_lowercase);
    let model = if model.starts_with("parakeet:") { model } else { format!("parakeet:{model}") };
    Some(json!({"transcript":words, "model":model, "seconds":seconds}))
}
