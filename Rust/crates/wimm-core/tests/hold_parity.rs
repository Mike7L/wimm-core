//! Repeats the hold commands of `swift_hold.json` on its invented registries and compares every file
//! with what Swift's `SecretaryUserHold` left, recorded at commit 1509750 before it was deleted.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset};
use serde_json::{json, Value};
use std::fs;
use std::time::{Duration, UNIX_EPOCH};
use wimm_core::{holds, registry, Store};

/// Rows that mean the same and are spelled otherwise: how numbers are written, and the order of
/// keys that no registry has.
const SPELLED_OTHERWISE: [&str; 10] = [
    "order of keys", "value -0", "value 0.1", "value 1.0", "value 1.7976931348623157e308", "value 100000000000000000000",
    "value 1E-7", "value 1e3", "value 3.141592653589793", "value 5e-324",
];

/// The system's words in Swift for a run without a backup.
const NO_BACKUP: &str = "The file “registry-before-hold.json” couldn’t be opened because there is no such file.";

#[test]
fn holds_match_swift() {
    let file = format!("{}/tests/swift_hold.json", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<Value> = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert!(cases.len() > 130);
    let mut differences = Vec::new();
    for case in &cases {
        let dir = tempfile::tempdir().unwrap();
        for folder in ["recordings", "AgentState", "secretary", "docs"] {
            fs::create_dir(dir.path().join(folder)).unwrap();
        }
        let document = dir.path().join("docs/me.md");
        let (rows, marks) = (registry::path(&document), dir.path().join("AgentState/marks.json"));
        fs::write(&rows, case["registry"].as_str().unwrap()).unwrap();
        if let Some(text) = case["marks"].as_str() {
            fs::write(&marks, text).unwrap();
        }
        for (name, ms) in case["changed"].as_object().unwrap() {
            let note = fs::File::create(dir.path().join("recordings").join(name)).unwrap();
            note.set_modified(UNIX_EPOCH + Duration::from_millis(ms.as_f64().unwrap() as u64)).unwrap();
        }
        for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            let wanted = step["registry"].as_str().unwrap();
            if step["action"] == "edit" {
                fs::write(&rows, wanted).unwrap();
                continue;
            }
            let mut differs = |what: &str, ours: &dyn std::fmt::Debug, swift: &dyn std::fmt::Debug| {
                differences.push(format!("{} / {index} {}: {what}\n  Rust:  {ours:?}\n  Swift: {swift:?}", case["name"], step["action"]));
            };
            let asked = json!({"document":document, "action":step["action"], "files":step["files"], "reason":step["reason"],
                               "run":step["run"], "apply":step["apply"], "utc_offset":step["offset"]});
            let zone = FixedOffset::east_opt(step["offset"].as_i64().unwrap() as i32).unwrap();
            let now = DateTime::from_timestamp_millis(step["now"].as_f64().unwrap() as i64).unwrap().with_timezone(&zone);
            // The four letters that make a run's name one of a kind.
            let tag = step["report"]["runID"].as_str().map_or("0000", |run| &run[16..20]);
            let report = holds::run(&Store::at(dir.path()), &serde_json::from_value(asked).unwrap(), now, tag);
            match (report, step["error"].as_str()) {
                (Ok(report), None) => {
                    let mut ours = json!({"runID":report.run, "applied":report.applied, "held":report.held, "alreadyHeld":report.already,
                                          "notInRegistry":report.missing, "ambiguous":report.ambiguous});
                    if let Some(backup) = &report.backup {
                        ours["registryBackup"] = json!(backup);
                        let audit = parsed(&fs::read_to_string(dir.path().join(backup)).unwrap());
                        if audit != parsed(step["audit"].as_str().unwrap_or("null")) {
                            differs("audit", &audit.to_string(), &step["audit"]);
                        }
                    }
                    if ours != step["report"] {
                        differs("report", &ours.to_string(), &step["report"].to_string());
                    }
                }
                (Err(ours), Some(swift)) if ours == swift || (swift == NO_BACKUP && ours.starts_with("No hold backup in ")) => {}
                (ours, swift) => differs("outcome", &ours, &swift),
            }
            let ours = fs::read_to_string(&rows).unwrap();
            let same = parsed(&ours) == parsed(wanted);
            if ours != wanted && !(same && SPELLED_OTHERWISE.contains(&case["name"].as_str().unwrap())) {
                let at = ours.lines().zip(wanted.lines()).find(|(ours, wanted)| ours != wanted);
                differs(if same { "registry's text" } else { "registry" }, &at.map(|at| at.0), &at.map(|at| at.1));
            }
            // The next step starts from the same file.
            fs::write(&rows, wanted).unwrap();
            let ours = fs::read_to_string(&marks).ok();
            if ours.as_deref().map(parsed) != step["marks"].as_str().map(parsed) {
                differs("marks", &ours, &step["marks"]);
            }
            assert!(!dir.path().join("secretary/runs/.lock").exists());
        }
    }
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
}

/// A file that is not JSON is compared as it is. `1.0` and `1` are one number.
fn parsed(text: &str) -> Value {
    fn plain(value: &mut Value) {
        match value {
            Value::Number(number) => {
                let whole = number.as_f64().filter(|value| number.is_f64() && value.fract() == 0.0 && value.abs() < 9e15);
                if let Some(whole) = whole {
                    *value = json!(whole as i64);
                }
            }
            Value::Array(items) => items.iter_mut().for_each(plain),
            Value::Object(fields) => fields.values_mut().for_each(plain),
            _ => {}
        }
    }
    let mut value = serde_json::from_str(text).unwrap_or_else(|_| json!(text));
    plain(&mut value);
    value
}
