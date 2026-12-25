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
            // Two marks with one source, which Swift noticed only after an answer. `unwritable` tests that.
            let text = match case["name"].as_str() {
                Some("a failed recording with a new transcript") if name == "AgentState/marks.json" => {
                    let mut marks: Value = serde_json::from_slice(&text.unwrap()).unwrap();
                    marks["marks"]["same.txt"]["source"] = json!("S2");
                    Some(marks.to_string().into_bytes())
                }
                _ => text,
            };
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

/// What no answer could be written to is said before a model is paid.
#[test]
fn unwritable() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    for folder in ["recordings", "docs", "AgentState", "secretary/runs"] {
        fs::create_dir_all(root.join(folder)).unwrap();
    }
    let write = |name: &str, bytes: &[u8]| fs::write(root.join(name), bytes).unwrap();
    let row = |id: &str, note: &str| {
        json!({"source_id":id, "path":format!("../recordings/{note}.meta.json"), "note_file":format!("{note}.txt"), "status":"pending", "reason":"r"})
    };
    let registry = |rows: Vec<Value>| json!({"source_count":rows.len(), "counts":{"pending":rows.len()}, "sources":rows});
    let marks = |marks: &[(&str, &str)]| {
        let mark = |source: &str| json!({"status":"pending", "source":source, "markedAt":"2026-12-18T12:00:00Z", "noteId":"X", "text":"old", "analysis":"old"});
        let marks: serde_json::Map<_, _> = marks.iter().map(|(file, source)| (file.to_string(), mark(source))).collect();
        write("AgentState/marks.json", json!({"schema":"AgentState@v1", "marks":marks}).to_string().as_bytes());
    };
    let ask = || {
        let asked = json!({
            "document":root.join("docs/me.md"), "name":"docs/me.md", "run":"run", "now":1_797_768_000_000_i64,
            "source_bytes":60_000, "document_bytes":60_000, "admit_images":false, "retry":false, "offer":"changed", "max_sources":null,
        });
        prepare(&Store::at(&root), &serde_json::from_value(asked).unwrap())
    };
    let refused = || match ask() {
        Err(Refusal::Because(reason)) => reason,
        other => panic!("{:?}", other.map(|packet| packet.payload)),
    };
    let packet = || parsed(&ask().unwrap_or_else(|refusal| panic!("{refusal:?}")).payload);
    for note in ["one", "two"] {
        write(&format!("recordings/{note}.txt"), format!("Заметка {note} про маяк").as_bytes());
        write(&format!("recordings/{note}.meta.json"), json!({"recordingId":format!("{note}.txt")}).to_string().as_bytes());
    }
    write("docs/me.md", "# Документ\n\nСтарый текст.\n".as_bytes());
    write("docs/me.sources.json", registry(vec![row("S1", "one"), row("S2", "two")]).to_string().as_bytes());

    marks(&[("one.txt", "S1"), ("two.txt", "S2")]);
    assert_eq!(packet()["selected_count"], 2);

    // The mark names another row than the registry.
    marks(&[("one.txt", "S1"), ("two.txt", "S7")]);
    let shown = packet();
    assert_eq!((&shown["selected_count"], &shown["blocked_sources"][0]["source"]), (&json!(1), &json!("S2")));
    let reason = shown["blocked_sources"][0]["reason"].as_str().unwrap();
    assert!(reason.contains("names S7, but the registry lists the note as S2"), "{reason}");

    // Another note's mark names this row. A large note is named with the rest, and does not take a packet of its own.
    write("recordings/two.txt", "Маяк. ".repeat(8_000).as_bytes());
    marks(&[("gone.txt", "S2"), ("one.txt", "S1")]);
    let shown = packet();
    assert_eq!((&shown["selected_count"], &shown["blocked_sources"][0]["source"]), (&json!(1), &json!("S2")));
    let reason = shown["blocked_sources"][0]["reason"].as_str().unwrap();
    assert!(reason.contains("The Wimm mark of gone.txt names S2"), "{reason}");
    write("recordings/two.txt", "Маяк.".as_bytes());

    // The registry is older than the marks.
    write("docs/me.sources.json", registry(vec![row("S1", "one")]).to_string().as_bytes());
    marks(&[("one.txt", "S1"), ("two.txt", "S2")]);
    assert_eq!(packet()["selected_count"], 2);
    marks(&[("one.txt", "S1"), ("two.txt", "S5")]);
    let shown = packet();
    assert_eq!((&shown["selected_count"], &shown["blocked_sources"][0]["file"]), (&json!(1), &json!("two.txt")));
    marks(&[("one.txt", "S1"), ("gone.txt", "S2")]);
    let reason = packet()["blocked_sources"][0]["reason"].as_str().unwrap().to_string();
    assert!(reason.contains("would be the new row of this note"), "{reason}");
    marks(&[("one.txt", "S7")]);
    write("docs/me.sources.json", registry(vec![row("S1", "one"), row("S2", "two")]).to_string().as_bytes());
    assert_eq!(packet()["selected_count"], 1);

    marks(&[]);
    for name in ["docs/me.md", "secretary/review_queue.md", "secretary/change_log.md"] {
        let before = fs::read(root.join(name)).unwrap_or_default();
        write(name, b"\xff text");
        assert!(refused().contains("is not UTF-8 text"), "{name}");
        write(name, &before);
    }
    let mut broken = registry(vec![row("S1", "one"), row("S2", "two")]);
    broken["batches"] = json!({});
    write("docs/me.sources.json", broken.to_string().as_bytes());
    assert_eq!(refused(), "Registry batches must be an array.");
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
