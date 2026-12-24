//! Writes the invented libraries of `swift_waiting.json` and compares with what Swift's
//! `SecretaryPassPlanner.scan` counted, recorded at commit c581a52 before it was deleted.
#![cfg(any(target_os = "macos", target_os = "ios"))]
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use std::time::{Duration, UNIX_EPOCH};
use wimm_core::waiting::{scan, Refusal};
use wimm_core::{registry, store, Store};

fn write(path: &Path, bytes: &[u8], ms: &Value) {
    fs::write(path, bytes).unwrap();
    let stamp = UNIX_EPOCH + Duration::from_millis(ms.as_u64().unwrap());
    fs::File::options().write(true).open(path).unwrap().set_modified(stamp).unwrap();
}

#[test]
fn counts_match_swift() {
    let file = format!("{}/tests/swift_waiting.json", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<Value> = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert!(cases.len() > 450);
    let mut differences = Vec::new();
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for folder in ["docs", "AgentState"] {
            fs::create_dir_all(dir.path().join(folder)).unwrap();
        }
        for file in case["files"].as_array().unwrap() {
            let path = store.recordings_dir().join(file["name"].as_str().unwrap());
            write(&path, &serde_json::from_value::<Vec<u8>>(file["body"].clone()).unwrap(), &file["file_ms"]);
            if let Some(sidecar) = file["sidecar"].as_str() {
                write(&store::sidecar_path(&path), sidecar.as_bytes(), &file["sidecar_ms"]);
            }
        }
        if let Some(marks) = case["marks"].as_str() {
            fs::write(dir.path().join("AgentState/marks.json"), marks).unwrap();
        }
        let document = dir.path().join("docs/me.md");
        if let Some(rows) = case["registry"].as_str() {
            fs::write(registry::path(&document), rows).unwrap();
        }

        let ms = |date: Option<DateTime<Utc>>| date.map(|date| date.timestamp_millis());
        let answer = match scan(&store, &document, case["from_start"].as_bool().unwrap()) {
            Ok(None) => Value::Null,
            // Swift gave no reason: the scan was as unknown as before the first pass.
            Err(Refusal::Marks(_)) => Value::Null,
            Err(refusal) => panic!("{name}: {refusal:?}"),
            Ok(Some(found)) => {
                let mut answer = json!({"pending": found.pending, "unmarked": found.unmarked, "bytes": found.bytes});
                for (key, date) in [("boundary", found.boundary), ("oldest", found.oldest)] {
                    if let Some(ms) = ms(date) {
                        answer[key] = json!(ms);
                    }
                }
                answer
            }
        };
        if answer != case["scan"] {
            differences.push(format!("{name}: {answer}, Swift: {}", case["scan"]));
        }
    }
    assert!(differences.is_empty(), "{}", differences.join("\n"));
}
