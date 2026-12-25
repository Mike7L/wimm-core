//! Repeats the repairs of `swift_reconcile.json` on its invented workspaces and compares the files with what
//! Swift's `SecretaryDispatcher.reconcile` and `SecretaryOpenItems.settle` left, recorded before they were deleted.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use wimm_core::{open_items, reconcile, Store};

#[test]
fn repairs_match_swift() {
    let cases = recorded("reconcile");
    assert!(cases.len() > 45);
    let mut differences = Vec::new();
    for case in &cases {
        for swift in case["answers"].as_array().unwrap() {
            let dir = library(case["files"].as_object().unwrap());
            let run = swift["run"].as_str().unwrap_or("20261225-101500-0000-reconcile");
            let is_applied = swift["apply"] == true;
            let asked = json!({"document":dir.path().join("docs/me.md"), "apply":is_applied, "relink":case["relink"], "utc_offset":0});
            let done = reconcile::reconcile(&Store::at(dir.path()), &serde_json::from_value(asked).unwrap(), time_of(run), &run[16..20]).unwrap();
            let mut ours = json!({"apply":is_applied, "report":done, "document":text(dir.path(), "docs/me.md"), "registry":text(dir.path(), "docs/me.sources.json")});
            let mut swift = swift.clone();
            swift.as_object_mut().unwrap().remove("run");
            if let Some(name) = ours["report"]["registryBackup"].as_str().map(str::to_string) {
                ours["audit"] = parsed(&text(dir.path(), &name));
                swift["audit"] = parsed(&swift["audit"]);
            }
            if swift["report"]["remappedSources"] == json!([]) {
                swift["report"].as_object_mut().unwrap().remove("remappedSources");
            }
            let is_changed = ours["document"] != case["files"]["docs/me.md"];
            assert_eq!(dir.path().join("docs/.backups").exists(), is_changed, "{}", case["name"]);
            assert!(!dir.path().join("secretary/runs/.lock").exists());
            compare(&format!("{} / apply {is_applied}", case["name"]), &ours, &swift, &mut differences);
        }
    }
    report(differences);
}

#[test]
fn matters_are_numbered_as_in_swift() {
    let mut differences = Vec::new();
    for case in recorded("items") {
        let mut files = serde_json::Map::from_iter([("docs/me.md".to_string(), case["document"].clone())]);
        files.extend((!case["queue"].is_null()).then(|| ("secretary/review_queue.md".to_string(), case["queue"].clone())));
        let dir = library(&files);
        let asked = json!({"document":dir.path().join("docs/me.md"), "previous":case["previous"], "run":null, "utc_offset":0});
        let done = open_items::number_document(&serde_json::from_value(asked).unwrap(), time_of("20261225-101500"), "0000").unwrap();
        let mut ours = case.clone();
        ours["opened"] = json!(done.opened);
        ours["vanished"] = json!(done.vanished);
        ours["document_after"] = text(dir.path(), "docs/me.md");
        ours["queue_after"] = text(dir.path(), "secretary/review_queue.md");
        ours["backups"] = json!(fs::read_dir(dir.path().join("docs/.backups")).map_or(0, |files| files.count()));
        compare(&case["name"].to_string(), &ours, &case, &mut differences);
    }
    report(differences);
}

#[test]
fn a_lock_or_a_file_that_cannot_be_read_stops_both_before_any_write() {
    let document = "# Я\n\nФакт [S1]. **[D]**\n";
    let registry = json!({"sources":[{"source_id":"S1", "status":"pending", "path":"../recordings/n1.meta.json"}], "source_count":1, "counts":{"pending":1}});
    let files = json!({"docs/me.md":document, "docs/me.sources.json":registry.to_string(), "secretary/review_queue.md":""});
    let dir = library(files.as_object().unwrap());
    let (file, queue, lock) = (dir.path().join("docs/me.md"), dir.path().join("secretary/review_queue.md"), dir.path().join("secretary/runs/.lock"));
    let now = time_of("20261225-101500");
    let number = |run: Option<&str>| {
        let asked = json!({"document":file, "previous":null, "run":run, "utc_offset":0});
        open_items::number_document(&serde_json::from_value(asked).unwrap(), now, "0000")
    };
    let repair = |apply: bool| {
        let asked = json!({"document":file, "apply":apply, "relink":[], "utc_offset":0});
        reconcile::reconcile(&Store::at(dir.path()), &serde_json::from_value(asked).unwrap(), now, "0000")
    };
    assert_eq!(number(Some("run")).unwrap_err(), "The workspace is not locked for the run run; nothing applied.");
    fs::write(&lock, json!({"pid":std::process::id(), "run":"run"}).to_string()).unwrap();
    assert_eq!(number(None).unwrap_err(), "Another secretary run is in progress (run).");
    assert_eq!(repair(true).unwrap_err(), "Another secretary run is in progress (run).");
    assert_eq!(json!(repair(false).unwrap())["referencesAdded"], 1);
    fs::write(&queue, b"\xFF").unwrap();
    assert!(number(Some("run")).unwrap_err().contains("not UTF-8"));
    assert_eq!(fs::read_to_string(&file).unwrap(), document);
    assert!(!dir.path().join("docs/.backups").exists());

    // The run has copied the document itself.
    fs::write(&queue, "").unwrap();
    assert_eq!(number(Some("run")).unwrap().opened, [1]);
    assert!(!dir.path().join("docs/.backups").exists() && lock.exists());

    fs::remove_file(&lock).unwrap();
    fs::write(&file, b"\xFF").unwrap();
    assert!(repair(true).unwrap_err().contains("not UTF-8") && number(None).unwrap_err().contains("not UTF-8"));
    assert_eq!(fs::read(&file).unwrap(), b"\xFF");
}

fn recorded(part: &str) -> Vec<Value> {
    let file = format!("{}/tests/swift_reconcile.json", env!("CARGO_MANIFEST_DIR"));
    let mut recorded: Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    serde_json::from_value(recorded[part].take()).unwrap()
}

fn library(files: &serde_json::Map<String, Value>) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    for folder in ["Recordings", "docs", "Trash", "AgentState", "secretary/runs"] {
        fs::create_dir_all(dir.path().join(folder)).unwrap();
    }
    for (path, text) in files {
        fs::write(dir.path().join(path), text.as_str().unwrap()).unwrap();
    }
    dir
}

/// `20261225-101500…`, in UTC.
fn time_of(run: &str) -> DateTime<FixedOffset> {
    chrono::NaiveDateTime::parse_from_str(&run[..15], "%Y%m%d-%H%M%S").unwrap().and_utc().fixed_offset()
}

fn text(root: &Path, path: &str) -> Value {
    fs::read_to_string(root.join(path)).map_or(Value::Null, Value::from)
}

fn parsed(text: &Value) -> Value {
    serde_json::from_str(text.as_str().unwrap()).unwrap()
}

fn compare(name: &str, ours: &Value, swift: &Value, differences: &mut Vec<String>) {
    let keys = swift.as_object().unwrap().keys().chain(ours.as_object().unwrap().keys()).collect::<std::collections::BTreeSet<_>>();
    for key in keys.into_iter().filter(|key| ours.get(key.as_str()) != swift.get(key.as_str())) {
        let (ours, swift) = (ours.get(key).unwrap_or(&Value::Null), swift.get(key).unwrap_or(&Value::Null));
        differences.push(format!("{name}: {key}\n  Rust:  {ours}\n  Swift: {swift}"));
    }
}

fn report(differences: Vec<String>) {
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
}
