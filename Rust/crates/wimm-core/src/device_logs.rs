//! The iPhone's event logs travel to the Mac for analysis: the phone sends its last days of
//! `logs/events/events_*.jsonl`, the Mac keeps copies in `logs/devices/<device>/`. The logs are masked where they are
//! written. Swift makes the CloudKit calls, and asks for nothing here to be sent while private mode is on.
//!
//! The records are of the notes' own type under fixed names, since the schema in production takes no new types. They
//! never carry `updatedAt`, by which the notes are listed, so the sync of notes never sees them:
//! `wimm-logs-devices` lists the devices, `wimm-logs-index-<device>` what a device has in iCloud, and
//! `wimm-logs-file-<device>-<name>` holds one compressed file.
//!
//! A plan is asked for with the records it needs: while the answer is `{"fetch":[names]}`, Swift fetches the
//! `manifestJSON` of those records and asks again with all that it has.
use std::collections::{BTreeMap, HashMap};
use std::ffi::CStr;
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use chrono::{Days, Local, NaiveDate, TimeDelta};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use unicode_properties::{GeneralCategoryGroup, UnicodeGeneralCategory};

use crate::archive::{deflated, inflated};
use crate::receipts::digest;
use crate::registry_edit::pretty;
use crate::sidecar::write_atomically;
use crate::sync::{known_device_id, whole_seconds, Time};
use crate::Store;

/// Today's file and those of the days before it.
const DAYS_SENT: u64 = 3;
/// Older files leave iCloud.
const DAYS_KEPT: u64 = 14;
const MINUTES_APART: i64 = 30;
/// More than a day's log ever holds: a damaged one must not fill the memory.
const MOST: usize = 512_000_000;

const DEVICES: &str = "wimm-logs-devices";
const KIND: &str = "deviceLogIndex";

fn index_record(device: &str) -> String {
    format!("wimm-logs-index-{device}")
}

fn file_record(device: &str, name: &str) -> String {
    format!("wimm-logs-file-{device}-{name}")
}

/// A file in iCloud.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Sent {
    name: String,
    /// Of the file as it was before it was compressed, like `byte_count`.
    sha256: String,
    byte_count: u64,
    #[serde(with = "whole_seconds")]
    uploaded_at: Time,
}

/// What one device has in iCloud. It is the `manifestJSON` of the device's index, and on the device itself
/// `sync/device_logs_published.json`. Older builds read it: its shape is fixed.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Index {
    kind: String,
    version: i64,
    #[serde(rename = "deviceID")]
    device_id: String,
    /// The model and a short id, `iPhone17,1-3F2A9C1B`: the name of the folder on the Mac.
    #[serde(rename = "deviceLabel")]
    device_label: String,
    files: Vec<Sent>,
}

impl Index {
    fn parse(text: &str) -> Option<Index> {
        serde_json::from_str(text).ok().filter(|index: &Index| index.kind == KIND)
    }

    fn file(store: &Store) -> PathBuf {
        store.base_dir().join("sync/device_logs_published.json")
    }

    /// What this device last sent. Without it, iCloud is asked.
    fn published(store: &Store) -> Option<Index> {
        fs::read(Index::file(store)).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())
    }

    fn text(&self) -> String {
        pretty(&json!(self), 0)
    }
}

/// What a plan is made from.
#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    /// Now, however short ago the last run was.
    force: bool,
    /// `manifestJSON` by the record's name, of those fetched for this plan; `null` when there is no such record.
    records: HashMap<String, Option<String>>,
}

// MARK: - The iPhone

/// `{"files":[Record + "name","sha256","bytes"],"delete":[record names],"index":Record,"register":bool,"receipt":text}`,
/// `{"fetch":[…]}` or `{"nothing":true}`. Swift saves the files, deletes, saves the index, and adds this device to the
/// list of devices if told to (`register`), in this order; then it calls `uploaded`, also when a step failed. A record
/// is saved over the one that is there: only this device writes these.
pub(crate) fn upload_plan(store: &Store, asked: &Asked, now: Time) -> Result<Value, String> {
    let published = Index::published(store);
    let last = published.as_ref().and_then(|index| index.files.iter().map(|file| file.uploaded_at).max());
    if asked.records.is_empty() && !starts(store, "upload", last, asked.force, now) {
        return Ok(json!({"nothing":true}));
    }
    let device = device_id(store)?;
    let is_new = published.is_none();
    let mut index = published.unwrap_or_else(|| Index {
        kind: KIND.into(), version: 1, device_label: label(&device), device_id: device.clone(), files: Vec::new(),
    });
    if index.files.is_empty() {
        // The first run on this device, or its own record was lost.
        let Some(known) = asked.records.get(&index_record(&device)) else {
            return Ok(json!({"fetch":[index_record(&device)]}));
        };
        index = known.as_deref().and_then(Index::parse).unwrap_or(index);
    }

    let today = now.with_timezone(&Local).date_naive();
    let since = |days: u64| today.checked_sub_days(Days::new(days - 1)).unwrap_or(today);
    let mut packed = Vec::new();
    let files = pack(store, &device, &mut index, since(DAYS_SENT), now, &mut packed).inspect_err(|_| discard(&packed))?;
    let is_kept = |file: &Sent| day(&file.name).is_some_and(|day| day >= since(DAYS_KEPT));
    let expired: Vec<String> = index.files.iter().filter(|file| !is_kept(file)).map(|file| file_record(&device, &file.name)).collect();
    index.files.retain(is_kept);
    if files.is_empty() && expired.is_empty() && !is_new {
        return Ok(json!({"nothing":true}));
    }
    index.files.sort_by(|one, other| one.name.cmp(&other.name));
    let record = record(&index_record(&device), &device, &index.text(), now);
    let receipt = json!(Receipt { index, packed }).to_string();
    Ok(json!({"files":files, "delete":expired, "index":record, "register":is_new, "receipt":receipt}))
}

/// The files that changed since they were sent, each compressed in a temporary file, and `index` with them in it.
fn pack(store: &Store, device: &str, index: &mut Index, since: NaiveDate, now: Time, packed: &mut Vec<PathBuf>) -> Result<Vec<Value>, String> {
    let events = store.base_dir().join("logs/events");
    let names = fs::read_dir(&events).into_iter().flatten().flatten().filter_map(|entry| entry.file_name().into_string().ok());
    let mut names: Vec<String> = names.filter(|name| day(name).is_some_and(|day| day >= since)).collect();
    names.sort();
    let mut files = Vec::new();
    for name in names {
        let Some(bytes) = fs::read(events.join(&name)).ok().filter(|bytes| !bytes.is_empty()) else { continue };
        let sha256 = digest(&bytes);
        if index.files.iter().rfind(|file| file.name == name).is_some_and(|file| file.sha256 == sha256) {
            continue;
        }
        let temporary = std::env::temp_dir().join(format!("wimm-device-log-{}.zlib", uuid::Uuid::new_v4()));
        packed.push(temporary.clone());
        fs::write(&temporary, deflated(&bytes)?).map_err(|error| format!("A compressed log could not be written ({error})."))?;
        let mut file = record(&file_record(device, &name), device, "{}", now);
        file["fields"]["texts"]["asset0Name"] = json!(name);
        file["assets"] = json!([{"key":"asset0", "path":temporary}]);
        (file["name"], file["sha256"], file["bytes"]) = (json!(name), json!(sha256), json!(bytes.len()));
        files.push(file);
        index.files.retain(|file| file.name != name);
        index.files.push(Sent { name, sha256, byte_count: bytes.len() as u64, uploaded_at: now });
    }
    Ok(files)
}

/// A record as Swift is to save it: these fields, and files under `assets`.
fn record(name: &str, device: &str, manifest: &str, now: Time) -> Value {
    json!({"record":name, "fields":{
        "texts":{"prefix":"device-logs", "originDeviceId":device, "manifestJSON":manifest},
        "numbers":{"schemaVersion":1}, "times":{"createdAt":now.timestamp_millis()},
    }, "assets":[]})
}

#[derive(Serialize, Deserialize)]
struct Receipt {
    index: Index,
    packed: Vec<PathBuf>,
}

/// `is_done`: every step of the plan went through. Otherwise nothing is recorded, and the next run sends it all again.
pub(crate) fn uploaded(store: &Store, receipt: &str, is_done: bool) -> Result<Value, String> {
    let receipt: Receipt = serde_json::from_str(receipt).map_err(|error| format!("The receipt of the logs cannot be read ({error})."))?;
    discard(&receipt.packed);
    if !is_done {
        return Ok(json!({"log":[]}));
    }
    let file = Index::file(store);
    let written = make_parent(&file).and_then(|()| write_atomically(&file, receipt.index.text().as_bytes(), None));
    written.map_err(|error| format!("What logs were sent could not be recorded ({error})."))?;
    let sent = receipt.packed.len();
    Ok(json!({"log":if sent > 0 { vec![format!("[CloudSync] uploaded {sent} device log(s)")] } else { Vec::new() }}))
}

/// The list of devices with this one in it: `{"save":Record}` or `{"nothing":true}`. `known` is the list's
/// `manifestJSON`, empty when the record has none, and `None` when there is no record. Several devices write the list,
/// so Swift sets the fields on the record it fetched, saves it only over that version, and else fetches and asks again.
pub(crate) fn register(store: &Store, known: Option<&str>, now: Time) -> Result<Value, String> {
    let device = device_id(store)?;
    let mut devices = devices_in(known);
    if devices.contains(&device) {
        return Ok(json!({"nothing":true}));
    }
    devices.push(device.clone());
    let list = json!(devices).to_string();
    let mut save = record(DEVICES, &device, &list, now);
    if known.is_some() {
        save["fields"] = json!({"texts":{"manifestJSON":list}, "numbers":{}, "times":{}});
    }
    Ok(json!({"save":save}))
}

fn devices_in(list: Option<&str>) -> Vec<String> {
    list.and_then(|list| serde_json::from_str(list).ok()).unwrap_or_default()
}

fn discard(files: &[PathBuf]) {
    for file in files {
        let _ = fs::remove_file(file);
    }
}

// MARK: - The Mac

/// What differs from the copies here: `{"files":[{"record","key","receipt"}]}`, `{"fetch":[…]}` or `{"nothing":true}`.
/// Swift fetches the asset `key` of each record and calls `collected`; a record that is gone meanwhile is left out.
/// Nothing is deleted, neither in iCloud nor here: what left iCloud stays on the Mac.
pub(crate) fn collect_plan(store: &Store, asked: &Asked, now: Time) -> Result<Value, String> {
    if asked.records.is_empty() && !starts(store, "collect", None, asked.force, now) {
        return Ok(json!({"nothing":true}));
    }
    let Some(list) = asked.records.get(DEVICES) else { return Ok(json!({"fetch":[DEVICES]})) };
    let own = device_id(store)?;
    let devices: Vec<String> = devices_in(list.as_deref()).into_iter().filter(|device| *device != own).collect();
    let missing: Vec<String> = devices.iter().map(|device| index_record(device)).filter(|name| !asked.records.contains_key(name)).collect();
    if !missing.is_empty() {
        return Ok(json!({"fetch":missing}));
    }
    let mut files = Vec::new();
    for device in devices {
        let Some(index) = asked.records[&index_record(&device)].as_deref().and_then(Index::parse) else { continue };
        for file in index.files {
            let (folder, name) = (safe_name(&index.device_label), safe_name(&file.name));
            if local_digest(&copies(store).join(&folder).join(&name)).as_ref() != Some(&file.sha256) {
                files.push(json!({"record":file_record(&device, &file.name), "key":"asset0", "receipt":format!("{folder}/{name}")}));
            }
        }
    }
    Ok(if files.is_empty() { json!({"nothing":true}) } else { json!({"files":files}) })
}

/// Puts the file that `asset` holds in the place of the copy. The record may be newer than the index that named it:
/// whatever came is kept, and the next run compares again. Answers where it is.
pub(crate) fn collected(store: &Store, receipt: &str, asset: &Path) -> Result<Value, String> {
    let (folder, name) = receipt.split_once('/').ok_or("The receipt of a device's log cannot be read.")?;
    let file = copies(store).join(safe_name(folder)).join(safe_name(name));
    let packed = fs::read(asset).map_err(|error| format!("A device's log could not be read ({error})."))?;
    let bytes = inflated(&packed, MOST).ok_or("A device's log came damaged.")?;
    make_parent(&file).and_then(|()| write_atomically(&file, &bytes, None)).map_err(|error| format!("A device's log could not be saved ({error})."))?;
    Ok(json!({"path":file}))
}

fn copies(store: &Store) -> PathBuf {
    store.base_dir().join("logs/devices")
}

/// Inode, size and time of the last change.
type Stamp = (u64, u64, i64, i64);

/// The copies as last read: one that is unchanged is not read again on every run.
static DIGESTS: Mutex<BTreeMap<PathBuf, (Stamp, String)>> = Mutex::new(BTreeMap::new());

/// `None` when there is no copy, or it cannot be read.
fn local_digest(file: &Path) -> Option<String> {
    let mut known = locked(&DIGESTS);
    let Ok(entry) = fs::metadata(file) else {
        known.remove(file);
        return None;
    };
    // Taken before the file is read: after a write in between, the next run reads again.
    let stamp = (entry.ino(), entry.size(), entry.mtime(), entry.mtime_nsec());
    if let Some((_, sha256)) = known.get(file).filter(|(seen, _)| *seen == stamp) {
        return Some(sha256.clone());
    }
    let sha256 = digest(&fs::read(file).ok()?);
    known.insert(file.into(), (stamp, sha256.clone()));
    Some(sha256)
}

// MARK: - Both

/// When this process last began, by library and direction.
static RUNS: Mutex<BTreeMap<(PathBuf, &str), Time>> = Mutex::new(BTreeMap::new());

/// Whether a run may begin now, and notes that it does; if it fails, the next one just comes later. `sent` holds
/// across launches: iOS starts the app in the background many times a day, and today's file has always grown.
fn starts(store: &Store, direction: &'static str, sent: Option<Time>, force: bool, now: Time) -> bool {
    let mut runs = locked(&RUNS);
    let key = (store.base_dir().to_path_buf(), direction);
    if !force && [runs.get(&key).copied(), sent].into_iter().flatten().any(|last| is_recent(last, now)) {
        return false;
    }
    runs.insert(key, now);
    true
}

/// A time ahead of `now` holds nothing off: the clock was set back.
fn is_recent(last: Time, now: Time) -> bool {
    let elapsed = now - last;
    elapsed >= TimeDelta::zero() && elapsed < TimeDelta::minutes(MINUTES_APART)
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Of `events_2026-11-19.jsonl`, or of a further file of that day, `events_2026-11-19.1.jsonl`.
fn day(name: &str) -> Option<NaiveDate> {
    let stem = name.strip_prefix("events_").filter(|_| name.ends_with(".jsonl"))?.get(..10)?;
    let is_plain = stem.bytes().enumerate().all(|(at, byte)| if at == 4 || at == 7 { byte == b'-' } else { byte.is_ascii_digit() });
    is_plain.then(|| NaiveDate::parse_from_str(stem, "%Y-%m-%d").ok()).flatten()
}

/// A name from another device as the name of a folder or file here: it cannot lead anywhere else.
fn safe_name(raw: &str) -> String {
    use GeneralCategoryGroup::{Letter, Mark, Number};
    let is_allowed = |c: char| "-_.,".contains(c) || matches!(c.general_category_group(), Letter | Mark | Number);
    let name: String = raw.chars().map(|c| if is_allowed(c) { c } else { '_' }).collect();
    let name = name.trim_matches('.');
    if name.is_empty() { "device".into() } else { name.into() }
}

fn label(device: &str) -> String {
    // SAFETY: plain bytes, for which zeros are a value; `uname` fills them with texts that end in a zero.
    let model = unsafe {
        let mut system: libc::utsname = std::mem::zeroed();
        libc::uname(&mut system);
        CStr::from_ptr(system.machine.as_ptr()).to_string_lossy().into_owned()
    };
    let short: String = device.chars().take(8).collect();
    format!("{}-{short}", if model.is_empty() { "device" } else { &model })
}

fn device_id(store: &Store) -> Result<String, String> {
    known_device_id(store).ok_or_else(|| "This device's id cannot be read or made.".into())
}

fn make_parent(file: &Path) -> io::Result<()> {
    file.parent().map_or(Ok(()), fs::create_dir_all)
}

#[cfg(test)]
mod tests;
