//! What Swift's ledger held and wrote, recorded once in `tests/swift_sync_ledger.json`, is demanded of this module, step
//! by step. Differences are listed as `merge::parity` says. A row is named after its sequence, its step and the call.
//!
//! Three things are not compared as they stand:
//! - The revision counts from the last opening: only whether it moves is asked for, and reading counts here as one move.
//! - A fault is compared by its kind, not by its words.
//! - `markUploaded` has no counterpart: what it left is put in as a whole entry, so that the steps after it can be compared.

use super::*;
use crate::sync::merge::parity::{demand, Row};

fn recorded() -> Value {
    serde_json::from_str(include_str!("../../../tests/swift_sync_ledger.json")).unwrap()
}

fn list(value: &Value) -> &[Value] {
    value.as_array().unwrap()
}

fn string(value: &Value) -> &str {
    value.as_str().unwrap()
}

fn time(value: &Value) -> Time {
    // A Swift date near today holds no more than microseconds.
    Time::from_timestamp_micros((value.as_f64().unwrap() * 1e6).round() as i64).unwrap()
}

fn time_or_none(value: &Value) -> Option<Time> {
    (!value.is_null()).then(|| time(value))
}

fn text_or_none(value: &Value) -> Option<String> {
    value.as_str().map(String::from)
}

fn seconds(time: Time) -> Value {
    json!(time.timestamp_micros() as f64 / 1e6)
}

fn decoded(base64: &Value) -> Option<Vec<u8>> {
    const LETTERS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let text = base64.as_str()?.trim_end_matches('=');
    let sixes: Vec<usize> = text.bytes().map(|letter| LETTERS.iter().position(|known| *known == letter).unwrap()).collect();
    let bytes = |group: &[usize]| {
        let bits = group.iter().fold(0, |bits, six| bits << 6 | six) << (6 * (4 - group.len()));
        [bits >> 16, bits >> 8, bits].map(|byte| byte as u8).into_iter().take(group.len() - 1).collect::<Vec<_>>()
    };
    Some(sixes.chunks(4).flat_map(bytes).collect())
}

/// The journal's whole lines, the entries of one by their ids, and the bytes after them.
fn journal(bytes: Option<Vec<u8>>) -> Value {
    let Some(bytes) = bytes else { return Value::Null };
    let end = bytes.iter().rposition(|byte| *byte == b'\n').map_or(0, |last| last + 1);
    let lines = bytes[..end].split_inclusive(|byte| *byte == b'\n').map(|line| {
        let Ok(mut change) = serde_json::from_slice::<Value>(line) else { return json!({"unreadable": line}) };
        if let Some(entries) = change["entries"].as_array_mut() {
            entries.sort_by_key(|entry| entry["syncId"].as_str().unwrap_or_default().to_string());
        }
        change
    });
    json!({"lines": lines.collect::<Vec<_>>(), "rest": &bytes[end..]})
}

fn snapshot(bytes: Option<Vec<u8>>) -> Value {
    bytes.map_or(Value::Null, |bytes| serde_json::from_slice(&bytes).unwrap_or_else(|_| json!({"unreadable": bytes})))
}

fn kind(fault: Fault) -> &'static str {
    match fault {
        Fault::Unreadable(why) if why.contains("out of order") => "invalidJournalSequence",
        Fault::Unreadable(why) if why.contains("is damaged at") => "decoding",
        other => panic!("{other:?}"),
    }
}

struct Tape {
    _dir: tempfile::TempDir,
    store: Store,
    ledger: Ledger,
    /// The revision when it was opened.
    opened: u64,
}

impl Tape {
    fn new(row: &Value) -> Tape {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(store.base_dir().join("sync")).unwrap();
        for file in row["files"].as_array().into_iter().flatten() {
            let path = store.recordings_dir().join(string(&file["name"]));
            fs::write(&path, "x").unwrap();
            File::options().write(true).open(path).unwrap().set_modified(time(&file["modifiedAt"]).into()).unwrap();
        }
        let ledger = Ledger::at(store.base_dir());
        for (path, before) in [(ledger.snapshot(), "stateBefore"), (ledger.journal(), "journalBefore")] {
            if let Some(bytes) = decoded(&row[before]) {
                fs::write(path, bytes).unwrap();
            }
        }
        Tape { _dir: dir, store, ledger, opened: 0 }
    }

    fn open(&mut self) -> Result<(), Fault> {
        // The lock of the one before must go first.
        self.ledger = Ledger::at(self.store.base_dir());
        let opened = self.ledger.usable();
        self.opened = self.ledger.revision;
        opened
    }

    fn file(&self, name: &Value) -> PathBuf {
        self.store.recordings_dir().join(string(name))
    }

    fn relative(&self, name: &Value) -> String {
        self.store.relative_path(&self.file(name))
    }

    /// What a caller is shown. A damaged ledger shows nothing at all.
    fn shown(&mut self) -> Value {
        if let Err(fault) = self.ledger.usable() {
            return json!({"refused": kind(fault)});
        }
        let entry = |entry: &Entry| {
            let mut shown = json!(entry);
            shown["updatedAt"] = seconds(entry.updated_at);
            if let Some(version) = entry.local_modified_at {
                shown["localModifiedAt"] = seconds(version);
            }
            shown
        };
        json!({
            "entries": self.ledger.state.entries.iter().map(|(key, value)| (key.clone(), entry(value))).collect::<Map<_, _>>(),
            "lastSyncAt": self.ledger.last_sync_at().map(seconds),
            "journalSequence": self.ledger.state.journal_sequence,
            "revision": self.ledger.revision() - self.opened,
        })
    }

    fn files(&self) -> Value {
        json!({"state": snapshot(fs::read(self.ledger.snapshot()).ok()), "journal": journal(fs::read(self.ledger.journal()).ok())})
    }

    /// Answers how many entries went, for the call that says so.
    fn play(&mut self, call: &str, with: &Value) -> Result<Value, Fault> {
        let id = with["id"].as_str().unwrap_or_default();
        let done = match call {
            "enqueueUploads" => {
                let uploads: Vec<_> = list(&with["uploads"])
                    .iter()
                    .map(|note| (string(&note["id"]).to_string(), self.relative(&note["file"]), time(&note["updatedAt"])))
                    .collect();
                let versions: Vec<_> =
                    with["versions"].as_object().unwrap().iter().map(|(id, version)| (id.clone(), time(version))).collect();
                self.ledger.enqueue(&uploads, &versions)
            }
            "markUploaded" => {
                let known = self.ledger.entry(id).cloned();
                if known.as_ref().is_some_and(|entry| entry.status == Status::PendingDelete) {
                    return Ok(Value::Null);
                }
                let known = known.unwrap_or_else(|| Entry::new(id, "", Status::Uploaded, Time::UNIX_EPOCH));
                self.ledger.downloaded(Entry {
                    status: Status::Uploaded,
                    updated_at: time(&with["updatedAt"]),
                    last_error: None,
                    retry_count: 0,
                    cloud_change_tag: text_or_none(&with["tag"]),
                    local_modified_at: time_or_none(&with["version"]).or(known.local_modified_at),
                    ..known
                })
            }
            "markDownloaded" => {
                let mut entry = Entry::new(id, &self.relative(&with["file"]), Status::Downloaded, time(&with["updatedAt"]));
                entry.cloud_change_tag = text_or_none(&with["tag"]);
                entry.local_modified_at = time_or_none(&with["version"]);
                self.ledger.downloaded(entry)
            }
            "markSynced" => {
                let (file, relative) = (self.file(&with["file"]), self.relative(&with["file"]));
                assert_eq!(local_version(&file), time_or_none(&with["versionOnDisk"]));
                self.ledger.synced(id, Synced {
                    file: &file,
                    relative,
                    status: serde_json::from_value(with["status"].clone()).unwrap(),
                    tag: text_or_none(&with["tag"]),
                    updated_at: time(&with["updatedAt"]),
                    version: time_or_none(&with["version"]),
                    over_delete: with["overDelete"].as_bool().unwrap(),
                })
            }
            "markFailed" => self.ledger.failed(id, string(&with["error"])),
            "enqueueDeletions" => {
                let notes: Vec<_> =
                    list(&with["notes"]).iter().map(|note| (string(&note["id"]).to_string(), self.relative(&note["file"]))).collect();
                self.ledger.delete(&notes, time(&with["updatedAt"]))
            }
            "markDeleteSent" => self.ledger.delete_sent(id, time(&with["updatedAt"])),
            "markDeleteFailed" => self.ledger.delete_failed(id, string(&with["error"])),
            // Recorded only for entries far ahead of any clock.
            "markRestored" => self.ledger.restored(id, &self.relative(&with["file"]), Time::UNIX_EPOCH),
            "removeEntries" => {
                let ids: Vec<_> = list(&with["ids"]).iter().map(|id| string(id).to_string()).collect();
                return self.ledger.remove(&ids).map(|count| json!(count));
            }
            "noteLastSyncAt" => self.ledger.note_sync(time(&with["at"])),
            "checkpoint" => self.ledger.checkpoint().map_err(unsaved),
            "reopen" => self.open(),
            _ => panic!("a call that is not compared: {call}"),
        };
        done.map(|()| Value::Null)
    }
}

/// Swift's record in the form of `Tape::shown`.
fn shown(record: &Value, opened: u64) -> Value {
    if record.is_null() {
        return Value::Null;
    }
    let entry = |pair: &Value| {
        let mut entry = pair["entry"].clone();
        for key in ["updatedAt", "localModifiedAt"] {
            if entry.get(key).is_some() {
                entry[key] = seconds(time(&entry[key]));
            }
        }
        (string(&pair["key"]).to_string(), entry)
    };
    json!({
        "entries": list(&record["entries"]).iter().map(entry).collect::<Map<_, _>>(),
        "lastSyncAt": time_or_none(&record["lastSyncAt"]).map(seconds),
        "journalSequence": record["journalSequence"],
        "revision": record["revision"].as_u64().unwrap() - opened,
    })
}

fn files(row: &Value) -> Value {
    json!({"state": snapshot(decoded(&row["state"])), "journal": journal(decoded(&row["journal"]))})
}

fn sequences(recorded: &Value, rows: &mut Vec<Row>) {
    for row in list(&recorded["sequences"]) {
        let name = string(&row["name"]);
        let mut tape = Tape::new(row);
        tape.open().unwrap();
        let mut opened = row["opened"]["revision"].as_u64().unwrap();
        rows.push(Row { name: format!("{name}: opened"), ours: tape.shown(), theirs: shown(&row["opened"], opened) });
        for (index, step) in list(&row["steps"]).iter().enumerate() {
            let call = string(&step["do"]);
            let answer = tape.play(call, &step["with"]);
            if call == "reopen" {
                opened = step["after"]["revision"].as_u64().unwrap();
            }
            let (removed, refused) = match answer {
                Ok(removed) => (removed, Value::Null),
                Err(fault) => (Value::Null, json!(kind(fault))),
            };
            let after = if step["after"].is_null() { Value::Null } else { tape.shown() };
            let ours = json!({"after": after, "removed": removed, "refused": refused});
            let theirs = json!({"after": shown(&step["after"], opened), "removed": step["removed"], "refused": step["refused"]});
            rows.push(Row { name: format!("{name}: {} {call}", index + 1), ours, theirs });
        }
        rows.push(Row { name: format!("{name}: on disk"), ours: tape.files(), theirs: files(row) });
    }
}

fn damaged(recorded: &Value, rows: &mut Vec<Row>) {
    let write = &recorded["damagedWrite"];
    let with = json!({"uploads": [write], "versions": {}});
    for row in list(&recorded["damaged"]) {
        let name = string(&row["name"]);
        let mut tape = Tape::new(row);
        let refused = tape.open().err().map(kind);
        let opened = tape.shown();
        let has_written = tape.play("enqueueUploads", &with).is_ok();
        let ours = json!({"refused": refused, "opened": opened, "wrote": has_written, "end": tape.shown(), "files": tape.files()});
        let theirs = json!({
            "refused": row["refused"],
            "opened": shown(&row["opened"], 0),
            "wrote": row["wrote"],
            "end": shown(&row["end"], 0),
            "files": files(row),
        });
        rows.push(Row { name: format!("damaged, {name}"), ours, theirs });
    }
}

#[test]
fn the_ledger_goes_the_way_of_swifts() {
    let recorded = recorded();
    let mut rows = Vec::new();
    sequences(&recorded, &mut rows);
    damaged(&recorded, &mut rows);
    assert_eq!(rows.len(), 395);
    demand("ledger", rows);
}
