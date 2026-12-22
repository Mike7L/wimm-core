//! Frozen Swift output. scripts/check-recall.sh also compares the live Swift reader.
use chrono::{DateTime, Local, TimeZone};
use serde_json::{json, Value};
use std::fs;
use std::time::{Duration, UNIX_EPOCH};
use wimm_core::{recall, sidecar, store, Library, Store};

// Wimm filenames carry local wall time. The legacy iPhone filename is UTC.
fn local_date(seconds: i64) -> DateTime<Local> {
    Local
        .from_local_datetime(&DateTime::from_timestamp(seconds, 0).unwrap().naive_utc())
        .single()
        .unwrap()
}

fn compare(mirror: bool) -> anyhow::Result<()> {
    let reference: Value = serde_json::from_str(include_str!("swift.json"))?;
    let root = tempfile::tempdir()?;
    let store = Store::at(root.path());
    store.ensure_dirs()?;
    for (name, fixture) in reference["files"].as_object().unwrap() {
        let path = store.recordings_dir().join(name);
        let stamp = UNIX_EPOCH + Duration::from_secs(fixture["mtime"].as_u64().unwrap());
        if !mirror
            || matches!(
                path.extension().unwrap().to_str(),
                Some("txt" | "md" | "markdown")
            )
        {
            // Bytes that are not UTF-8 come as numbers.
            let body = match &fixture["body"] {
                Value::String(text) => text.as_bytes().to_vec(),
                bytes => serde_json::from_value(bytes.clone())?,
            };
            fs::write(&path, body)?;
            fs::File::options()
                .write(true)
                .open(&path)?
                .set_modified(stamp)?;
        }
        // A companion file has no sidecar of its own.
        let Some(metadata) = fixture["metadata"].as_object() else {
            continue;
        };
        let meta = store::sidecar_path(&path);
        sidecar::upsert(&meta, metadata.clone())?;
        fs::File::options()
            .write(true)
            .open(meta)?
            .set_modified(stamp)?;
    }
    let mut library = Library::new(store);
    let notes = library.refresh()?;
    let expected = reference["notes"].as_object().unwrap();
    let mut names: Vec<_> = notes.iter().map(|n| &n.file_name).collect();
    names.sort();
    let mut keys: Vec<_> = expected.keys().collect();
    keys.sort();
    assert_eq!(names, keys, "library filenames");
    for n in notes {
        let date = if n.file_name.starts_with("recording_") {
            n.date.timestamp()
        } else {
            n.date.naive_local().and_utc().timestamp()
        };
        let mut wanted = expected[&n.file_name].clone();
        // Reviewed difference in ADR 001: Swift puts a placeholder where a
        // recording, picture or document has no text, Rust leaves it empty.
        let no_speech = wanted["kind"] == "audio" && wanted["speech"] != "speech";
        if no_speech || (wanted["kind"] != "text" && wanted["text"] == "No text recognized") {
            wanted["text"] = json!("");
        }
        // Swift writes whole seconds without a fraction.
        wanted["duration"] = json!(wanted["duration"].as_f64());
        let actual = json!({"id":n.id, "date":date, "kind":n.kind.as_str(), "text":n.text,
                            "title":n.title, "summary":n.summary, "duration":n.duration, "speech":n.speech});
        for (field, value) in actual.as_object().unwrap() {
            assert_eq!(value, &wanted[field], "{} {field}", n.file_name);
        }
    }
    let order: Vec<_> = notes.iter().map(|n| &n.id).collect();
    assert_eq!(json!(order), reference["order"], "listing order");
    let mut failures = vec![];
    for item in reference["search"].as_array().unwrap() {
        let q = &item["case"];
        let name = q["name"].as_str().unwrap();
        let window = recall::Window {
            since: q["since"].as_i64().map(local_date),
            until: q["until"].as_i64().map(local_date),
            ..Default::default()
        };
        let page = recall::search(notes, q["query"].as_str().unwrap(), &window, 0, 10);
        let ids = json!(page
            .items
            .iter()
            .map(|hit| &hit.note.id)
            .collect::<Vec<_>>());
        let wanted = match name {
            // Reviewed differences in ADR 001. Both spellings return both notes.
            "yo" | "ye" => json!([
                expected["Wimm_2026-12-14_00-00-00_BBBBBBBB.aac"]["id"],
                expected["Wimm_2026-12-13_23-59-59_AAAAAAAA.md"]["id"]
            ]),
            "empty" => json!([]),
            _ => item["ids"].clone(),
        };
        if ids != wanted {
            failures.push(format!("{name}.ids expected {wanted}, got {ids}"));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    Ok(())
}

#[test]
fn full_library() -> anyhow::Result<()> {
    compare(false)
}
#[test]
fn windows_mirror() -> anyhow::Result<()> {
    compare(true)
}
