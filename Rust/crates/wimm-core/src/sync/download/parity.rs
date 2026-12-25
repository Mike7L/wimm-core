//! What Swift's engine made of a record that it met, recorded once in `tests/swift_sync_install.json`: the library before
//! and after, the ledger, the history. The same is demanded of this module; `demand` says how a difference is allowed.

use std::fs::{File, FileTimes};
use std::os::darwin::fs::FileTimesExt;
use std::time::SystemTime;
use std::{env, iter};

use super::super::from_millis;
use super::*;
use crate::identity::iso8601;
use crate::sidecar::same_value;

/// A folder for the rows that differ: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_SYNC_FILES_OUT";
const TAG: &str = "cloud-2";

/// The one place where `rows` (name, Rust's, Swift's) are compared. A difference is allowed only when
/// `tests/sync_files_differences.json` gives the reason and holds Rust's exact result.
pub(in crate::sync) fn demand(section: &str, rows: Vec<(String, Value, Value)>) {
    let listed: Value = serde_json::from_str(include_str!("../../../tests/sync_files_differences.json")).unwrap();
    let mut allowed = HashMap::new();
    for difference in listed[section].as_array().unwrap() {
        assert!(difference["reason"].as_str().is_some_and(|reason| !reason.is_empty()));
        for (name, result) in difference["rows"].as_object().unwrap() {
            assert!(allowed.insert(name.clone(), result).is_none(), "listed twice: {name}");
        }
    }
    let (count, mut unlisted) = (rows.len(), Object::new());
    for (name, ours, theirs) in rows {
        let is_same = same_value(&ours, &theirs);
        match allowed.remove(&name) {
            Some(listed) => assert!(!is_same && same_value(listed, &ours), "{name}: listed otherwise: {ours}"),
            None if is_same => {}
            None => assert!(unlisted.insert(name.clone(), json!({"rust":ours, "swift":theirs})).is_none(), "two rows: {name}"),
        }
    }
    assert!(allowed.is_empty(), "no such rows: {:?}", allowed.keys());
    if let Ok(folder) = env::var(OUT) {
        fs::write(Path::new(&folder).join(format!("{section}.json")), serde_json::to_string_pretty(&unlisted).unwrap()).unwrap();
    }
    assert!(unlisted.is_empty(), "{} of {count} {section} differ: {:?}", unlisted.len(), unlisted.keys().collect::<Vec<_>>());
    println!("{count} {section} compared");
}

fn decoded(base64: &str) -> Vec<u8> {
    let digit = |byte: u8| b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".iter().position(|one| *one == byte);
    let digits: Vec<u32> = base64.bytes().filter_map(digit).map(|digit| digit as u32).collect();
    let bytes = digits.chunks(4).flat_map(|four| {
        let bits = four.iter().chain(iter::repeat(&0)).take(4).fold(0, |bits, digit| bits << 6 | digit);
        bits.to_be_bytes()[1..four.len()].to_vec()
    });
    bytes.collect()
}

pub(in crate::sync) fn time(seconds: &Value) -> Option<Time> {
    seconds.as_f64().map(|seconds| from_millis((seconds * 1000.0).round() as i64))
}

/// The invented times are all before the recording and far from this run.
pub(in crate::sync) fn moment(time: Time) -> Value {
    if (Utc::now() - time).abs() < TimeDelta::hours(1) {
        return json!("<now>");
    }
    json!(time.timestamp() as f64 + f64::from(time.timestamp_subsec_nanos()) / 1e9)
}

fn without_clock(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let clean = map.into_iter().map(|(key, value)| {
                let is_time = matches!(key.as_str(), "replacedAt" | "syncUpdatedAt" | "restoredAt" | "savedAt");
                let time = value.as_str().filter(|_| is_time).and_then(|text| DateTime::parse_from_rfc3339(text).ok());
                let is_now = time.is_some_and(|time| moment(time.to_utc()) == "<now>");
                (key, if is_now { json!("<now>") } else { without_clock(value) })
            });
            Value::Object(clean.collect())
        }
        Value::Array(list) => list.into_iter().map(without_clock).collect(),
        value => value,
    }
}

/// Every content that is no JSON is a text here, which reads better in a list of differences.
fn readable(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let shown = map.iter().map(|(key, value)| match (key.as_str(), value) {
                ("base64", Value::String(text)) => ("text".into(), json!(String::from_utf8(decoded(text)).unwrap())),
                _ => (key.clone(), readable(value)),
            });
            Value::Object(shown.collect())
        }
        Value::Array(list) => list.iter().map(readable).collect(),
        value => value.clone(),
    }
}

/// Makes the files that a row begins with.
pub(in crate::sync) fn put_files(store: &Store, folder: &Value) {
    for (name, file) in folder.as_object().unwrap() {
        let path = store.recordings_dir().join(name);
        let content = file["base64"].as_str().map_or_else(|| file["json"].to_string().into_bytes(), decoded);
        fs::write(&path, content).unwrap();
        let date = |key: &str| time(&file[key]).map(SystemTime::from);
        let modified = date("modifiedAt").unwrap();
        let dates = FileTimes::new().set_modified(modified).set_created(date("createdAt").unwrap_or(modified));
        File::options().write(true).open(&path).unwrap().set_times(dates).unwrap();
    }
}

/// Every file of `Recordings`, hidden ones too: nothing half done may stay there.
fn files_of(store: &Store) -> Value {
    let mut files = Object::new();
    for entry in fs::read_dir(store.recordings_dir()).unwrap() {
        let (path, name) = entry.map(|entry| (entry.path(), entry.file_name().into_string().unwrap())).unwrap();
        let (bytes, about) = (fs::read(&path).unwrap(), fs::metadata(&path).unwrap());
        let mut file = json!({"modifiedAt":moment(about.modified().unwrap().into())});
        let is_sidecar = name.ends_with(".meta.json") || name.ends_with(".metadata.json");
        match serde_json::from_slice(&bytes) {
            Ok(content) if is_sidecar => file["json"] = without_clock(content),
            _ => {
                file["text"] = json!(String::from_utf8(bytes).unwrap());
                file["createdAt"] = moment(about.created().unwrap().into());
            }
        }
        files.insert(name, file);
    }
    files.into()
}

fn history_of(store: &Store) -> Value {
    let mut files = Object::new();
    for entry in fs::read_dir(store.base_dir().join("NoteHistory")).into_iter().flatten().map(Result::unwrap) {
        let name = entry.file_name().into_string().unwrap();
        if name == ".history.lock" {
            continue;
        }
        let bytes = fs::read(entry.path()).unwrap();
        let versions = serde_json::from_slice::<Vec<Object>>(&bytes);
        // Set aside, with eight random characters at the end.
        let name = name.split_once(".unreadable-").map_or(name.clone(), |(name, _)| format!("{name}.unreadable-<id>"));
        let shown = versions.map(|versions| {
            let clean = versions.into_iter().map(|version| {
                let mut version = without_clock(version.into());
                if version["savedAt"] == "<now>" {
                    version["id"] = json!("<id>");
                }
                version
            });
            clean.collect()
        });
        files.insert(name, shown.unwrap_or_else(|_| json!({"text":String::from_utf8(bytes).unwrap()})));
    }
    files.into()
}

fn put_history(store: &Store, row: &Value) {
    let folder = store.base_dir().join("NoteHistory");
    if row["isHistoryBlocked"] == true {
        return fs::write(folder, "x").unwrap();
    }
    for (name, content) in row["historyBefore"].as_object().unwrap() {
        fs::create_dir_all(&folder).unwrap();
        let bytes = content["base64"].as_str().map_or_else(|| content.to_string().into_bytes(), decoded);
        fs::write(folder.join(name), bytes).unwrap();
    }
}

fn put_entry(store: &Store, entry: &Value) {
    let Some(entry) = entry.as_object() else { return };
    let mut entry = entry.clone();
    for key in ["updatedAt", "localModifiedAt"] {
        if let Some(date) = entry.get(key).and_then(time) {
            entry.insert(key.into(), json!(iso8601(date)));
        }
    }
    fs::create_dir_all(store.base_dir().join("sync")).unwrap();
    let state = json!({"entries":{entry["syncId"].as_str().unwrap():entry}});
    fs::write(store.base_dir().join("sync/state.json"), state.to_string()).unwrap();
}

fn entry_of(store: &Store, id: &str) -> Value {
    let entry = Ledger::with(store, |ledger| Ok(ledger.entry(id).cloned())).unwrap();
    let Some(entry) = entry else { return Value::Null };
    let mut shown = json!(entry);
    shown["updatedAt"] = moment(entry.updated_at);
    if let Some(version) = entry.local_modified_at {
        shown["localModifiedAt"] = moment(version);
    }
    shown
}

/// As it stands in `manifestJSON`.
pub(in crate::sync) fn manifest_of(recorded: &Value) -> Manifest {
    let mut manifest = recorded.clone();
    let date = |value: &mut Value| *value = json!(iso8601(time(value).unwrap()));
    date(&mut manifest["createdAt"]);
    date(&mut manifest["updatedAt"]);
    manifest["files"].as_array_mut().unwrap().iter_mut().for_each(|file| date(&mut file["modifiedAt"]));
    serde_json::from_value(manifest).unwrap()
}

/// The record as CloudKit holds it.
struct Cloud<'a> {
    summary: Summary,
    head: Head,
    files: &'a [Value],
    /// Where the files are handed over.
    folder: PathBuf,
}

impl Cloud<'_> {
    fn new<'a>(remote: &'a Value, folder: PathBuf) -> Cloud<'a> {
        let manifest = manifest_of(&remote["manifest"]);
        let updated_at = time(&remote["updatedAt"]).unwrap().timestamp_millis();
        let summary = Summary { id: manifest.sync_id.clone(), updated_at, is_deleted: false, tag: Some(TAG.into()) };
        let assets = manifest.files.iter().map(|file| Some(file.relative_path.clone())).collect();
        let head = Head { summary: summary.clone(), manifest: Some(json!(manifest).to_string()), assets };
        Cloud { summary, head, files: remote["files"].as_array().unwrap(), folder }
    }

    /// Of the numbers asked for, the files that there are.
    fn fetched(&self, asked: &Value) -> Vec<Asset> {
        let manifest = self.head.manifest().unwrap();
        let asset = |index: usize| {
            let file = &manifest.files[index];
            let bytes = decoded(self.files.iter().find(|one| one["fileName"] == *file.file_name)?["base64"].as_str()?);
            let path = self.folder.join(index.to_string());
            fs::write(&path, bytes).unwrap();
            let role = json!(file.role).as_str().map(String::from);
            Some(Asset { index, path, role, name: Some(file.file_name.clone()), relative: Some(file.relative_path.clone()) })
        };
        asked.as_array().unwrap().iter().filter_map(|index| asset(index.as_u64().unwrap() as usize)).collect()
    }
}

/// One record through the steps that Swift goes through. Returns whether something changed here.
fn taken_in(store: &Store, cloud: &Cloud, summary: &Summary, fetches: &mut Vec<Value>) -> Result<bool, String> {
    let mut answer = receive(store, summary, Utc::now())?;
    if answer["fetch_head"] == true {
        answer = files(store, summary, &cloud.head)?;
    }
    while !answer["fetch"].is_null() {
        let assets = cloud.fetched(&answer["fetch"]);
        fetches.push(assets.iter().map(|asset| asset.name.clone()).collect());
        answer = arrived(store, answer["receipt"].as_str().unwrap(), &assets, Some(TAG), Utc::now())?;
    }
    Ok(answer["done"]["changed"].as_bool().unwrap())
}

fn both(row: &Value) -> (Value, Value) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap().join("library"));
    store.ensure_dirs().unwrap();
    put_files(&store, &row["before"]);
    put_history(&store, row);
    put_entry(&store, &row["entryBefore"]);
    let folder = dir.path().join("cloud");
    fs::create_dir(&folder).unwrap();
    let cloud = Cloud::new(&row["remote"], folder);
    let id = &cloud.summary.id;

    let started = Utc::now();
    let asked = window(&store, true, false, started).unwrap();
    assert!(asked["since"].is_null());
    let listed = unseen(&store, vec![cloud.summary.clone()], started).unwrap();
    let listed: Vec<Summary> = serde_json::from_value(listed["notes"].clone()).unwrap();
    let (mut fetches, mut is_changed, mut has_failed) = (Vec::new(), false, false);
    for summary in &listed {
        match taken_in(&store, &cloud, summary, &mut fetches) {
            Ok(changed) => is_changed |= changed,
            Err(text) => {
                has_failed = true;
                let error = CloudError { code: None, retry_after: None, text };
                assert_eq!(failed(&store, Some(id), &error, Utc::now()).unwrap()["stops"], false);
            }
        }
    }
    let ours = json!({
        "after":files_of(&store), "history":history_of(&store), "entryAfter":entry_of(&store, id), "changed":is_changed,
        "failed":has_failed, "fetches":fetches,
    });
    let theirs = ["after", "history", "entryAfter", "changed", "failed", "fetches"].map(|key| (key.to_string(), readable(&row[key])));
    (ours, Value::Object(theirs.into_iter().collect()))
}

#[test]
fn a_download_leaves_what_swift_left() {
    assert_eq!(decoded("0LfQstGD0Lo="), "звук".as_bytes());
    assert_eq!(decoded("eA=="), b"x");
    let recorded: Value = serde_json::from_str(include_str!("../../../tests/swift_sync_install.json")).unwrap();
    let rows = recorded["installs"].as_array().unwrap();
    assert_eq!(rows.len(), 65);
    let compared = rows.iter().map(|row| {
        let (ours, theirs) = both(row);
        (row["name"].as_str().unwrap().to_string(), ours, theirs)
    });
    demand("installs", compared.collect());
}
