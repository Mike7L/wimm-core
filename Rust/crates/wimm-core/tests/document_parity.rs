//! Frozen Swift output of `document_open_items`. scripts/check-recall.sh also compares the live Swift tool.
use serde_json::Value;
use std::fs;
use wimm_core::document::DocumentTools;

#[test]
fn open_items_match_swift() {
    let reference: Value = serde_json::from_str(include_str!("swift_document.json")).unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut differences = Vec::new();
    for (name, document) in reference["documents"].as_object().unwrap() {
        let path = root.path().join(format!("{name}.md"));
        fs::write(&path, document["body"].as_str().unwrap()).unwrap();
        for call in document["calls"].as_array().unwrap() {
            let arguments = call["arguments"].as_object().unwrap();
            let actual = DocumentTools::default()
                .call(Some(&path), "document_open_items", arguments)
                .unwrap_or_else(|error| format!("error: {error}"));
            let expected = call["text"].as_str().unwrap();
            if actual != expected {
                differences.push(format!(
                    "{name} {}\n  Swift: {expected}\n  Rust:  {actual}",
                    Value::Object(arguments.clone())
                ));
            }
        }
    }
    assert!(differences.is_empty(), "{}", differences.join("\n\n"));
}
