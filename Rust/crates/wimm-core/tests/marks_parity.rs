//! Frozen Swift answers of `changed_notes`, `marked_notes` and `get_note` over notes with marks,
//! and of `mark_notes` and `set_pass_boundary` with the marks file each call leaves.
//! scripts/check-recall.sh also compares the live Swift server.
#![cfg(unix)]
use chrono::{DateTime, Local};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, UNIX_EPOCH};
use std::{env, fs};
use wimm_core::mcp::McpServer;
use wimm_core::{store, Store};

/// Set for the copy of this test that runs in the zone of the reference: answers carry local time.
const CHILD: &str = "WIMM_MARKS_CHILD";

/// Rust words two refusals differently.
fn in_rust(error: &str) -> String {
    if error.starts_with("No pass boundary is stored yet") {
        return "No pass boundary is stored yet; the secretary has not finished a pass.".to_string();
    }
    let date = error.split_once(" must be ").and_then(|(name, rest)| Some((name, rest.split_once(", got ")?)));
    match date {
        Some((name, (forms, given))) => format!("{name}: {} is not a date ({forms})", given.trim_end_matches('.')),
        None => error.to_string(),
    }
}

fn write(path: &Path, text: &Value, ms: &Value) {
    fs::write(path, text.as_str().unwrap()).unwrap();
    let stamp = UNIX_EPOCH + Duration::from_millis(ms.as_u64().unwrap());
    fs::File::options().write(true).open(path).unwrap().set_modified(stamp).unwrap();
}

/// The answer without the moment it was asked at.
fn timeless(text: &str) -> String {
    text.lines().filter(|line| !line.starts_with("as_of: ")).collect::<Vec<_>>().join("\n")
}

/// The text of the answer, and whether it is an error.
fn ask(server: &mut McpServer, call: &Value) -> (String, bool) {
    let request = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                         "params": {"name": call["tool"], "arguments": call["arguments"]}});
    let reply: Value = serde_json::from_str(&server.handle_line(&request.to_string()).unwrap()).unwrap();
    let text = timeless(reply["result"]["content"][0]["text"].as_str().unwrap());
    (text, reply["result"]["isError"] == json!(true))
}

/// Both files say the same. Swift drops what it does not know and writes every date in UTC; Rust
/// leaves the marks it does not change as they are.
fn same_marks(swift: &Value, rust: &Value) -> bool {
    match (swift, rust) {
        (Value::Object(swift), Value::Object(rust)) => {
            swift.iter().all(|(key, value)| rust.get(key).is_some_and(|other| same_marks(value, other)))
                && rust.iter().all(|(key, value)| swift.contains_key(key) || value.is_null() || key == "later")
        }
        (Value::String(swift), Value::String(rust)) => {
            let date = |text: &str| DateTime::parse_from_rfc3339(text).ok();
            swift == rust || date(swift).is_some_and(|swift| date(rust) == Some(swift))
        }
        _ => swift == rust,
    }
}

fn compare() {
    let reference: Value = serde_json::from_str(include_str!("swift_marks.json")).unwrap();
    let root = tempfile::tempdir().unwrap();
    let store = Store::at(root.path());
    store.ensure_dirs().unwrap();
    for (name, file) in reference["files"].as_object().unwrap() {
        let path = store.recordings_dir().join(name);
        write(&path, &file["body"], &file["file_ms"]);
        if !file["sidecar"].is_null() {
            write(&store::sidecar_path(&path), &file["sidecar"], &file["sidecar_ms"]);
        }
    }
    for (name, text) in reference["trash"].as_object().unwrap() {
        fs::write(store.trash_dir().join(name), text.as_str().unwrap()).unwrap();
    }
    let marks = store.base_dir().join("AgentState").join("marks.json");
    fs::create_dir_all(marks.parent().unwrap()).unwrap();
    let mut server = McpServer::new(store.clone()).with_private_mode(|| false).with_allowed_tools(None);
    // An hour after the first note, and a part of a second: the marks hold whole ones.
    let now: DateTime<Local> = (UNIX_EPOCH + Duration::from_millis(1_796_461_200_600)).into();
    let writing = ["mark_notes", "set_pass_boundary"].map(String::from);
    let mut writer = McpServer::new(store)
        .with_private_mode(|| false)
        .with_allowed_tools(Some(HashSet::from(writing)))
        .with_clock(move || now);

    let mut problems = Vec::new();
    for (state, expected) in reference["states"].as_object().unwrap() {
        match expected["marks"].as_str() {
            Some(text) => fs::write(&marks, text).unwrap(),
            None => drop(fs::remove_file(&marks)),
        }
        for call in expected["calls"].as_array().unwrap() {
            problems.extend(difference(&mut server, state, call));
        }
        for call in expected["writes"].as_array().unwrap() {
            let before = fs::read_to_string(&marks).ok();
            problems.extend(difference(&mut writer, state, call));
            let after = fs::read_to_string(&marks).ok();
            let (swift, rust) = (call["after"].as_str().unwrap(), after.as_deref().unwrap_or_default());
            let is_same = if call["error"].is_null() {
                same_marks(&serde_json::from_str(swift).unwrap(), &serde_json::from_str(rust).unwrap_or_default())
            } else {
                before == after
            };
            if !is_same {
                problems.push(format!("{state}: marks after {} {}\nSwift: {swift}\nRust:  {rust}", call["tool"], call["arguments"]));
            }
        }
    }
    assert!(problems.is_empty(), "{} differences\n{}", problems.len(), problems.join("\n\n"));
}

fn difference(server: &mut McpServer, state: &str, call: &Value) -> Option<String> {
    let (rust, is_error) = ask(server, call);
    let swift = match call["error"].as_str() {
        Some(error) => in_rust(error),
        None => call["text"].as_str().unwrap().to_string(),
    };
    let swift = timeless(&swift);
    let is_same = is_error != call["error"].is_null() && rust == swift;
    (!is_same).then(|| format!("{state}: {} {}\nSwift: {swift}\nRust:  {rust}", call["tool"], call["arguments"]))
}

/// In a process of its own, because the zone is the process's.
#[test]
fn marks_and_changes_match_swift() {
    if env::var_os(CHILD).is_some() {
        return compare();
    }
    let run = Command::new(env::current_exe().unwrap())
        .args(["marks_and_changes_match_swift", "--exact", "--nocapture"])
        .env("TZ", "Europe/Berlin")
        .env(CHILD, "1")
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    assert!(String::from_utf8_lossy(&run.stdout).contains("1 passed"), "the comparison did not run");
}
