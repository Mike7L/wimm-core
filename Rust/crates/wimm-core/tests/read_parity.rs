//! Writes the invented workspaces of `swift_read.json` and compares each read inside a session with the
//! one Swift's `SecretaryPacket.addressedRead` made, recorded before it was deleted.
#![cfg(any(target_os = "macos", target_os = "ios"))]
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::Path;
use std::time::{Duration, UNIX_EPOCH};
use wimm_core::prepare::Refusal;
use wimm_core::session_read::{document, source, SourceAnswer};
use wimm_core::Store;

#[test]
fn reads_match_swift() {
    let file = format!("{}/tests/swift_read.json", env!("CARGO_MANIFEST_DIR"));
    let recorded: Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    let cases = recorded["cases"].as_array().unwrap();
    assert!(cases.len() > 200);
    let mut differences = Vec::new();
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        lay_out(&recorded, &recorded["workspaces"][case["workspace"].as_u64().unwrap() as usize], &root);
        let mut ours = read(case, &root);
        let mut swift: Value = ["answer", "refused"]
            .iter()
            .filter_map(|key| Some((key.to_string(), case.get(*key)?.clone())))
            .collect::<serde_json::Map<_, _>>()
            .into();
        for answer in [&mut ours, &mut swift] {
            if let Some(text) = answer["answer"]["text"].as_str() {
                // A link has no date but the moment it was made. A recording without a transcript is not silent.
                let is_link = name.starts_with("a link");
                let lines: Vec<&str> = text.split('\n').filter(|line| !(is_link && line.starts_with("date: "))).collect();
                answer["answer"]["text"] = json!(lines.join("\n").replace("speech: failed\n\n(no transcript yet)", "speech: failed\n\n(no text)"));
            }
            // The document search cuts a word at a stress mark. All 200 letters count as 200 here too.
            if name == "200 marked letters" {
                answer["answer"]["reply"]["read_results"][0]["report"][0]["unmatchedTerms"] = Value::Null;
            }
            // The two languages word a parser's error differently.
            if let Some(reason) = answer["refused"].as_str().and_then(|reason| reason.split_once("not valid JSON")) {
                let reason = reason.0.to_string();
                answer["refused"] = json!(reason);
            }
        }
        // The document search finds a part of a joined picture, Swift only a whole character.
        if ours != swift && name != "search «👩»" {
            let short = |value: &Value| value.to_string().chars().take(900).collect::<String>();
            differences.push(format!("{name}\n  Rust:  {}\n  Swift: {}", short(&ours), short(&swift)));
        }
    }
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
}

fn lay_out(recorded: &Value, workspace: &Value, root: &Path) {
    for folder in ["recordings", "docs", "AgentState", "secretary/runs"] {
        fs::create_dir_all(root.join(folder)).unwrap();
    }
    for (name, file) in workspace["files"].as_object().unwrap() {
        let file = &recorded["files"][file.as_u64().unwrap() as usize];
        let path = root.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let text = file["text"].as_str().map(|text| text.replace("{root}", root.to_str().unwrap()).into_bytes());
        fs::write(&path, text.unwrap_or_else(|| serde_json::from_value(file["bytes"].clone()).unwrap())).unwrap();
        let changed = UNIX_EPOCH + Duration::from_millis(file["ms"].as_u64().unwrap());
        fs::File::options().write(true).open(&path).unwrap().set_modified(changed).unwrap();
    }
    for (name, target) in workspace["links"].as_object().unwrap() {
        let target = target.as_str().unwrap().replace("{root}", root.to_str().unwrap());
        std::os::unix::fs::symlink(target, root.join(name)).unwrap();
    }
}

fn read(case: &Value, root: &Path) -> Value {
    let me = root.join("docs/me.md");
    let sha256 = |path: &Path| Sha256::digest(fs::read(path).unwrap()).iter().map(|byte| format!("{byte:02x}")).collect::<String>();
    let mut asked = case.get("document").or(case.get("source")).unwrap().clone();
    let fields = asked.as_object_mut().unwrap();
    let sources = fields.remove("sources");
    fields.insert("session".into(), json!({
        "document":me, "document_sha256":sha256(&me), "registry_sha256":sha256(&me.with_extension("sources.json")), "sources":sources,
    }));
    let answer = if case.get("document").is_some() {
        // An operation that does not exist and an offset below zero do not get as far as the core.
        let Ok(asked) = serde_json::from_value(asked) else { return json!({"refused":"Invalid addressed read requests."}) };
        document(&asked).map(|read| json!({"reply":parsed(&read.reply), "added":read.added, "bytes":read.added_bytes}))
    } else {
        fields.entry("again").or_insert(Value::Null);
        let asked = asked.to_string().replace("{root}", root.to_str().unwrap());
        match source(&Store::at(root), &serde_json::from_str(&asked).unwrap()) {
            Ok(SourceAnswer::Read { text, receipt }) => Ok(json!({"text":text, "receipt":receipt})),
            Ok(SourceAnswer::Not(reply)) => Ok(json!({"reply":parsed(&reply)})),
            Err(Refusal::Because(reason)) => Err(reason),
            Err(other) => Err(format!("{other:?}")),
        }
    };
    let answer = answer.map_or_else(|reason| json!({"refused":reason}), |answer| json!({"answer":answer}));
    // The folder's name in the recording differs in case from the one the core uses.
    parsed(&answer.to_string().replace(root.to_str().unwrap(), "{root}").replace("/Recordings/", "/recordings/"))
}

fn parsed(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}
