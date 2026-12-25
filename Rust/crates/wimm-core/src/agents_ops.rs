//! What `wimm-cli` and Studio ask on behalf of agents: the inbox of a session, one note by its reference, and the
//! queue of retranscriptions. Dates are milliseconds. A refusal in words stands inside the answer.

use std::sync::Arc;

use chrono::{DateTime, Datelike, Local, Utc};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::family::{ask_about_private_mode, fields, Fault, Nothing};
use crate::note_lookup::{self, Miss};
use crate::recall::SearchSnapshot;
use crate::retranscription::{self, Queue, Wanted};
use crate::{inbox, Store};

pub(crate) const OPS: [&str; 8] = [
    "agent_inbox", "agent_inbox_seen", "note_resolve", "note_text", "queue_enqueue", "queue_claim", "queue_finish", "queue_entries",
];

/// These two give out words of notes. The queue has to work in private mode too: the Mac transcribes by itself.
const WITH_TEXT: [&str; 2] = ["agent_inbox", "note_text"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Inbox {
    reader: String,
    now: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Seen {
    reader: String,
    cursor: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Resolve {
    reference: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Text {
    snapshot: u64,
    id: String,
    full: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Enqueue {
    entries: Vec<Wanted>,
    now: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Claim {
    pid: i32,
    now: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Ended {
    Done,
    Failed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Finish {
    file: String,
    /// As `queue_claim` gave it: a recording can have been in the queue before.
    requested_at: i64,
    state: Ended,
    outcome: String,
    now: i64,
}

fn date(ms: i64) -> Result<DateTime<Utc>, Fault> {
    // An hour is taken off it and a zone added, which fails at the ends of what a date can hold.
    DateTime::from_timestamp_millis(ms).filter(|date| (1..=9999).contains(&date.year())).ok_or(Fault::Invalid)
}

fn local(ms: i64) -> Result<DateTime<Local>, Fault> {
    Ok(date(ms)?.with_timezone(&Local))
}

fn told(answer: Result<Value, String>) -> Value {
    answer.unwrap_or_else(|reason| json!({"refused":reason}))
}

/// `snapshot` gives an open one by its number.
pub(crate) fn answer(
    store: &Store, snapshot: impl FnOnce(u64) -> Option<Arc<SearchSnapshot>>, op: &str, mut request: Map<String, Value>,
) -> Result<Value, Fault> {
    ask_about_private_mode(op, &WITH_TEXT, &mut request)?;
    match op {
        "agent_inbox" => {
            let q: Inbox = fields(request)?;
            let reader = inbox::reader(&q.reader).ok_or(Fault::Invalid)?;
            let digest = inbox::digest(store, &reader, date(q.now)?)?;
            Ok(match digest.text.is_empty() {
                true => json!({"nothing":true, "cursor":q.now}),
                false => json!({"text":digest.text, "total":digest.total, "cursor":q.now}),
            })
        }
        "agent_inbox_seen" => {
            let q: Seen = fields(request)?;
            let reader = inbox::reader(&q.reader).ok_or(Fault::Invalid)?;
            Ok(told(inbox::seen(store, &reader, date(q.cursor)?).map(|()| json!({}))))
        }
        "note_resolve" => {
            let q: Resolve = fields(request)?;
            match note_lookup::resolve(store, &q.reference) {
                Ok(note) => Ok(json!({"id":note.id, "file":note.path.to_string_lossy(), "kind":note.kind.as_str()})),
                Err(Miss::Unclear(reason)) => Ok(json!({"refused":reason})),
                Err(Miss::Library(error)) => Err(error.into()),
            }
        }
        "note_text" => {
            let q: Text = fields(request)?;
            let notes = snapshot(q.snapshot).ok_or(Fault::UnknownSnapshot)?;
            Ok(match note_lookup::text(store, &notes, &q.id, q.full) {
                Some((id, text)) => json!({"id":id, "text":text}),
                None => json!({"nothing":true}),
            })
        }
        "queue_enqueue" => {
            let q: Enqueue = fields(request)?;
            let results = retranscription::enqueue(store, q.entries, local(q.now)?);
            Ok(told(results.map(|results| {
                let results: Vec<Value> = results.iter().map(|open| match open {
                    Some(open) => json!({"queued":false, "open":open.told()}),
                    None => json!({"queued":true}),
                }).collect();
                json!({"results":results})
            })))
        }
        "queue_claim" => {
            let q: Claim = fields(request)?;
            // Zero and less name groups of processes, which always look alive.
            if q.pid <= 0 {
                return Err(Fault::Invalid);
            }
            let claimed = retranscription::claim(store, q.pid, local(q.now)?, retranscription::is_alive);
            Ok(told(claimed.map(|entry| entry.map_or(json!({"nothing":true}), |entry| json!({"entry":entry.told()})))))
        }
        "queue_finish" => {
            let q: Finish = fields(request)?;
            let has_failed = matches!(q.state, Ended::Failed);
            let found = retranscription::finish(store, &q.file, local(q.requested_at)?, has_failed, &q.outcome, local(q.now)?);
            Ok(told(found.map(|found| json!({"found":found}))))
        }
        "queue_entries" => {
            let Nothing {} = fields(request)?;
            let queue = Queue::read(store);
            Ok(told(queue.map(|queue| json!({"entries":queue.entries().iter().map(|entry| entry.told()).collect::<Vec<_>>()}))))
        }
        _ => Err(Fault::UnknownOp),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::StudioLibrary;
    use std::fs;

    const NAME: &str = "Wimm_2026-12-01_10-00-00_AAAAAAAA.m4a";
    const NOW: i64 = 1_796_457_600_250;

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::write(store.recordings_dir().join(NAME), "").unwrap();
        (dir, store)
    }

    fn ask(store: &Store, request: Value) -> Result<Value, Fault> {
        let mut request = request.as_object().unwrap().clone();
        let op = request.remove("op").unwrap();
        assert!(OPS.contains(&op.as_str().unwrap()));
        let snapshot = |number| (number == 1).then(|| Arc::new(StudioLibrary::new(store.clone()).snapshot("").unwrap()));
        answer(store, snapshot, op.as_str().unwrap(), request)
    }

    #[test]
    fn words_of_notes_need_a_word_on_private_mode() {
        let (_dir, store) = library();
        for request in [json!({"op":"agent_inbox", "reader":"a", "now":NOW}), json!({"op":"note_text", "snapshot":1, "id":NAME, "full":true})] {
            assert_eq!(ask(&store, request.clone()), Err(Fault::PrivateMode));
            let mut with = request;
            with["private"] = json!(true);
            assert_eq!(ask(&store, with.clone()), Err(Fault::PrivateMode));
            with["private"] = json!(false);
            assert!(ask(&store, with).is_ok());
        }
        assert!(!store.base_dir().join("AgentState").exists(), "reading writes nothing");
    }

    #[test]
    fn the_inbox_and_its_cursor() {
        let (_dir, store) = library();
        let now = Utc::now().timestamp_millis() + 5_000;
        let inbox = |now: i64| ask(&store, json!({"op":"agent_inbox", "private":false, "reader":" s ", "now":now})).unwrap();
        let first = inbox(now);
        assert_eq!((&first["total"], &first["cursor"]), (&json!(1), &json!(now)));
        assert!(first["text"].as_str().unwrap().ends_with("· audio · new\n"), "{first}");
        assert_eq!(ask(&store, json!({"op":"agent_inbox_seen", "reader":"s", "cursor":now})), Ok(json!({})));
        assert_eq!(inbox(now + 1000), json!({"nothing":true, "cursor":now + 1000}));
        assert_eq!(ask(&store, json!({"op":"agent_inbox", "private":false, "reader":" ", "now":now})), Err(Fault::Invalid));
        assert_eq!(ask(&store, json!({"op":"agent_inbox_seen", "reader":"s", "cursor":i64::MAX})), Err(Fault::Invalid));
        let nowhere = Store::at(store.base_dir().join("none"));
        assert_eq!(ask(&nowhere, json!({"op":"agent_inbox", "private":false, "reader":"s", "now":now})), Err(Fault::LibraryMissing));
    }

    #[test]
    fn a_note_by_its_reference() {
        let (_dir, store) = library();
        let found = ask(&store, json!({"op":"note_resolve", "reference":"Wimm_2026-12-01_10-00-00_AAAAAAAA"})).unwrap();
        assert_eq!((&found["kind"], found["file"].as_str()), (&json!("audio"), store.recordings_dir().join(NAME).to_str()));
        assert_eq!(ask(&store, json!({"op":"note_resolve", "reference":"нет"})), Ok(json!({"refused":"No note matches \"нет\"."})));
        let read = |snapshot: u64, id: &str| ask(&store, json!({"op":"note_text", "private":false, "snapshot":snapshot, "id":id, "full":true}));
        let text = read(1, found["id"].as_str().unwrap()).unwrap();
        assert_eq!(text["id"], found["id"]);
        assert!(text["text"].as_str().unwrap().contains("kind: audio"), "{text}");
        assert_eq!(read(1, "нет"), Ok(json!({"nothing":true})));
        assert_eq!(read(2, NAME), Err(Fault::UnknownSnapshot));
    }

    #[test]
    fn a_request_goes_through_the_queue() {
        let (_dir, store) = library();
        let file = store.recordings_dir().join(NAME).to_str().unwrap().to_string();
        assert_eq!(ask(&store, json!({"op":"queue_entries"})), Ok(json!({"entries":[]})));
        let pid = std::process::id();
        assert_eq!(ask(&store, json!({"op":"queue_claim", "pid":pid, "now":NOW})), Ok(json!({"nothing":true})));

        let wanted = json!({"file":file, "note_id":"N", "model":"parakeet:ultra", "reason":"studio"});
        // Programs from when a note could be analyzed after it.
        let mut older = wanted.clone();
        older["analyze"] = json!(true);
        let added = ask(&store, json!({"op":"queue_enqueue", "entries":[older, wanted], "now":NOW})).unwrap();
        assert_eq!(added["results"][0], json!({"queued":true}));
        assert_eq!((&added["results"][1]["queued"], &added["results"][1]["open"]["state"]), (&json!(false), &json!("queued")));

        let entry = ask(&store, json!({"op":"queue_claim", "pid":pid, "now":NOW + 2000})).unwrap()["entry"].clone();
        let whole = NOW / 1000 * 1000;
        assert_eq!(entry, json!({
            "file":file, "note_id":"N", "parent_file":null, "attachment_id":null, "model":"parakeet:ultra", "reason":"studio",
            "state":"running", "requested_at":whole, "started_at":whole + 2000, "finished_at":null, "worker_pid":pid, "outcome":null,
        }));
        let end = |requested: &Value, state: &str| ask(&store, json!({
            "op":"queue_finish", "file":file, "requested_at":requested, "state":state, "outcome":"speech: 0 → 3 words", "now":NOW + 9000,
        }));
        assert_eq!(end(&json!(whole - 1000), "done"), Ok(json!({"found":false})));
        assert_eq!(end(&entry["requested_at"], "running"), Err(Fault::Invalid));
        assert_eq!(end(&entry["requested_at"], "done"), Ok(json!({"found":true})));
        let entries = ask(&store, json!({"op":"queue_entries"})).unwrap()["entries"].clone();
        assert_eq!((&entries[0]["state"], &entries[0]["finished_at"], &entries[0]["worker_pid"]), (&json!("done"), &json!(whole + 9000), &Value::Null));

        fs::write(store.base_dir().join("AgentState/retranscription-queue.json"), "{").unwrap();
        for request in [
            json!({"op":"queue_entries"}), json!({"op":"queue_claim", "pid":pid, "now":NOW}), json!({"op":"queue_enqueue", "entries":[wanted], "now":NOW}),
        ] {
            assert!(ask(&store, request).unwrap()["refused"].as_str().unwrap().contains("cannot be read"));
        }
        assert!(end(&entry["requested_at"], "failed").unwrap()["refused"].is_string());
        assert_eq!(fs::read_to_string(store.base_dir().join("AgentState/retranscription-queue.json")).unwrap(), "{");
        assert_eq!(ask(&store, json!({"op":"queue_claim", "pid":0, "now":NOW})), Err(Fault::Invalid));
    }
}
