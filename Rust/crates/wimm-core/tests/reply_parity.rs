//! Writes the invented workspaces of `swift_reply.json` and compares what is made of each reply with what
//! Swift's `SecretaryPacket.resolveEdits` and its section round made, recorded before they were deleted.
//! `reply_differences.json` holds what is made otherwise on purpose: why, and Rust's value of each field that differs.
#![cfg(any(target_os = "macos", target_os = "ios"))]
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use wimm_core::{reply_check, section_round};

#[test]
fn replies_match_swift() {
    let recorded = file("swift_reply.json");
    let expected = file("reply_differences.json");
    let mut expected: BTreeMap<&str, &Value> =
        expected.as_array().unwrap().iter().map(|row| (row["name"].as_str().unwrap(), &row["rust"])).collect();
    let cases = recorded["cases"].as_array().unwrap();
    assert!(cases.len() > 900);
    let mut differences = Vec::new();
    for (index, workspace) in recorded["workspaces"].as_array().unwrap().iter().enumerate() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for folder in ["docs", "recordings", "secretary"] {
            fs::create_dir_all(root.join(folder)).unwrap();
        }
        for (name, text) in workspace.as_object().unwrap() {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text_of(&recorded, text)).unwrap();
        }
        for case in cases.iter().filter(|case| case["workspace"] == index) {
            let (ours, swift) = (ours(&recorded, case, &root), swift(&recorded, case));
            let name = case["name"].as_str().unwrap();
            let mut found = Map::new();
            differing("", &ours, &swift, &mut found);
            let found = Value::Object(found);
            if &found != expected.remove(name).unwrap_or(&json!({})) {
                differences.push(format!("{name}\n  {found}"));
            }
        }
    }
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
    assert!(expected.is_empty(), "no such case, or the same as in Swift: {:?}", expected.keys());
}

fn file(name: &str) -> Value {
    serde_json::from_slice(&fs::read(format!("{}/tests/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap()
}

fn text_of<'a>(recorded: &'a Value, index: &Value) -> &'a str {
    recorded["texts"][index.as_u64().unwrap() as usize].as_str().unwrap()
}

fn packet<'a>(recorded: &'a Value, case: &Value) -> &'a Value {
    &recorded["packets"][case["packet"].as_u64().unwrap() as usize]
}

fn ours(recorded: &Value, case: &Value, root: &Path) -> Value {
    let mut packet = packet(recorded, case).clone();
    packet["input"] = json!(text_of(recorded, &packet["input"]));
    packet["new_sources"] = json!(packet["new_sources"].to_string());
    packet["document"] = json!(root.join("docs/me.md"));
    let packet: Value = serde_json::from_str(&packet.to_string().replace("{root}", root.to_str().unwrap())).unwrap();
    let want = if let Some(reply) = case.get("want_reply") { Some(json!({"reply":reply})) } else { case.get("want_sections").map(|ids| json!({"sections":ids})) };
    let answer = if let Some(want) = want {
        let asked = serde_json::from_value(json!({"packet":packet, "want":want})).unwrap();
        section_round::read(asked).map(|read| read.map_or(json!({"nothing":true}), |read| json!(read)))
    } else {
        let asked = json!({
            "packet":packet, "reply":case["reply"], "completion":case.get("completion"), "status":case.get("status"),
            "lazy_check":case["lazy_check"],
        });
        reply_check::check(serde_json::from_value(asked).unwrap()).map(|check| json!(check))
    };
    let mut answer = answer.map_or_else(|reason| json!({"refused":comparable(&reason)}), |answer| json!({"answer":answer}));
    if case.get("want_reply").or(case.get("want_sections")).is_some() && answer["answer"].get("input").is_some() {
        answer = json!({"asked":answer["answer"]["sections"], "input":parsed(&answer["answer"]["input"]),
                        "continuation":answer["answer"].get("continuation").map(parsed)});
    }
    for prompt in ["completion_prompt", "status_prompt"] {
        if let Some(text) = answer["answer"].get(prompt) {
            answer["answer"][prompt] = parsed(text);
        }
    }
    trim_edits(&mut answer);
    serde_json::from_str(&answer.to_string().replace(root.to_str().unwrap(), "{root}")).unwrap()
}

/// Swift already added some of the blank lines around a paragraph here, and all of them in the document.
fn trim_edits(answer: &mut Value) {
    for edit in answer.pointer_mut("/answer/plan/edits").and_then(Value::as_array_mut).into_iter().flatten() {
        edit["text"] = json!(edit["text"].as_str().unwrap().trim_matches('\n'));
    }
}

/// The recording leaves out what stands elsewhere in it.
fn swift(recorded: &Value, case: &Value) -> Value {
    if let Some(reason) = case.get("refused") {
        return json!({"refused":comparable(reason.as_str().unwrap())});
    }
    // Swift made a report here that blamed every note for it.
    let rejection = case["answer"]["report"]["rejection"].as_str().unwrap_or_default();
    if rejection.contains("workspace changed") || rejection.contains("couldn’t be opened") {
        return json!({"refused":"Packet workspace changed while model was working; nothing applied."});
    }
    let mut answer = case["answer"].clone();
    let packet = packet(recorded, case);
    if answer.get("input").is_some() {
        let text = |key: &str| answer.get(key).map(|index| serde_json::from_str::<Value>(text_of(recorded, index)).unwrap());
        return json!({"asked":answer["asked"], "input":text("input"), "continuation":text("continuation")});
    }
    if answer.get("report").is_none() {
        return json!({"answer":answer});
    }
    for (source, version) in answer["report"]["sources"].as_array_mut().unwrap().iter_mut().zip(packet["sources"].as_array().unwrap()) {
        for key in ["file", "sha256", "text", "analysis"] {
            source[key] = version[key].clone();
        }
    }
    answer["plan"]["summary"] = answer["report"]["summary"].clone();
    for prompt in ["completion_prompt", "status_prompt"] {
        if let Some(index) = answer.get(prompt) {
            answer[prompt] = serde_json::from_str(text_of(recorded, index)).unwrap();
        }
    }
    if answer.get("document_sha256").is_none() {
        answer["document_sha256"] = packet["sha256"]["document"].clone();
    }
    let mut answer = json!({"answer":answer});
    trim_edits(&mut answer);
    answer
}

/// The two languages word a parser's error differently.
fn comparable(reason: &str) -> &str {
    let is_unread = reason.starts_with("Apple: ") || reason.starts_with("A question must be") || reason.starts_with("The reply is not ");
    if is_unread { "unread" } else { reason.split_inclusive("not valid JSON").next().unwrap() }
}

fn parsed(text: &Value) -> Value {
    serde_json::from_str(text.as_str().unwrap()).unwrap()
}

/// Rust's value of each field that differs, by its path.
fn differing(at: &str, ours: &Value, swift: &Value, found: &mut Map<String, Value>) {
    match (ours, swift) {
        (Value::Object(one), Value::Object(other)) => {
            for key in one.keys().chain(other.keys()).collect::<BTreeSet<_>>() {
                match (one.get(key), other.get(key)) {
                    (Some(one), Some(other)) => differing(&format!("{at}.{key}"), one, other, found),
                    (Some(one), None) => drop(found.insert(format!("{at}.{key}"), one.clone())),
                    (None, _) => drop(found.insert(format!("{at}.{key}"), json!("absent"))),
                }
            }
        }
        (Value::Array(one), Value::Array(other)) if one.len() == other.len() => {
            for (index, (one, other)) in one.iter().zip(other).enumerate() {
                differing(&format!("{at}[{index}]"), one, other, found);
            }
        }
        _ if ours != swift => drop(found.insert(at.to_owned(), ours.clone())),
        _ => {}
    }
}
