//! A note's transcript: what was heard while recording, and what a model made of the file.

use serde::Deserialize;
use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

use super::{Done, Note, Outcome};
use crate::evidence::{raw, text as worded, Object};
use crate::health::{self, Sound, TimedWord};
use crate::letters::swift_trim;
use crate::runs;
use crate::sidecar::Sidecar;

/// What the next run makes anew. All the rest of a transcription stays, also what this
/// program does not know.
const OF_A_RUN: [&str; 15] = [
    "provider", "model", "startedAt", "elapsedMs", "raw", "agentRecommendation", "agentReason", "confidence", "quality",
    "transcript", "audioDurationSec", "speechStatus", "speakerTurns", "speakerTurnsSkipped", "speechClassification",
];
const OF_A_FAILURE: [&str; 2] = ["transcriptionFailure", "transcriptionFailureDetails"];
/// A provider's whole answer is only for looking into a failure.
const RAW_LIMIT: usize = 32_000;

pub(super) fn of(meta: &Sidecar) -> Object {
    runs::transcription(meta.get("transcription")).unwrap_or_default()
}

pub(super) fn put(meta: &mut Sidecar, transcription: Object) {
    meta.insert("transcription".into(), Value::Object(transcription));
}

pub(super) fn forget_run(transcription: &mut Object) {
    for key in OF_A_RUN {
        transcription.remove(key);
    }
}

fn forget_failure(meta: &mut Sidecar) {
    for key in OF_A_FAILURE {
        meta.remove(key);
    }
}

/// The text heard while recording. It stands in for the transcript until a run of the file.
pub(super) fn live(meta: &mut Sidecar, text: &str) -> Outcome {
    let text = swift_trim(text);
    if text.is_empty() {
        return Ok(Done::Kept("empty"));
    }
    let mut transcription = of(meta);
    transcription.insert("localTranscript".into(), json!(text));
    if !transcription.contains_key("provider") {
        transcription.insert("transcript".into(), json!(text));
        transcription.insert("speechStatus".into(), json!("speech"));
    }
    put(meta, transcription);
    Ok(Done::Changed)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Run {
    provider: String,
    model: String,
    /// As it is stored.
    started_at: String,
    elapsed_ms: i64,
    text: String,
    /// The model said so. Without it an empty text is no answer.
    is_silence: bool,
    audio_seconds: Option<f64>,
    raw: Option<String>,
    agent_recommendation: Option<String>,
    agent_reason: Option<String>,
    confidence: Option<f32>,
    #[serde(default)]
    words: Vec<TimedWord>,
    sound: Option<Sound>,
}

impl Run {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let text = if self.is_silence { "" } else { swift_trim(&self.text) };
        if text.is_empty() && !self.is_silence {
            return Ok(Done::Kept("empty"));
        }
        let mut transcription = of(meta);
        // Silence where there was a text is no better reading of the file. The live text is not
        // such a text: over it the verdict stands, or a line made up over silence would pass for speech.
        if self.is_silence
            && worded(Some(&transcription), "transcript").is_some()
            && !runs::is_realtime_copy(&transcription)
        {
            return Ok(Done::Kept("text"));
        }
        runs::archive(&mut transcription, text, &note.stamp())?;
        let live = raw(&transcription, "localTranscript").map(|live| health::words(live).len());
        forget_run(&mut transcription);
        let mut set = |key: &str, value: Value| transcription.insert(key.into(), value);
        set("provider", json!(self.provider));
        set("model", json!(self.model));
        set("startedAt", json!(self.started_at));
        set("elapsedMs", json!(self.elapsed_ms));
        set("transcript", json!(text));
        set("speechStatus", json!(if self.is_silence { "no_speech" } else { "speech" }));
        if let Some(seconds) = self.audio_seconds {
            set("audioDurationSec", json!(seconds));
        }
        if let Some(confidence) = self.confidence {
            set("confidence", json!((f64::from(confidence) * 1000.0).round() / 1000.0));
        }
        let raw = self.raw.map(|raw| match raw.grapheme_indices(true).nth(RAW_LIMIT) {
            Some(_) => raw.graphemes(true).take(RAW_LIMIT - 100).chain(["…"]).collect(),
            None => raw,
        });
        let said = [("agentRecommendation", self.agent_recommendation), ("agentReason", self.agent_reason), ("raw", raw)];
        for (key, value) in said.into_iter().filter_map(|(key, value)| Some((key, value.filter(|value| !value.is_empty())?))) {
            set(key, json!(value));
        }
        if !self.is_silence {
            let quality =
                health::report(text, self.sound.as_ref(), self.confidence, &self.words, self.audio_seconds, live);
            set("quality", Value::Object(quality));
        }
        put(meta, transcription);
        forget_failure(meta);
        Ok(Done::Changed)
    }
}

/// A text that no model run stands behind: read from a document, or put together again.
pub(super) fn text(meta: &mut Sidecar, text: &str, seconds: Option<f64>, note: &Note) -> Outcome {
    let text = tidy(text);
    let mut transcription = of(meta);
    runs::archive(&mut transcription, &text, &note.stamp())?;
    if text.is_empty() {
        transcription.remove("speechStatus");
    } else {
        transcription.insert("speechStatus".into(), json!("speech"));
    }
    transcription.insert("transcript".into(), json!(text));
    if let Some(seconds) = seconds.filter(|seconds| *seconds > 0.0) {
        transcription.insert("audioDurationSec".into(), json!(seconds));
    }
    put(meta, transcription);
    forget_failure(meta);
    Ok(Done::Changed)
}

fn tidy(text: &str) -> String {
    let mut text = swift_trim(text).to_string();
    while text.contains("  ") {
        text = text.replace("  ", " ");
    }
    while text.contains("\n\n\n") {
        text = text.replace("\n\n\n", "\n\n");
    }
    text.replace(" ,", ",").replace(" .", ".")
}

/// A spoken answer of the evening journal, as it was heard.
pub(super) fn answer(meta: &mut Sidecar, text: &str, note: &Note) -> Outcome {
    let text = swift_trim(text);
    if text.is_empty() {
        return Ok(Done::Kept("empty"));
    }
    let mut transcription = of(meta);
    if transcription.contains_key("provider") {
        // A run of the file was faster: it stays the transcript.
        return live(meta, text);
    }
    runs::archive(&mut transcription, text, &note.stamp())?;
    for key in ["transcript", "localTranscript"] {
        transcription.insert(key.into(), json!(text));
    }
    transcription.insert("speechStatus".into(), json!("speech"));
    put(meta, transcription);
    Ok(Done::Changed)
}

/// The text was made up over silence, as a second run of the file has shown.
pub(super) fn clear(meta: &mut Sidecar, reason: &str, note: &Note) -> Outcome {
    let mut transcription = match meta.get("transcription") {
        Some(Value::Object(transcription)) => transcription.clone(),
        _ => return Ok(Done::Kept("empty")),
    };
    if worded(Some(&transcription), "transcript").is_none() {
        return Ok(Done::Kept("empty"));
    }
    if let Some(card) = meta.get_mut("noteCard").and_then(Value::as_object_mut) {
        if card.get("refined_edited_at").is_some_and(|edited| !edited.is_null()) {
            return Ok(Done::Kept("edited"));
        }
        for key in ["refined_text", "provider", "model_used", "agent_recommendation", "agent_reason", "processed_at"] {
            card.remove(key);
        }
        card.insert("title".into(), json!(""));
        card.insert("summary".into(), json!("No speech detected"));
    }
    for key in ["raw", "agentRecommendation", "agentReason"] {
        transcription.remove(key);
    }
    transcription.insert("transcript".into(), json!(""));
    transcription.insert("speechStatus".into(), json!("no_speech"));
    transcription.insert("hallucinationClearedAt".into(), json!(note.stamp()));
    transcription.insert("hallucinationClearReason".into(), json!(reason));
    put(meta, transcription);
    for key in ["analysisGlossary", "analysisPseudonymization"] {
        meta.remove(key);
    }
    meta.insert("suspectedNoSpeech".into(), json!(true));
    meta.insert("suspectedNoSpeechReason".into(), json!(reason));
    Ok(Done::Changed)
}

/// For a change that must find the transcript it was made from.
pub(super) fn is_still(transcription: &Object, text: &str) -> bool {
    worded(Some(transcription), "transcript") == Some(swift_trim(text)).filter(|text| !text.is_empty())
}
