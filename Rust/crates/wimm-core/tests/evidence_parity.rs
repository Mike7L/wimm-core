//! Frozen Swift answers of `get_note` and their receipts, fingerprints and change kinds. scripts/check-recall.sh also compares the live Swift server.
//! `evidence_differences.json` lists every note where Rust answers otherwise, with its exact answer and why.
#![cfg(unix)]
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use std::process::Command;
use std::time::{Duration, UNIX_EPOCH};
use std::{env, fs};
use wimm_core::fingerprint::{ChangeKind, Fingerprint};
use wimm_core::receipts::ReadReceipt;
use wimm_core::{evidence, recall, store, Library, Store};

/// Set for the copy of this test that runs in one time zone: answers carry local time.
const ZONE: &str = "WIMM_EVIDENCE_ZONE";

/// A mirror holds sidecars and text files, never the recordings and pictures.
const LAYOUTS: [&str; 2] = ["full", "mirror"];

fn reference() -> Value {
    serde_json::from_str(include_str!("swift_evidence.json")).unwrap()
}

/// The zone's notes on disk, and the names of those a mirror does not have.
fn library(zone: &Value, layout: &str) -> (tempfile::TempDir, Library, Vec<String>) {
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
    (root, Library::new(store), absent)
}

/// The answer to one call and the receipt of it.
struct Answer {
    id: String,
    full: bool,
    swift: (String, Value),
    rust: (String, Value),
}

/// With file names for paths.
fn receipt(receipt: Option<ReadReceipt>) -> Value {
    let mut receipt = json!(receipt);
    for key in ["file", "sidecar"] {
        if let Some(name) = receipt[key].as_str().and_then(|path| path.rsplit('/').next()) {
            receipt[key] = json!(name);
        }
    }
    receipt
}

fn answers(zone: &Value, layout: &str) -> Vec<Answer> {
    let (_root, mut library, absent) = library(zone, layout);
    let notes = library.refresh().unwrap();
    let calls = zone["calls"].as_array().unwrap().iter().map(|call| {
        let (id, full) = (call["id"].as_str().unwrap(), call["full"].as_bool().unwrap());
        let swift = match call["error"].as_str() {
            Some(error) => format!("error: {error}"),
            None => call["text"].as_str().unwrap().to_string(),
        };
        let rust = match recall::resolve(notes, id) {
            Ok(note) => {
                let (text, read) = evidence::read_with_receipt(note, full, None);
                (text, receipt(read))
            }
            Err(error) => (format!("error: {error}"), Value::Null),
        };
        Answer { id: id.to_string(), full, swift: (swift, call["receipt"].clone()), rust }
    });
    calls.filter(|call| !absent.contains(&call.id)).collect()
}

/// The hashes are stored in the secretary's marks, so no difference is allowed here.
#[test]
fn fingerprints_and_change_kinds_match_swift() {
    let reference = reference();
    let boundaries: Vec<DateTime<Utc>> =
        reference["boundaries"].as_array().unwrap().iter().map(|date| date.as_str().unwrap().parse().unwrap()).collect();
    let is_json = |sidecar: &Value| serde_json::from_str::<Value>(sidecar.as_str().unwrap()).is_ok();
    let mut problems = Vec::new();
    for (zone, layout) in reference["zones"].as_object().unwrap().values().flat_map(|zone| LAYOUTS.map(|l| (zone, l))) {
        let (_root, mut library, absent) = library(zone, layout);
        let notes = library.refresh().unwrap();
        for (name, file) in zone["files"].as_object().unwrap() {
            let note = match recall::resolve(notes, name) {
                Ok(note) => note,
                // Without its file and a readable sidecar a note has no such name on a mirror.
                Err(_) if absent.contains(name) => continue,
                Err(_) if layout == "mirror" && !is_json(&file["sidecar"]) => continue,
                Err(error) => panic!("{name}: {error}"),
            };
            let print = Fingerprint::of(note);
            let print = json!({"text": print.text, "analysis": print.analysis, "wording": print.wording()});
            let kinds = |since: &DateTime<Utc>| ChangeKind::since(note, *since).into_iter().map(ChangeKind::as_str);
            let kinds: Vec<Vec<&str>> = boundaries.iter().map(|since| kinds(since).collect()).collect();
            for (what, rust) in [("fingerprint", print), ("kinds", json!(kinds))] {
                if file[what] != rust {
                    problems.push(format!("{layout} {name} {what}\n  Swift: {}\n  Rust:  {rust}", file[what]));
                }
            }
        }
    }
    assert!(problems.is_empty(), "{} differences\n{}", problems.len(), problems.join("\n\n"));
}

fn compare(name: &str) {
    let zone = &reference()["zones"][name];
    let known: Vec<Value> = serde_json::from_str(include_str!("evidence_differences.json")).unwrap();
    let known: Vec<&Value> = known.iter().filter(|row| row["zone"] == json!(name)).collect();
    let mut used = vec![false; known.len()];
    let mut problems = Vec::new();
    for layout in LAYOUTS {
        for Answer { id, full, swift: (swift, swift_receipt), rust: (rust, rust_receipt) } in answers(zone, layout) {
            // A row without `full` or `layout` holds for both.
            let is = |row: &Value, key: &str, value: Value| row[key].is_null() || row[key] == value;
            let place = known.iter().position(|row| {
                row["id"] == json!(id) && is(row, "full", json!(full)) && is(row, "layout", json!(layout))
            });
            let call = format!("{name} {layout} {id:?} full={full}");
            // A mirror does not have the files a receipt names. A row can list another receipt.
            let expected = place.and_then(|place| known[place].get("receipt")).unwrap_or(&swift_receipt);
            if layout == "full" && *expected != rust_receipt {
                problems.push(format!("{call} receipt\n  Swift: {expected}\n  Rust:  {rust_receipt}"));
            }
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
        let is_run = String::from_utf8_lossy(&run.stdout).contains("1 passed");
        if !run.status.success() || !is_run {
            failures += &format!("{zone}: {}\n{}\n", run.status, String::from_utf8_lossy(&run.stderr));
        }
    }
    assert!(failures.is_empty(), "{failures}");
}
