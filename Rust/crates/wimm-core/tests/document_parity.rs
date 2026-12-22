//! Frozen Swift output of the five document tools. scripts/check-recall.sh also compares the live Swift tools.
//! `document_differences.json` lists every call where Rust answers otherwise, with its exact answer and why.
use serde_json::{json, Value};
use std::fs;
use wimm_core::document::DocumentTools;

/// Every call as `(document, tool, arguments, Swift's answer, Rust's answer)`.
fn answers() -> Vec<(String, String, Value, String, String)> {
    let reference: Value = serde_json::from_str(include_str!("swift_document.json")).unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut answers = Vec::new();
    for (name, document) in reference["documents"].as_object().unwrap() {
        let folder = root.path().join(name);
        fs::create_dir(&folder).unwrap();
        // Error texts contain the file's name: the same one in Swift.
        let path = folder.join("document.md");
        if let Some(body) = document["body"].as_str() {
            fs::write(&path, body).unwrap();
        } else if let Some(bytes) = document["bytes"].as_array() {
            let bytes: Vec<u8> = bytes.iter().map(|byte| byte.as_u64().unwrap() as u8).collect();
            fs::write(&path, bytes).unwrap();
        }
        let path = match document["state"].as_str() {
            Some("unconfigured") => None,
            Some("folder") => {
                fs::create_dir(&path).unwrap();
                Some(path)
            }
            Some("missing") | None => Some(path),
            Some(other) => panic!("unknown state {other}"),
        };
        for call in document["calls"].as_array().unwrap() {
            let tool = call["tool"].as_str().unwrap();
            let actual = DocumentTools::default()
                .call(path.as_deref(), tool, call["arguments"].as_object().unwrap())
                .unwrap_or_else(|error| format!("error: {error}"));
            let expected = match call["error"].as_str() {
                Some(error) => format!("error: {error}"),
                None => call["text"].as_str().unwrap().to_string(),
            };
            answers.push((name.clone(), tool.to_string(), call["arguments"].clone(), expected, actual));
        }
    }
    answers
}

#[test]
fn document_tools_match_swift() {
    let mut known: Vec<Value> = serde_json::from_str(include_str!("document_differences.json")).unwrap();
    let mut problems = Vec::new();
    for (document, tool, arguments, swift, rust) in answers() {
        let place = known
            .iter()
            .position(|row| row["document"] == json!(document) && row["tool"] == json!(tool) && row["arguments"] == arguments);
        match place.map(|place| known.swap_remove(place)) {
            Some(_) if swift == rust => problems.push(format!("{document} {tool} {arguments}: no longer differs")),
            Some(row) if row["rust"] == json!(rust) => {}
            Some(row) => {
                problems.push(format!("{document} {tool} {arguments}\n  Listed: {}\n  Rust:   {rust}", row["rust"]))
            }
            None if swift == rust => {}
            None => problems.push(format!("{document} {tool} {arguments}\n  Swift: {swift}\n  Rust:  {rust}")),
        }
    }
    problems.extend(known.iter().map(|row| format!("listed, but no such call: {row}")));
    assert!(problems.is_empty(), "{} differences\n{}", problems.len(), problems.join("\n\n"));
}
