//! Frozen Swift answers of `changed_notes`, `marked_notes` and `get_note` over notes with marks,
//! and of `mark_notes` and `set_pass_boundary` with the marks file each call leaves. Then the
//! answers that show the retranscription queue, over different queue files, and what a server
//! started for a secretary's run offers, answers and writes to the run's log, the pages of the
//! document's edits included. `marks_differences.json` lists every call over a queue file where Rust answers otherwise,
//! with its exact answer and why.
#![cfg(unix)]
use chrono::{DateTime, Local};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, UNIX_EPOCH};
use std::{env, fs};
use wimm_core::mcp::McpServer;
use wimm_core::review::Context;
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

fn base64(text: &Value) -> Vec<u8> {
    let digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let text = text.as_str().unwrap().trim_end_matches('=');
    let (mut bytes, mut bits, mut count) = (Vec::new(), 0u32, 0);
    for digit in text.chars() {
        bits = bits << 6 | digits.find(digit).unwrap() as u32;
        count += 6;
        if count >= 8 {
            count -= 8;
            bytes.push((bits >> count) as u8);
        }
    }
    bytes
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
    let mut writer = McpServer::new(store.clone())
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
    fs::write(&marks, reference["states"]["whole"]["marks"].as_str().unwrap()).unwrap();
    let queue = marks.with_file_name("retranscription-queue.json");
    let mut known: Vec<Value> = serde_json::from_str(include_str!("marks_differences.json")).unwrap();
    for (name, expected) in reference["queues"].as_object().unwrap() {
        match expected["queue"].as_str() {
            Some(text) => fs::write(&queue, text).unwrap(),
            None => drop(fs::remove_file(&queue)),
        }
        for call in expected["calls"].as_array().unwrap() {
            let difference = difference(&mut server, &format!("queue: {name}"), call);
            let is_listed = |row: &Value| row["queue"] == json!(name) && row["tool"] == call["tool"] && row["arguments"] == call["arguments"];
            match known.iter().position(is_listed).map(|place| known.swap_remove(place)) {
                None => problems.extend(difference),
                Some(row) if difference.is_none() => problems.push(format!("no longer differs: {row}")),
                Some(row) => {
                    let rust = ask(&mut server, call).0;
                    if row["rust"] != json!(rust) {
                        problems.push(format!("queue: {name}: not the listed answer\nListed: {}\nRust:  {rust}", row["rust"]));
                    }
                }
            }
        }
    }
    problems.extend(known.iter().map(|row| format!("listed, but no such call: {row}")));
    fs::remove_file(&queue).ok();
    let log = marks.with_file_name("SecretaryReads").join("run.jsonl");
    let mut runner = McpServer::new(store)
        .with_private_mode(|| false)
        .with_allowed_tools(None)
        .with_page_limit(Some(2))
        .with_read_log(Some(log.clone()));
    let expected = &reference["secretary"];
    for call in expected["calls"].as_array().unwrap() {
        problems.extend(difference(&mut runner, "secretary", call));
    }
    let listed = runner.handle_line(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#).unwrap();
    let listed: Value = serde_json::from_str(&listed).unwrap();
    let (mut limits, mut capabilities) = (json!({}), json!({}));
    for tool in listed["result"]["tools"].as_array().unwrap() {
        let name = tool["name"].as_str().unwrap();
        if let Some(limit) = tool["inputSchema"]["properties"].get("limit") {
            limits[name] = limit.clone();
        }
        for (key, value) in tool.as_object().unwrap().iter().filter(|(key, _)| key.starts_with("x-")) {
            capabilities[name][key] = value.clone();
        }
    }
    let receipts = fs::read_to_string(log.with_file_name("run.jsonl.queue")).unwrap();
    let receipts: Vec<Value> = receipts.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    for (what, rust) in [("limits", limits), ("capabilities", capabilities), ("queue_receipts", json!(receipts))] {
        if expected[what] != rust {
            problems.push(format!("secretary: {what}\nSwift: {}\nRust:  {rust}", expected[what]));
        }
    }
    let folder = root.path().join("Проверка й");
    fs::create_dir(&folder).unwrap();
    for (i, edit) in expected["reviews"].as_array().unwrap().iter().enumerate() {
        fs::write(folder.join("before.md"), base64(&edit["before"])).unwrap();
        let place = format!("file://{}/", folder.display());
        let context = edit["context"].as_str().unwrap().replace("ROOT/", &place);
        // Swift's name for the document, whichever form of `й` the address has.
        let address = serde_json::from_str::<Value>(&context).unwrap()["document"].as_str().unwrap().to_string();
        let name = if address.contains("%D0%B9") { "me й.md" } else { "me и\u{306}.md" };
        fs::write(folder.join(name), base64(&edit["after"])).unwrap();
        let log = folder.join("run.jsonl.review");
        fs::remove_file(&log).ok();
        runner = runner.with_review(Some(Context::parse(&context).unwrap()));
        for call in edit["calls"].as_array().unwrap() {
            problems.extend(difference(&mut runner, &format!("review {i}"), call));
        }
        let receipts = fs::read_to_string(&log).unwrap();
        let receipts: Vec<Value> = receipts.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
        if edit["receipts"] != json!(receipts) {
            problems.push(format!("review {i}: receipts\nSwift: {}\nRust:  {}", edit["receipts"], json!(receipts)));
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
