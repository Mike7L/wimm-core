//! What Swift made of two versions of a note, recorded once in `tests/swift_sync_merge.json`, is demanded of this module.
//! A difference is allowed only when `tests/sync_state_differences.json` gives the reason and holds this module's exact
//! result: `{part, reason, rows: {name: result}}`. A row is named after its section and its place there.

use std::collections::{BTreeMap, BTreeSet};
use std::{env, fs};

use super::*;
use crate::sidecar::same_value;

/// A folder for the rows that differ: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_SYNC_STATE_OUT";
const NOW: &str = "2026-12-25T05:00:00Z";

pub(in crate::sync) struct Row {
    pub(in crate::sync) name: String,
    pub(in crate::sync) ours: Value,
    pub(in crate::sync) theirs: Value,
}

/// `part` is `merge` or `ledger`: both share the list of differences.
pub(in crate::sync) fn demand(part: &str, rows: Vec<Row>) {
    let listed: Vec<Value> = serde_json::from_str(include_str!("../../../tests/sync_state_differences.json")).unwrap();
    let mut allowed = BTreeMap::new();
    for difference in &listed {
        assert!(difference["reason"].as_str().is_some_and(|reason| !reason.is_empty()));
        assert!(["merge", "ledger"].contains(&difference["part"].as_str().unwrap()));
        for (name, result) in difference["rows"].as_object().unwrap().iter().filter(|_| difference["part"] == part) {
            assert!(allowed.insert(name.clone(), result).is_none(), "listed twice: {name}");
        }
    }
    let (mut unlisted, mut names) = (BTreeMap::new(), BTreeSet::new());
    for Row { name, ours, theirs } in rows {
        assert!(names.insert(name.clone()), "two rows are called {name}");
        match allowed.remove(&name) {
            Some(listed) => assert!(same_value(listed, &ours) && !same_value(&ours, &theirs), "{name}: listed otherwise: {ours}"),
            None if same_value(&ours, &theirs) => {}
            None => drop(unlisted.insert(name, json!({"rust": ours, "swift": theirs}))),
        }
    }
    if let Ok(folder) = env::var(OUT) {
        let text = serde_json::to_string_pretty(&unlisted).unwrap();
        fs::write(Path::new(&folder).join(format!("sync_{part}.json")), text).unwrap();
    }
    assert!(allowed.is_empty(), "no such rows: {:?}", allowed.keys());
    let shown: Vec<_> = unlisted.keys().take(20).collect();
    assert!(unlisted.is_empty(), "{} of {} differ: {shown:?}", unlisted.len(), names.len());
}

fn now() -> Time {
    NOW.parse().unwrap()
}

fn object(value: &Value) -> &Object {
    value.as_object().unwrap()
}

fn string(value: &Value) -> &str {
    value.as_str().unwrap()
}

fn listed(role: &Value, name: &Value) -> Listed {
    Listed {
        role: serde_json::from_value(role.clone()).unwrap(),
        relative_path: string(name).into(),
        file_name: string(name).into(),
        byte_size: 1,
        modified_at: Time::UNIX_EPOCH,
    }
}

/// `"refused"` stands for a merge that is not made.
fn merged(result: Result<Object, String>) -> Value {
    result.map_or_else(|_| json!("refused"), |merged| {
        serde_json::from_str(&json!(merged).to_string().replace(&iso8601(now()), "<now>")).unwrap()
    })
}

fn answer(row: &Value) -> Value {
    if row["refused"] == true { json!("refused") } else { row["answer"].clone() }
}

/// What this module makes of a row, and what Swift made of it.
fn both(section: &str, row: &Value) -> (Value, Value) {
    match section {
        // Swift's dates are floating numbers: near today they hold no more than microseconds.
        "cardDate" => {
            let micros = |seconds: &Value| seconds.as_f64().map(|seconds| (seconds * 1e6).round() / 1e6);
            (json!(card_date(row.get("value")).and_then(|date| micros(&card_seconds(date)))), json!(micros(&row["answer"])))
        }
        "mergedCard" => {
            let is = |key: &str| row[key].as_bool().unwrap();
            let merged = card(object(&row["mine"]), object(&row["theirs"]), is("isEdited"), is("isTyped"));
            let theirs = json!({"card": row["card"], "keepsText": row["keepsText"]});
            (json!({"card": merged.card, "keepsText": merged.keeps_text}), theirs)
        }
        "mergedPhoneText" => (merged(phone_text(object(&row["mine"]), string(&row["text"]), now())), answer(row)),
        "mergedTranscription" => (merged(transcripts(object(&row["mine"]), object(&row["theirs"]), now())), answer(row)),
        "localFileName" => {
            let file = listed(&row["role"], &row["name"]);
            (json!(local_name(&file, string(&row["remoteBase"]), string(&row["localBase"]))), answer(row))
        }
        "remoteBase" => {
            let files = row["files"].as_array().unwrap().iter().map(|file| listed(&file["role"], &file["name"])).collect();
            let manifest = Manifest {
                sync_id: "x".into(),
                filename_prefix: string(&row["prefix"]).into(),
                created_at: Time::UNIX_EPOCH,
                updated_at: Time::UNIX_EPOCH,
                origin_device_id: "d".into(),
                schema_version: 1,
                files,
                is_deleted: false,
            };
            (json!(remote_base(&manifest)), answer(row))
        }
        _ => panic!("a section that is not compared: {section}"),
    }
}

#[test]
fn two_versions_become_what_swift_made_of_them() {
    let recorded: Value = serde_json::from_str(include_str!("../../../tests/swift_sync_merge.json")).unwrap();
    let mut rows = Vec::new();
    for (section, list) in object(&recorded) {
        for (index, row) in list.as_array().unwrap().iter().enumerate() {
            let (ours, theirs) = both(section, row);
            rows.push(Row { name: format!("{section} {index}"), ours, theirs });
        }
    }
    assert_eq!(rows.len(), 176);
    demand("merge", rows);
}
