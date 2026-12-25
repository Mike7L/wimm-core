//! What Swift asks about prices, sizes and transcripts.

use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::family::{ask_about_private_mode, fields, Fault, Nothing};
use crate::health::{self, Sound, TimedWord};
use crate::note_change::speakers;
use crate::prices::{Table, Usage};
use crate::{cloud_transcript, costs, speaker_turns, stats, transcript_audit, Store};

pub(crate) const OPS: [&str; 10] = [
    "price_of", "costs", "stats", "speaker_turns", "speakers_waiting", "transcript_health", "transcripts_to_audit", "transcripts_audit",
    "transcript_request", "transcript_reply",
];
/// The first is to be sent, the second quotes the notes. The rest gives out names and counts, or the caller's own
/// words, and an answer that has arrived is paid for.
const WITH_TEXT: [&str; 2] = ["transcript_request", "transcripts_audit"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Priced {
    model: String,
    usage: Usage,
}

/// A transcript, and whatever is known of the recording.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Heard {
    text: String,
    sound: Option<Sound>,
    confidence: Option<f32>,
    #[serde(default)]
    words: Vec<TimedWord>,
    /// How long the recording was that the model got.
    sent_seconds: Option<f64>,
    /// How many words were heard while recording.
    live_words: Option<usize>,
}

/// Those that need one ask for a stated `"private":false`.
pub(crate) fn answer(store: &Store, op: &str, mut request: Map<String, Value>) -> Result<Value, Fault> {
    ask_about_private_mode(op, &WITH_TEXT, &mut request)?;
    let told = |told: Result<String, String>| told.map_or_else(|reason| json!({"refused":reason}), |text| json!({"text":text}));
    Ok(match op {
        "price_of" => {
            let q: Priced = fields(request)?;
            match Table::read(store) {
                Err(reason) => json!({"refused":reason}),
                Ok(None) => json!({"unknown":"no_table"}),
                Ok(Some(table)) => match table.cost(&q.usage, &q.model) {
                    Some(cost) => json!({"usd":cost.total(), "parts":cost, "version":table.version}),
                    None => json!({"unknown":"no_price"}),
                },
            }
        }
        // Days in the zone of the device: an offset in the request would not know when the clock changes.
        "costs" => {
            let now = request.remove("now").and_then(|now| DateTime::from_timestamp_millis(now.as_i64()?)).ok_or(Fault::Invalid)?;
            told(costs::report(store, &fields(request)?, &now.with_timezone(&Local)))
        }
        "stats" => {
            let Nothing {} = fields(request)?;
            match stats::report(store) {
                Ok(text) => json!({"text":text}),
                Err(stats::Refusal::Because(reason)) => json!({"refused":reason}),
                Err(stats::Refusal::Library(error)) => return Err(error.into()),
            }
        }
        "speaker_turns" => speaker_turns::answer(&fields(request)?),
        "speakers_waiting" => speakers::waiting(store, &fields(request)?)?,
        "transcript_health" => {
            let q: Heard = fields(request)?;
            json!({"quality":health::report(&q.text, q.sound.as_ref(), q.confidence, &q.words, q.sent_seconds, q.live_words)})
        }
        "transcripts_to_audit" => transcript_audit::files(store, &fields(request)?)?,
        "transcripts_audit" => transcript_audit::report(store, &fields(request)?)?,
        "transcript_request" => cloud_transcript::request(&fields(request)?),
        "transcript_reply" => cloud_transcript::reply(&fields(request)?),
        _ => return Err(Fault::UnknownOp),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn asked(store: &Store, op: &str, request: Value) -> Result<Value, Fault> {
        assert!(op == "sing" || OPS.contains(&op));
        answer(store, op, request.as_object().unwrap().clone())
    }

    #[test]
    fn every_operation_answers() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let price = json!({"model":"m-1", "usage":{"input":1_000_000, "output":500_000}});
        assert_eq!(asked(&store, "price_of", price.clone()), Ok(json!({"unknown":"no_table"})));
        fs::create_dir_all(store.base_dir().join("config")).unwrap();
        let list = crate::prices::file(&store);
        fs::write(&list, r#"{"version":"v","currency":"USD","models":{"m":{"input":1,"output":2}}}"#).unwrap();
        assert_eq!(asked(&store, "price_of", price.clone()).unwrap(), json!({"usd":2.0, "version":"v",
            "parts":{"text_input":1.0, "cached_input":0.0, "audio_input":0.0, "output":1.0, "thoughts":0.0}}));
        assert_eq!(asked(&store, "price_of", json!({"model":"x", "usage":{}})), Ok(json!({"unknown":"no_price"})));
        fs::write(&list, "{").unwrap();
        assert!(asked(&store, "price_of", price).unwrap()["refused"].is_string());

        let costs = json!({"days":30, "since":null, "until":null, "group_by":"operation", "limit":20, "now":1_798_113_600_000_i64});
        assert!(asked(&store, "costs", costs).unwrap()["text"].as_str().unwrap().starts_with("No metered LLM calls found in "));
        let wrong = json!({"days":30, "since":"вчера", "group_by":"day", "limit":0, "now":0});
        assert_eq!(asked(&store, "costs", wrong), Ok(json!({"refused":"--since must be YYYY-MM-DD"})));
        assert_eq!(asked(&store, "stats", json!({})), Err(Fault::LibraryMissing));
        store.ensure_dirs().unwrap();
        assert!(asked(&store, "stats", json!({})).unwrap()["text"].is_string());

        assert_eq!(asked(&store, "speaker_turns", json!({"words":[], "spans":[]})), Ok(json!({"speakers":0, "turns":[]})));
        for (name, meta) in [
            ("b.m4a", r#"{"transcription":{"provider":"parakeet", "model":"Ultra", "transcript":" раз ", "audioDurationSec":45}}"#),
            ("b_micro.m4a", "{}"),
            ("a.m4a", r#"{"transcription":{"provider":"parakeet", "transcript":"раз", "audioDurationSec":10}}"#),
            ("c.m4a", r#"{"transcription":{"provider":"gemini", "transcript":"раз", "audioDurationSec":45}}"#),
        ] {
            let file = store.recordings_dir().join(name);
            fs::write(&file, "x").unwrap();
            fs::write(crate::store::sidecar_path(&file), meta).unwrap();
        }
        let only = json!({"waiting":[{"file":"b.m4a", "transcript":"раз", "model":"parakeet:ultra", "seconds":45.0}]});
        assert_eq!(asked(&store, "speakers_waiting", json!({"min_seconds":30.0})), Ok(only.clone()));
        assert_eq!(asked(&store, "speakers_waiting", json!({"min_seconds":30.0, "files":["b.m4a", "a.m4a", "../b.m4a", "z.m4a"]})), Ok(only));
        for name in ["b", "b_micro", "a", "c"] {
            fs::remove_file(store.recordings_dir().join(format!("{name}.m4a"))).unwrap();
        }
        assert_eq!(asked(&store, "transcript_health", json!({"text":"раз два", "live_words":60})).unwrap()["quality"]["issues"],
                   json!(["short:fewer_than_local"]));
        assert_eq!(asked(&store, "costs", json!({"days":30, "group_by":"day", "limit":0})), Err(Fault::Invalid));
        assert_eq!(asked(&store, "transcripts_to_audit", json!({})), Ok(json!({"files":[]})));
        assert_eq!(asked(&store, "transcripts_audit", json!({"which":{}})), Err(Fault::PrivateMode));
        assert!(asked(&store, "transcripts_audit", json!({"private":false, "which":{}})).unwrap()["csv"].is_string());
        let request = json!({"extension":"m4a", "bytes":5, "inline_limit":1});
        assert_eq!(asked(&store, "transcript_request", request.clone()), Err(Fault::PrivateMode));
        let mut allowed = request;
        allowed["private"] = json!(false);
        assert_eq!(asked(&store, "transcript_request", allowed).unwrap()["upload"], true);
        assert_eq!(asked(&store, "transcript_reply", json!({"body":"{}"})), Ok(json!({"failed":"empty", "usage":{}})));
        assert_eq!(asked(&store, "transcript_reply", json!({"body":"{}", "more":1})), Err(Fault::Invalid));
        assert_eq!(asked(&store, "sing", json!({})), Err(Fault::UnknownOp));
    }
}
