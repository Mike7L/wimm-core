//! Reads the invented registries of `swift_registry.json` and compares with what Swift's
//! `SecretaryContext.registry` answered, recorded at commit edc313c before it was deleted.
use serde_json::{json, Value};
use std::fs;
use wimm_core::registry::{path, view};

/// The one text that differs: Swift gave the system's words for a file that is not JSON.
const NOT_JSON: &str = "registry: not valid JSON (";

#[test]
fn registry_views_match_swift() {
    let file = format!("{}/tests/swift_registry.json", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<Value> = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert!(cases.len() > 130);
    let dir = tempfile::tempdir().unwrap();
    let document = dir.path().join("me.md");
    for case in cases {
        let name = case["name"].as_str().unwrap();
        fs::write(path(&document), case["registry"].as_str().unwrap()).unwrap();
        let asked = json!({"document":document, "references":case["references"], "query":case["query"],
                           "limit":case["limit"], "offset":case["offset"]});
        let answer = view(&serde_json::from_value(asked).unwrap());
        match name {
            // Swift's parser lets a comma end a list. This one refuses the file, as JSON does.
            "trailing comma" => assert!(answer.unwrap_err().starts_with(NOT_JSON)),
            // Swift takes the first of two equal keys, this one the last.
            "same key twice in a row" => assert!(answer.is_ok() && case["refused"].is_string()),
            _ => match (answer, case["text"].as_str(), case["refused"].as_str()) {
                (Ok(answer), Some(wanted), None) => assert_eq!(parsed(&answer), parsed(wanted), "{name}"),
                (Err(answer), None, Some(wanted)) if wanted.starts_with(NOT_JSON) => assert!(answer.starts_with(NOT_JSON), "{name}: {answer}"),
                (Err(answer), None, Some(wanted)) => assert_eq!(answer, wanted, "{name}"),
                (answer, ..) => panic!("{name}: {answer:?}, Swift: {} {}", case["text"], case["refused"]),
            },
        }
    }
}

fn parsed(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}
