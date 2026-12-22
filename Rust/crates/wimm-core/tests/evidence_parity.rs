//! Frozen Swift answers of `get_note`. scripts/check-recall.sh also compares the live Swift server.
//! `evidence_differences.json` lists every note where Rust answers otherwise, with its exact answer and why.
#![cfg(unix)]
use serde_json::{json, Value};
use std::process::Command;
use std::time::{Duration, UNIX_EPOCH};
use std::{env, fs};
use wimm_core::{evidence, recall, store, Library, Store};

/// Set for the copy of this test that runs in one time zone: answers carry local time.
const ZONE: &str = "WIMM_EVIDENCE_ZONE";

/// A mirror holds sidecars and text files, never the recordings and pictures.
const LAYOUTS: [&str; 2] = ["full", "mirror"];

fn reference() -> Value {
    serde_json::from_str(include_str!("swift_evidence.json")).unwrap()
}

/// Every call as `(note reference, full, Swift's answer, Rust's answer)`.
fn answers(zone: &Value, layout: &str) -> Vec<(String, bool, String, String)> {
    let root = tempfile::tempdir().unwrap();
    let store = Store::at(root.path());
    store.ensure_dirs().unwrap();
    let mut absent = Vec::new();
    for (name, file) in zone["files"].as_object().unwrap() {
        let path = store.recordings_dir().join(name);
        let stamp = UNIX_EPOCH + Duration::from_millis(file["mtime_ms"].as_u64().unwrap());
        let write = |path: &std::path::Path, bytes: &[u8]| {
            fs::write(path, bytes).unwrap();
            fs::File::options().write(true).open(path).unwrap().set_modified(stamp).unwrap();
        };
        if layout == "full" || name.ends_with(".md") {
            // Bytes that are not UTF-8 come as numbers.
            let body = match &file["body"] {
                Value::String(text) => text.as_bytes().to_vec(),
                bytes => serde_json::from_value(bytes.clone()).unwrap(),
            };
            write(&path, &body);
        } else if file["sidecar"].is_null() {
            absent.push(name.clone());
        }
        if let Some(sidecar) = file["sidecar"].as_str() {
            write(&store::sidecar_path(&path), sidecar.as_bytes());
        }
    }
    let mut library = Library::new(store);
    let notes = library.refresh().unwrap();
    let calls = zone["calls"].as_array().unwrap().iter().map(|call| {
        let (id, full) = (call["id"].as_str().unwrap(), call["full"].as_bool().unwrap());
        let swift = match call["error"].as_str() {
            Some(error) => format!("error: {error}"),
            None => call["text"].as_str().unwrap().to_string(),
        };
        let rust = match recall::resolve(notes, id) {
            Ok(note) => evidence::read_note(note, full),
            Err(error) => format!("error: {error}"),
        };
        (id.to_string(), full, swift, rust)
    });
    calls.filter(|(id, ..)| !absent.contains(id)).collect()
}

fn compare(name: &str) {
    let zone = &reference()["zones"][name];
    let known: Vec<Value> = serde_json::from_str(include_str!("evidence_differences.json")).unwrap();
    let known: Vec<&Value> = known.iter().filter(|row| row["zone"] == json!(name)).collect();
    let mut used = vec![false; known.len()];
    let mut problems = Vec::new();
    for layout in LAYOUTS {
        for (id, full, swift, rust) in answers(zone, layout) {
            // A row without `full` or `layout` holds for both.
            let is = |row: &Value, key: &str, value: Value| row[key].is_null() || row[key] == value;
            let place = known.iter().position(|row| {
                row["id"] == json!(id) && is(row, "full", json!(full)) && is(row, "layout", json!(layout))
            });
            let call = format!("{name} {layout} {id:?} full={full}");
            match place {
                Some(place) => {
                    used[place] = true;
                    if swift == rust {
                        problems.push(format!("{call}: no longer differs"));
                    } else if known[place]["rust"] != json!(rust) {
                        problems.push(format!("{call}\n  Listed: {}\n  Rust:   {rust:?}", known[place]["rust"]));
                    }
                }
                None if swift == rust => {}
                None => problems.push(format!("{call}\n  Swift: {swift:?}\n  Rust:  {rust:?}")),
            }
        }
    }
    let unused = known.iter().zip(used).filter(|(_, used)| !used);
    problems.extend(unused.map(|(row, _)| format!("listed, but no such call: {row}")));
    assert!(problems.is_empty(), "{} differences\n{}", problems.len(), problems.join("\n\n"));
}

/// Each zone in a process of its own, because the zone is the process's.
#[test]
fn get_note_matches_swift() {
    if let Ok(zone) = env::var(ZONE) {
        return compare(&zone);
    }
    let mut failures = String::new();
    for zone in reference()["zones"].as_object().unwrap().keys() {
        let run = Command::new(env::current_exe().unwrap())
            .args(["get_note_matches_swift", "--exact", "--nocapture"])
            .env("TZ", zone)
            .env(ZONE, zone)
            .output()
            .unwrap();
        if !run.status.success() {
            failures += &format!("{zone}: {}\n{}\n", run.status, String::from_utf8_lossy(&run.stderr));
        }
    }
    assert!(failures.is_empty(), "{failures}");
}
