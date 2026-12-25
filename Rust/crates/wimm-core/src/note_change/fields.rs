//! What a recorder or an importer knows of a note, and the evening journal.

use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Value};

use super::{object, transcript, Done, Note, Outcome};
use crate::evidence::Object;
use crate::identity::iso8601;
use crate::sidecar::{Refusal, Sidecar};

/// Whatever else a sidecar holds has a change of its own, or belongs to synchronization.
/// `createdAt` is not here: the note's name says when it was made, and a second date that
/// disagrees would move the note.
const OPEN: [&str; 17] = [
    "acousticRMS", "addedAt", "audioInput", "audioInputChanges", "audioVoiceProcessing", "heartRate", "journal",
    "location", "origin", "processingStatus", "recordingId", "restoredAt", "silenceAuditedAt", "suspectedNoSpeech",
    "suspectedNoSpeechReason", "title", "importSource",
];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Fields {
    #[serde(default)]
    set: Object,
    /// Only where the note says nothing of it yet.
    #[serde(default)]
    set_missing: Object,
    /// Into an object that is there, key by key.
    #[serde(default)]
    merge: Object,
    #[serde(default)]
    remove: Vec<String>,
    /// Not for a sidecar whose file is gone.
    #[serde(default)]
    needs_file: bool,
}

impl Fields {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let named = self.set.keys().chain(self.set_missing.keys()).chain(self.merge.keys()).chain(&self.remove);
        if named.into_iter().any(|key| !OPEN.contains(&key.as_str())) {
            return Err(Refusal::Changed);
        }
        if self.needs_file && !note.file.is_file() {
            return Ok(Done::Kept("no_file"));
        }
        meta.extend(self.set);
        for (key, value) in self.set_missing {
            meta.entry(key).or_insert(value);
        }
        for (key, more) in self.merge {
            let Value::Object(more) = more else { return Err(Refusal::Changed) };
            object(meta, &key)?.extend(more);
        }
        for key in self.remove {
            meta.remove(&key);
        }
        Ok(Done::Changed)
    }
}

/// How far the iPhone's recorder is. It is saved every few seconds, so that a recording
/// that was cut off is found again with what was heard.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Recorder {
    recording_id: Option<String>,
    live_text: String,
    seconds: f64,
    /// Milliseconds since 1970.
    started_at: i64,
    is_complete: bool,
}

impl Recorder {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let started = DateTime::from_timestamp_millis(self.started_at).ok_or(Refusal::Changed)?;
        meta.insert("recordingURL".into(), json!(note.store.relative_path(&note.file)));
        if let Some(id) = self.recording_id {
            meta.insert("recordingId".into(), json!(id));
        }
        meta.insert("duration".into(), json!(self.seconds));
        meta.insert("timestamp".into(), json!(iso8601(started)));
        meta.insert("isComplete".into(), json!(self.is_complete));
        meta.insert("lastSaved".into(), json!(note.stamp()));
        // The empty text says that there is none yet. A run of the file is an object by then.
        if !meta.get("transcription").is_some_and(Value::is_object) {
            meta.insert("transcription".into(), json!(""));
        }
        transcript::live(meta, &self.live_text)?;
        Ok(Done::Changed)
    }
}

/// A recording copied from Apple's Voice Memos.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct VoiceMemo {
    source_path: String,
    /// When it was recorded, as it is stored.
    timestamp: String,
    /// Its name there, and where the date is from.
    voice_memos: Object,
}

impl VoiceMemo {
    /// Without a duration or a text: either would say that no run of the file is needed.
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        meta.insert("sourcePath".into(), json!(self.source_path));
        meta.insert("timestamp".into(), json!(self.timestamp));
        meta.insert("voiceMemos".into(), Value::Object(self.voice_memos));
        meta.insert("recordingURL".into(), json!(note.store.relative_path(&note.file)));
        meta.insert("isComplete".into(), json!(true));
        meta.insert("lastSaved".into(), json!(note.stamp()));
        Ok(Done::Changed)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Journal {
    /// The new body, for a card that holds one.
    body: Option<String>,
    digest: Option<Digest>,
    #[serde(default)]
    is_closed: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Digest {
    text: String,
    notes: Vec<String>,
}

impl Journal {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let card = meta.get_mut("noteCard").and_then(Value::as_object_mut);
        if let (Some(body), Some(card)) = (self.body, card) {
            if card.get("refined_text").is_some_and(Value::is_string) {
                card.insert("refined_text".into(), json!(body));
                card.insert("refined_edited_at".into(), json!(since_2001(note.now)));
            }
        }
        if let Some(Digest { text, notes }) = self.digest {
            let digest = json!({"text":text, "notes":notes, "builtAt":note.stamp()});
            object(meta, "journal")?.insert("digest".into(), digest);
        }
        if self.is_closed {
            object(meta, "journal")?.insert("closedAt".into(), json!(note.stamp()));
        }
        Ok(Done::Changed)
    }
}

/// As Swift writes a date into a card.
fn since_2001(date: DateTime<Local>) -> f64 {
    date.timestamp_micros() as f64 / 1e6 - 978_307_200.0
}
