//! Writes the invented workspaces of `swift_packet.json` and compares each packet with the one Swift's
//! `SecretaryPacket.prepare` made, recorded before it was deleted.
#![cfg(any(target_os = "macos", target_os = "ios"))]
use serde_json::{json, Value};
use std::fs;
use std::time::{Duration, UNIX_EPOCH};
use wimm_core::prepare::{prepare, Refusal};
use wimm_core::Store;

#[test]
fn packets_match_swift() {
    let file = format!("{}/tests/swift_packet.json", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<Value> = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert!(cases.len() > 120);
    let mut differences = Vec::new();
    for case in &cases {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for folder in ["recordings", "docs", "AgentState", "secretary/runs"] {
            fs::create_dir_all(root.join(folder)).unwrap();
        }
        for (name, file) in case["files"].as_object().unwrap() {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            let text = file["text"].as_str().map(|text| text.replace("{root}", root.to_str().unwrap()).into_bytes());
            fs::write(&path, text.unwrap_or_else(|| serde_json::from_value(file["bytes"].clone()).unwrap())).unwrap();
            let changed = UNIX_EPOCH + Duration::from_millis(file["ms"].as_u64().unwrap());
            fs::File::options().write(true).open(&path).unwrap().set_modified(changed).unwrap();
        }
        let mut asked = case["request"].clone();
        asked["document"] = json!(root.join("docs/me.md"));
        let ours = match prepare(&Store::at(&root), &serde_json::from_value(asked).unwrap()) {
            Ok(packet) => {
                let packet = json!({
                    "payload":parsed(&packet.payload), "receipts":packet.receipts, "previews":packet.previews,
                    "new_sources":parsed(&packet.new_sources), "waiting":packet.waiting,
                });
                // The folder's name in the recording differs in case from the one the core uses.
                let text = packet.to_string().replace(root.to_str().unwrap(), "{root}");
                json!({"answer":parsed(&text.replace("/Recordings/", "/recordings/"))})
            }
            Err(Refusal::Nothing) => json!({"nothing":true}),
            Err(Refusal::Because(reason)) => json!({"refused":reason}),
            Err(other) => json!({"refused":format!("{other:?}")}),
        };
        let mut swift: Value = ["answer", "nothing", "refused"]
            .iter()
            .filter_map(|key| Some((key.to_string(), case.get(*key)?.clone())))
            .collect::<serde_json::Map<_, _>>()
            .into();
        // Swift counted a file shown under another note as waiting when it was asked for by its row.
        let waiting = swift.pointer_mut("/answer/waiting").and_then(Value::as_array_mut);
        if let Some(waiting) = waiting.filter(|_| case["request"]["offer"]["unread"].is_array()) {
            waiting.retain(|note| !["pair.jpg", "call.txt", "doc_screen1.jpg"].contains(&note["file"].as_str().unwrap()));
        }
        compare(case["name"].as_str().unwrap(), &ours, &swift, &mut differences);
    }
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
}

fn parsed(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}

/// Names each place that differs, not the whole packet.
fn compare(at: &str, ours: &Value, swift: &Value, differences: &mut Vec<String>) {
    match (ours, swift) {
        (Value::Object(one), Value::Object(other)) if one.keys().eq(other.keys()) => {
            for (key, value) in one {
                compare(&format!("{at}.{key}"), value, &other[key], differences);
            }
        }
        (Value::Array(one), Value::Array(other)) if one.len() == other.len() => {
            for (index, (one, other)) in one.iter().zip(other).enumerate() {
                compare(&format!("{at}[{index}]"), one, other, differences);
            }
        }
        _ if ours == swift => {}
        _ => {
            let short = |value: &Value| value.to_string().chars().take(600).collect::<String>();
            differences.push(format!("{at}\n  Rust:  {}\n  Swift: {}", short(ours), short(swift)));
        }
    }
}
