//! What Swift's writers left in a note's sidecar, recorded once in `tests/swift_note_change.json`, is demanded of this
//! module. A difference is allowed only when `tests/note_change_differences.json` gives the reason and holds this
//! module's exact result: `{reason, rows: {name: after}}`, where `"refused"` stands for a change that is not made.
//!
//! Two things differ everywhere on purpose and are not listed. A note always learns its `fileExtension`, and the copy
//! `.metadata.json` of the recorder is no longer written.

use std::collections::BTreeMap;
use std::{env, fs};

use super::*;
use crate::sidecar::same_value;

/// A folder for the rows that differ: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_NOTE_CHANGE_OUT";
const NOW: &str = "2026-12-25T05:00:00+01:00";

fn now() -> DateTime<Local> {
    NOW.parse().unwrap()
}

fn filled(value: &Value, root: &str) -> Value {
    match value {
        Value::String(text) => json!(text.replace("<now>", &iso8601(now())).replace("<root>", root)),
        Value::Array(list) => list.iter().map(|value| filled(value, root)).collect(),
        Value::Object(map) => map.iter().map(|(key, value)| (key.clone(), filled(value, root))).collect(),
        other => other.clone(),
    }
}

fn put(path: &Path, value: &Value) {
    match value {
        Value::Null => {}
        value => fs::write(path, value["raw"].as_str().map_or_else(|| value.to_string(), String::from)).unwrap(),
    }
}

fn found(path: &Path) -> Value {
    let Ok(text) = fs::read_to_string(path) else { return Value::Null };
    serde_json::from_str::<Sidecar>(&text).map_or_else(|_| json!({"raw":text}), Value::Object)
}

fn without_extension(mut meta: Value) -> Value {
    if let Some(meta) = meta.as_object_mut() {
        meta.remove(FILE_EXTENSION_KEY);
    }
    meta
}

/// What the note says after the request, and what Swift had left. `"refused"`: nothing was written, with an error.
fn both(row: &Value) -> (Value, Value) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = Store::at(&root);
    store.ensure_dirs().unwrap();
    let filled = |key: &str| filled(&row[key], root.to_str().unwrap());
    let note = store.recordings_dir().join(row["file"].as_str().unwrap());
    if row["hasFile"] == true {
        fs::write(&note, "x").unwrap();
    }
    for other in row["files"].as_array().unwrap() {
        fs::write(note.with_file_name(other.as_str().unwrap()), "x").unwrap();
    }
    let (meta, old) = (note.with_extension("meta.json"), note.with_extension("metadata.json"));
    put(&meta, &filled("before"));
    put(&old, &filled("legacy"));
    let before = (found(&meta), found(&old));
    let asked = serde_json::from_value(filled("request")).unwrap_or_else(|error| panic!("{}: {error}", row["name"]));
    let answer = change(&store, asked, now());
    let after = (found(&meta), found(&old));
    if answer.is_err() || answer.is_ok_and(|answer| answer["is_written"] == false) {
        assert_eq!(after, before, "{}: written all the same", row["name"]);
    }
    let shown = |(meta, old): (Value, Value)| without_extension(if meta.is_null() { old } else { meta });
    let is_same = shown(after.clone()) == shown(before);
    let ours = if is_same && row["refused"] == true { json!("refused") } else { shown(after) };
    let theirs = if row["refused"] == true { json!("refused") } else { shown((filled("after"), filled("legacyAfter"))) };
    (ours, theirs)
}

#[test]
fn the_sidecar_is_what_swift_made_of_it() {
    let recorded: Value = serde_json::from_str(include_str!("../../tests/swift_note_change.json")).unwrap();
    let listed: Vec<Value> = serde_json::from_str(include_str!("../../tests/note_change_differences.json")).unwrap();
    let mut allowed = BTreeMap::new();
    for difference in &listed {
        assert!(difference["reason"].as_str().is_some_and(|reason| !reason.is_empty()));
        for (name, after) in difference["rows"].as_object().unwrap() {
            assert!(allowed.insert(name.as_str(), after).is_none(), "listed twice: {name}");
        }
    }
    let (mut unlisted, mut count) = (BTreeMap::new(), 0);
    for row in recorded["rows"].as_array().unwrap() {
        count += 1;
        let name = row["name"].as_str().unwrap();
        let (ours, theirs) = both(row);
        let stamp = iso8601(now());
        let ours: Value = serde_json::from_str(&ours.to_string().replace(&stamp, "<now>")).unwrap();
        let theirs: Value = serde_json::from_str(&theirs.to_string().replace(&stamp, "<now>")).unwrap();
        match allowed.remove(name) {
            Some(listed) => assert!(same_value(listed, &ours) && !same_value(&ours, &theirs), "{name}: listed otherwise: {ours}"),
            None if same_value(&ours, &theirs) => {}
            None => drop(unlisted.insert(name, json!({"rust":ours, "swift":theirs, "before":row["before"], "request":row["request"]}))),
        }
    }
    assert!(allowed.is_empty(), "no such rows: {:?}", allowed.keys());
    if let Ok(folder) = env::var(OUT) {
        fs::write(Path::new(&folder).join("note_change.json"), serde_json::to_string_pretty(&unlisted).unwrap()).unwrap();
    }
    assert!(count > 1000 && unlisted.is_empty(), "{} of {count} differ: {:?}", unlisted.len(), unlisted.keys().take(20).collect::<Vec<_>>());
}
