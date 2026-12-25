//! Where a file session is kept between its commands: a small manifest at
//! `AgentState/SecretaryFileSessions/<run>.json`, its data in the shared [`Archive`]. A finished
//! session also leaves a whole copy under `checkpoints/`. The files are those of the Swift
//! program before it, which must stay readable.
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Datelike, NaiveDate, Utc};
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;
use serde_json::{json, Value};

use crate::archive::{compressed, decompressed, Archive, Reference};
use crate::document::sorted;
use crate::prepare::base64;
use crate::receipts::digest;
use crate::sidecar::{foundation_path, write_atomically};

const FORMAT: &str = "wimm-secretary-content-v1";
/// The fields that hold a file's bytes. The last two may be absent.
const DATA: [&str; 9] =
    ["documentData", "registryData", "queueData", "workspacePolicy", "threadsData", "input", "newSources", "report", "unadmitted"];
const FIELDS: [&str; 10] =
    ["version", "id", "document", "createdAt", "cli", "sourceLimit", "policy", "receipts", "documentReadBytes", "phase"];
/// Swift counts a date's seconds from 2001.
const REFERENCE_DATE: i64 = 978_307_200;

/// A session as it is saved. Every field is kept as it was written, also one this version does not
/// know: the checksum covers them all.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct State {
    fields: BTreeMap<String, String>,
    data: BTreeMap<String, Vec<u8>>,
}

impl State {
    pub(crate) fn get<T: DeserializeOwned>(&self, name: &str) -> Option<T> {
        serde_json::from_str(self.fields.get(name)?).ok()
    }

    pub(crate) fn set(&mut self, name: &str, value: &Value) {
        if value.is_null() {
            self.fields.remove(name);
        } else {
            self.fields.insert(name.into(), sorted(value));
        }
    }

    /// The bytes of a file; none when the session has no such field.
    pub(crate) fn bytes(&self, name: &str) -> &[u8] {
        self.data.get(name).map_or(&[], Vec::as_slice)
    }

    pub(crate) fn has(&self, name: &str) -> bool {
        self.data.contains_key(name) || self.fields.contains_key(name)
    }

    pub(crate) fn set_bytes(&mut self, name: &str, bytes: Option<Vec<u8>>) {
        debug_assert!(DATA.contains(&name));
        match bytes {
            Some(bytes) => self.data.insert(name.into(), bytes),
            None => self.data.remove(name),
        };
    }

    pub(crate) fn id(&self) -> String {
        self.get("id").unwrap_or_default()
    }

    pub(crate) fn phase(&self) -> String {
        self.get("phase").unwrap_or_default()
    }

    pub(crate) fn document(&self) -> PathBuf {
        file_path(&self.get::<String>("document").unwrap_or_default())
    }

    /// The whole session as one JSON text, the data in base64: what the checksum is made of and
    /// `secretary snapshot` prints.
    pub(crate) fn canonical(&self) -> String {
        self.laid_out(|_, bytes| format!("\"{}\"", base64(bytes)))
    }

    fn laid_out(&self, mut data: impl FnMut(&str, &[u8]) -> String) -> String {
        let mut all: BTreeMap<&str, String> = self.fields.iter().map(|(name, value)| (name.as_str(), value.clone())).collect();
        all.extend(self.data.iter().map(|(name, bytes)| (name.as_str(), data(name, bytes))));
        let fields: Vec<String> = all.into_iter().map(|(name, value)| format!("{}:{value}", json!(name))).collect();
        format!("{{{}}}", fields.join(","))
    }

    /// `data` reads the value of a data field.
    fn parsed(text: &[u8], mut data: impl FnMut(&str, &str) -> Result<Vec<u8>, String>) -> Result<State, String> {
        let damaged = |what: &str| format!("The secretary session cannot be read ({what}).");
        let raw: BTreeMap<String, Box<RawValue>> = serde_json::from_slice(text).map_err(|error| damaged(&error.to_string()))?;
        let mut state = State::default();
        for (name, value) in raw {
            let value = value.get();
            if value == "null" {
                continue;
            }
            if DATA.contains(&name.as_str()) {
                let bytes = data(&name, value)?;
                state.data.insert(name, bytes);
            } else {
                state.fields.insert(name, value.into());
            }
        }
        let missing = FIELDS.iter().chain(&DATA[..7]).find(|name| !state.has(name));
        missing.map_or(Ok(state), |name| Err(damaged(&format!("{name} is missing"))))
    }

    /// The whole session as older builds saved it, and as checkpoints hold it.
    fn whole(text: &[u8]) -> Result<State, String> {
        let mut state = State::parsed(text, |name, value| {
            let text: Option<String> = serde_json::from_str(value).ok();
            text.and_then(|text| from_base64(&text)).ok_or_else(|| format!("The secretary session cannot be read ({name} is damaged)."))
        })?;
        // Such a file may have any order of keys and escaped slashes.
        for value in state.fields.values_mut() {
            *value = sorted(&serde_json::from_str(value).map_err(|error| error.to_string())?);
        }
        Ok(state)
    }
}

struct Manifest {
    payload: Vec<u8>,
    state: String,
    references: BTreeSet<String>,
}

impl Manifest {
    /// `None`: the file holds a whole session. Anything else that is no manifest is an error.
    fn of(bytes: &[u8]) -> Result<Option<Manifest>, String> {
        let file: Value = serde_json::from_slice(bytes).map_err(|error| format!("The secretary session cannot be read ({error})."))?;
        let Some(storage) = file.get("storage") else { return Ok(None) };
        if storage != FORMAT {
            return Err("Unknown secretary session storage format.".into());
        }
        let text = |name: &str| file[name].as_str().map(str::to_owned);
        let manifest = || {
            let payload = from_base64(&text("payload")?)?;
            let references: Option<_> = file["references"].as_array()?.iter().map(|one| one.as_str().map(str::to_owned)).collect();
            (digest(&payload) == text("payloadSHA256")?).then_some(())?;
            Some(Manifest { payload, state: text("stateSHA256")?, references: references? })
        };
        manifest().map(Some).ok_or_else(|| "Secretary session manifest checksum mismatch.".into())
    }

    /// Hands every reference to `data`; the session's own list must name the same ones.
    fn state(&self, mut data: impl FnMut(Reference) -> Result<Vec<u8>, String>) -> Result<State, String> {
        let mut named = BTreeSet::new();
        let state = State::parsed(&self.payload, |name, value| {
            let reference = reference(value).ok_or_else(|| format!("Invalid archive reference of {name}."))?;
            named.insert(reference.sha256.clone());
            data(reference)
        })?;
        if named == self.references { Ok(state) } else { Err("Invalid archive reference inventory.".into()) }
    }
}

fn reference(text: &str) -> Option<Reference> {
    let value: Value = serde_json::from_str(text).ok()?;
    let map = match &value["mapSHA256"] {
        Value::Null => None,
        map => Some(map.as_str()?.to_owned()),
    };
    Some(Reference { sha256: value["sha256"].as_str()?.into(), bytes: usize::try_from(value["bytes"].as_u64()?).ok()?, map })
}

fn archive_folder(session: &Path) -> PathBuf {
    archive_beside(session.parent().unwrap_or(Path::new("/")))
}

fn archive_beside(sessions: &Path) -> PathBuf {
    sessions.with_file_name("SecretarySessionArchive")
}

/// The session and the bytes of its file: who reads the same bytes again holds the same session.
pub(crate) fn load(session: &Path) -> Result<(State, Vec<u8>), String> {
    let root = archive_folder(session);
    let _lock = lock(&root, libc::LOCK_SH)?;
    // Read under the lock, so that nobody collects the session's data in between.
    let bytes = fs::read(session).map_err(|error| format!("The secretary session cannot be read ({error})."))?;
    let state = match Manifest::of(&bytes)? {
        Some(manifest) => Archive::open(&root)?.reading(|archive| decoded(&manifest, archive))?,
        None => State::whole(&bytes)?,
    };
    Ok((state, bytes))
}

fn decoded(manifest: &Manifest, archive: &Archive) -> Result<State, String> {
    let state = manifest.state(|reference| archive.read(&reference))?;
    if digest(state.canonical().as_bytes()) != manifest.state {
        return Err("Secretary session state checksum mismatch.".into());
    }
    Ok(state)
}

/// Saves the session; the file that was there stays whole until the new one is proven readable.
/// `evidence` are the files that a finished session's copy also holds, by their path in the workspace.
/// Returns why the archive could not be looked after, which does not harm the session.
pub(crate) fn save(state: &State, session: &Path, evidence: &[(String, PathBuf)], now: DateTime<Utc>) -> Result<Option<String>, String> {
    let root = archive_folder(session);
    let folder = session.parent().unwrap_or(Path::new("/"));
    let failed = |error: io::Error| format!("The secretary session cannot be saved ({error}).");
    fs::create_dir_all(folder).map_err(failed)?;
    let _lock = lock(&root, libc::LOCK_EX)?;
    let mut archive = Archive::create(&root)?;
    let hash = digest(state.canonical().as_bytes());
    let manifest = archive.transaction(|archive| {
        let mut references = BTreeSet::new();
        let mut refused = None;
        let payload = state.laid_out(|name, bytes| {
            let boundary = match name {
                "registryData" => Some("\n    {"),
                "documentData" => Some("\n\n"),
                _ => None,
            };
            match archive.store(bytes, boundary) {
                Ok(kept) => {
                    references.insert(kept.sha256.clone());
                    json!({"bytes": kept.bytes, "mapSHA256": kept.map, "sha256": kept.sha256}).to_string()
                }
                Err(error) => {
                    refused = Some(error);
                    "null".into()
                }
            }
        });
        if let Some(error) = refused {
            return Err(error);
        }
        let manifest = Manifest { payload: payload.into_bytes(), state: hash.clone(), references };
        decoded(&manifest, archive)?;
        Ok(manifest)
    })?;
    let file = json!({
        "storage": FORMAT, "payload": base64(&manifest.payload), "payloadSHA256": digest(&manifest.payload),
        "stateSHA256": manifest.state, "references": manifest.references, "summary": summary(state),
    });
    write_atomically(session, sorted(&file).as_bytes(), None).map_err(failed)?;
    let care = || {
        checkpoints(state, &hash, &root, evidence, now)?;
        collect_if_due(folder, &root, &mut archive, now)
    };
    let mut care = care;
    Ok(care().err())
}

/// What a reader of the manifest wants to know without the archive.
fn summary(state: &State) -> Value {
    let report: Value = serde_json::from_slice(state.bytes("report")).unwrap_or_default();
    let strings = |value: &Value| value.as_array().filter(|all| all.iter().all(Value::is_string)).map(|all| json!(all));
    let mut summary = json!({
        "runID": state.id(), "phase": state.phase(), "document": state.get::<String>("document"),
        "admittedSourceCount": state.get::<Vec<Value>>("receipts").map_or(0, |receipts| receipts.len()),
    });
    let stored = strings(&report["bookkeeping"]["storedSources"]).or(strings(&report["stored_sources"]));
    for (name, value) in [("committed", report["committed"].as_bool().map(Value::from)), ("findings", strings(&report["findings"])), ("storedSources", stored)] {
        if let Some(value) = value {
            summary[name] = value;
        }
    }
    summary
}

// MARK: - Whole copies of finished sessions

fn checkpoints(state: &State, hash: &str, root: &Path, evidence: &[(String, PathBuf)], now: DateTime<Utc>) -> Result<(), String> {
    let phase = state.phase();
    if phase != "applied" && phase != "failed" {
        return Ok(());
    }
    let failed = |error: io::Error| format!("The copy of the session cannot be written ({error}).");
    let folder = root.join("checkpoints").join(digest(foundation_path(&state.document()).as_bytes()));
    fs::create_dir_all(&folder).map_err(failed)?;
    let is_new = |name: &str| !folder.join(format!("{name}.json")).exists();
    let mut names = Vec::new();
    // The day of the run, not of this copy.
    let id = state.id();
    if let Some(day) = id.get(..8).filter(|day| day.bytes().all(|byte| byte.is_ascii_digit())) {
        names.push((format!("{day}-latest"), "latest completed session of day"));
    }
    if is_new("first") {
        names.push(("first".into(), "first completed session"));
    }
    if phase == "applied" && is_new("first-success") {
        names.push(("first-success".into(), "first successful session"));
    }
    let report: Value = serde_json::from_slice(state.bytes("report")).unwrap_or_default();
    let mut findings: Vec<&str> = report["findings"].as_array().map(|all| all.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    findings.sort_unstable();
    // The first example of every set of findings; Swift escaped the slashes.
    let signature = (!findings.is_empty()).then(|| digest(json!(findings).to_string().replace('/', "\\/").as_bytes()));
    let last_file = folder.join(".last-terminal");
    let last: Value = fs::read(&last_file).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    match (&signature, last["findingSignature"].as_str()) {
        (Some(signature), _) => names.push((format!("finding-{signature}"), "first occurrence of finding set")),
        (None, Some(before)) if phase == "applied" => names.push((format!("resolved-{before}"), "first successful session after finding set")),
        _ => {}
    }
    names.retain(|(name, _)| name.ends_with("-latest") || is_new(name));
    if names.is_empty() {
        return Ok(());
    }
    let mut files = serde_json::Map::new();
    for (name, path) in evidence.iter().filter(|(_, path)| path.exists()) {
        files.insert(name.clone(), base64(&fs::read(path).map_err(failed)?).into());
    }
    let mut copy = state.clone();
    copy.set("_checkpoint_files", &Value::Object(files));
    let whole = copy.canonical().into_bytes();
    let (sha, packed) = (digest(&whole), compressed(&whole)?);
    if decompressed(&packed, Some(whole.len()))? != whole {
        return Err("Secretary checkpoint round-trip failed.".into());
    }
    let snapshot = folder.join(format!("{sha}.json.lzfse"));
    if !snapshot.exists() {
        write_atomically(&snapshot, &packed, None).map_err(failed)?;
    }
    for (name, reason) in names {
        let about = json!({"runID": id, "phase": phase, "sha256": sha, "stateSHA256": hash, "reason": reason});
        write_atomically(&folder.join(format!("{name}.json")), sorted(&about).as_bytes(), None).map_err(failed)?;
    }
    thin_out(&folder, now).map_err(failed)?;
    let mut named = BTreeSet::new();
    for file in listed(&folder, ".json").map_err(failed)? {
        let about: Value = serde_json::from_slice(&fs::read(&file).map_err(failed)?).unwrap_or_default();
        let sha = about["sha256"].as_str().ok_or("A copy's description cannot be read, so no copy is removed.")?;
        named.insert(format!("{sha}.json.lzfse"));
    }
    for file in listed(&folder, ".json.lzfse").map_err(failed)? {
        if !named.contains(&name_of(&file)) {
            fs::remove_file(file).map_err(failed)?;
        }
    }
    let mut last = json!({"runID": id});
    if let Some(signature) = signature {
        last["findingSignature"] = signature.into();
    }
    write_atomically(&last_file, sorted(&last).as_bytes(), None).map_err(failed)
}

/// Of the daily copies one a week stays after 30 days, one a month after 180. The sessions stay.
fn thin_out(folder: &Path, now: DateTime<Utc>) -> io::Result<()> {
    let mut last: HashMap<(bool, i32, u32), PathBuf> = HashMap::new();
    let mut daily = listed(folder, "-latest.json")?;
    daily.sort();
    for file in daily {
        let name = name_of(&file);
        let Some(day) = name.strip_suffix("-latest.json").and_then(|day| NaiveDate::parse_from_str(day, "%Y%m%d").ok()) else { continue };
        let bucket = match (now.date_naive() - day).num_days() {
            ..=30 => continue,
            31..=180 => (true, day.iso_week().year(), day.iso_week().week()),
            _ => (false, day.year(), day.month()),
        };
        if let Some(earlier) = last.insert(bucket, file) {
            fs::remove_file(earlier)?;
        }
    }
    Ok(())
}

/// The bytes of a copy, checked against its name.
pub(crate) fn checkpoint(file: &Path) -> Result<Vec<u8>, String> {
    let name = name_of(file);
    let expected = name.split('.').next().unwrap_or_default();
    if expected.len() != 64 || !expected.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("Use the original content-addressed checkpoint filename.".into());
    }
    let packed = fs::read(file).map_err(|error| format!("The checkpoint cannot be read ({error})."))?;
    let whole = decompressed(&packed, None)?;
    if digest(&whole) != expected {
        return Err("Secretary checkpoint checksum mismatch.".into());
    }
    State::whole(&whole)?;
    Ok(whole)
}

// MARK: - Data no session names

fn collect_if_due(sessions: &Path, root: &Path, archive: &mut Archive, now: DateTime<Utc>) -> Result<(), String> {
    let receipt = root.join("collected-at.json");
    let now = now.timestamp() - REFERENCE_DATE;
    let last: Option<f64> = fs::read(&receipt).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok());
    if last.is_some_and(|last| (now as f64) - last < 86_400.0) {
        return Ok(());
    }
    collect(sessions, archive)?;
    write_atomically(&receipt, now.to_string().as_bytes(), None).map_err(|error| error.to_string())
}

/// Deletes the data that no session in the folder `sessions` names, now.
pub(crate) fn collect_unreferenced(sessions: &Path) -> Result<(), String> {
    let root = archive_beside(sessions);
    // Nothing was saved yet.
    if !root.join("objects.sqlite3").exists() {
        return Ok(());
    }
    let _lock = lock(&root, libc::LOCK_EX)?;
    collect(sessions, &mut Archive::open(&root)?)
}

fn collect(sessions: &Path, archive: &mut Archive) -> Result<(), String> {
    let failed = |error: io::Error| format!("Cannot collect archive data ({error}).");
    let mut live = Vec::new();
    for file in listed(sessions, ".json").map_err(failed)? {
        if fs::symlink_metadata(&file).map_err(failed)?.is_symlink() {
            return Err("Cannot collect archive data with a symbolic session manifest.".into());
        }
        // A session that cannot be read stops the deletion.
        let bytes = fs::read(&file).map_err(failed)?;
        match Manifest::of(&bytes)? {
            Some(manifest) => manifest.state(|reference| {
                live.push(reference);
                Ok(Vec::new())
            })?,
            None => State::whole(&bytes)?,
        };
    }
    archive.collect(&live)
}

// MARK: - Files

fn name_of(file: &Path) -> String {
    file.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

/// Hidden files are left out: they are written and renamed.
fn listed(folder: &Path, ending: &str) -> io::Result<Vec<PathBuf>> {
    let files: io::Result<Vec<PathBuf>> = fs::read_dir(folder)?.map(|entry| entry.map(|entry| entry.path())).collect();
    Ok(files?.into_iter().filter(|file| Some(name_of(file)).is_some_and(|name| name.ends_with(ending) && !name.starts_with('.'))).collect())
}

/// Held until the file is dropped.
fn lock(root: &Path, kind: libc::c_int) -> Result<File, String> {
    let failed = |error: io::Error| format!("Cannot lock the secretary archive ({error}).");
    fs::create_dir_all(root).map_err(failed)?;
    let file = fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(root.join(".lock")).map_err(failed)?;
    // SAFETY: the descriptor is open as long as the file.
    while unsafe { libc::flock(file.as_raw_fd(), kind) } != 0 {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(failed(error));
        }
    }
    Ok(file)
}

// MARK: - As Foundation writes them

/// The path of a `file://` address.
pub(crate) fn file_path(address: &str) -> PathBuf {
    let text = address.strip_prefix("file://").unwrap_or(address).as_bytes();
    let (mut bytes, mut at) = (Vec::with_capacity(text.len()), 0);
    while at < text.len() {
        let code = (text[at] == b'%').then(|| text.get(at + 1..at + 3)).flatten();
        let code = code.and_then(|code| u8::from_str_radix(std::str::from_utf8(code).ok()?, 16).ok());
        bytes.push(code.unwrap_or(text[at]));
        at += if code.is_some() { 3 } else { 1 };
    }
    PathBuf::from(String::from_utf8_lossy(&bytes).into_owned())
}

/// `path` as it is spelled on disk.
pub(crate) fn file_address(path: &str) -> String {
    let mut address = String::from("file://");
    for byte in path.bytes() {
        if byte.is_ascii_graphic() && !br##""#%<>?[\]^`{|}"##.contains(&byte) {
            address.push(byte as char);
        } else {
            address += &format!("%{byte:02X}");
        }
    }
    address
}

/// The time as a session keeps it.
pub(crate) fn seconds(at: DateTime<Utc>) -> Value {
    let whole = at.timestamp() - REFERENCE_DATE;
    match at.timestamp_subsec_micros() {
        0 => whole.into(),
        micros => (whole as f64 + f64::from(micros) / 1e6).into(),
    }
}

/// Such a time in milliseconds since 1970, cut.
pub(crate) fn milliseconds(seconds: f64) -> i64 {
    ((seconds + REFERENCE_DATE as f64) * 1e3).floor() as i64
}

pub(crate) fn from_base64(text: &str) -> Option<Vec<u8>> {
    let value = |byte: u8| Some(match byte {
        b'A'..=b'Z' => byte - b'A',
        b'a'..=b'z' => byte - b'a' + 26,
        b'0'..=b'9' => byte - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => return None,
    });
    let text = text.as_bytes();
    let letters = text.strip_suffix(b"==").or(text.strip_suffix(b"=")).unwrap_or(text);
    if text.len() % 4 != 0 {
        return None;
    }
    let mut bytes = Vec::with_capacity(letters.len() / 4 * 3 + 2);
    for group in letters.chunks(4) {
        let mut bits = 0u32;
        for byte in group {
            bits = bits << 6 | u32::from(value(*byte)?);
        }
        bits <<= 6 * (4 - group.len());
        bytes.extend(&bits.to_be_bytes()[1..group.len()]);
    }
    Some(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(id: &str, phase: &str) -> State {
        let mut state = State::default();
        let fields = json!({
            "version": 1, "id": id, "document": file_address("/w/docs/лист 1.md"), "createdAt": 812345678.25, "cli": "file:///cli",
            "sourceLimit": 64000, "policy": "a/b", "receipts": [{"file": "n.txt"}], "documentReadBytes": 0, "phase": phase,
            "waiting": [{"file": "n.txt", "changed": 1.5}],
        });
        fields.as_object().unwrap().iter().for_each(|(name, value)| state.set(name, value));
        for name in &DATA[..7] {
            state.set_bytes(name, Some(format!("{name} — ё").into_bytes()));
        }
        state.set_bytes("queueData", Some(Vec::new()));
        state
    }

    fn at(day: &str) -> DateTime<Utc> {
        NaiveDate::parse_from_str(day, "%Y%m%d").unwrap().and_hms_opt(12, 0, 0).unwrap().and_utc()
    }

    fn names(folder: &Path) -> Vec<String> {
        let mut names: Vec<String> = listed(folder, ".json").unwrap().iter().map(|file| name_of(file)).collect();
        names.sort();
        names
    }

    #[test]
    fn base64_and_addresses_go_both_ways() {
        for size in 0..70u8 {
            let bytes: Vec<u8> = (0..size).map(|n| n.wrapping_mul(37) ^ 0xA5).collect();
            assert_eq!(from_base64(&base64(&bytes)).unwrap(), bytes);
        }
        assert_eq!((base64(b"any carnal pleas"), from_base64("YQ"), from_base64("Y=Q=")), ("YW55IGNhcm5hbCBwbGVhcw==".into(), None, None));
        let path = "/a b/лист (1);'&.md";
        assert_eq!(file_path(&file_address(path)), Path::new(path));
        assert_eq!(file_address("/a b(1)[2]"), "file:///a%20b(1)%5B2%5D");
    }

    #[test]
    fn a_session_comes_back_with_fields_this_version_does_not_know() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("AgentState/SecretaryFileSessions/20261225-1.json");
        let saved = state("20261225-1", "prepared");
        assert_eq!(save(&saved, &file, &[], at("20261225")).unwrap(), None);
        let (loaded, bytes) = load(&file).unwrap();
        assert_eq!((&loaded, bytes), (&saved, fs::read(&file).unwrap()));
        assert_eq!(loaded.get::<Vec<Value>>("waiting").unwrap().len(), 1);
        assert!(loaded.canonical().contains(r#""createdAt":812345678.25,"#) && loaded.canonical().contains(r#""policy":"a/b""#));
        // The whole session, as builds before the archive saved it: any order, escaped slashes, null.
        let old = saved.canonical().replace('/', "\\/").replacen('{', "{ \"responseHash\" : null,", 1);
        fs::write(&file, old).unwrap();
        assert_eq!(load(&file).unwrap().0, saved);
    }

    #[test]
    fn a_damaged_session_is_refused_and_stops_the_collection() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("AgentState/SecretaryFileSessions/20261225-1.json");
        save(&state("20261225-1", "prepared"), &file, &[], at("20261225")).unwrap();
        let good = fs::read_to_string(&file).unwrap();
        let whole: Value = serde_json::from_str(&good).unwrap();
        for (name, value) in [("storage", json!("v2")), ("payloadSHA256", json!("0")), ("stateSHA256", json!("0")), ("references", json!([]))] {
            let mut bad = whole.clone();
            bad[name] = value;
            fs::write(&file, bad.to_string()).unwrap();
            assert!(load(&file).is_err(), "{name}");
            assert_eq!(collect_unreferenced(file.parent().unwrap()).is_ok(), name == "stateSHA256", "{name}");
        }
        fs::write(&file, &good).unwrap();
        collect_unreferenced(file.parent().unwrap()).unwrap();
        load(&file).unwrap();
        fs::remove_file(&file).unwrap();
        let gone = file.with_file_name("20261225-2.json");
        std::os::unix::fs::symlink("nowhere", &gone).unwrap();
        assert!(collect_unreferenced(file.parent().unwrap()).unwrap_err().contains("symbolic"));
    }

    #[test]
    fn finished_sessions_leave_copies_and_old_daily_ones_thin_out() {
        let folder = tempfile::tempdir().unwrap();
        let sessions = folder.path().join("AgentState/SecretaryFileSessions");
        let note = folder.path().join("run.json");
        fs::write(&note, "{}").unwrap();
        let evidence = [("secretary/runs/1/run.json".to_string(), note), ("gone".to_string(), folder.path().join("gone"))];
        let keep = |id: &str, phase: &str, findings: &[&str], today: &str| {
            let mut state = state(id, phase);
            state.set_bytes("report", Some(json!({"findings": findings, "committed": true}).to_string().into_bytes()));
            assert_eq!(save(&state, &sessions.join(format!("{id}.json")), &evidence, at(today)).unwrap(), None);
        };
        keep("20260105-1", "failed", &["b/c", "a"], "20260105");
        let copies = folder.path().join("AgentState/SecretarySessionArchive/checkpoints");
        let copies = fs::read_dir(copies).unwrap().next().unwrap().unwrap().path();
        let found = format!("finding-{}.json", digest(br#"["a","b\/c"]"#));
        assert_eq!(names(&copies), ["20260105-latest.json".to_string(), found.clone(), "first.json".into()]);
        keep("20260106-1", "applied", &["a", "b/c"], "20260106");
        keep("20260107-1", "applied", &[], "20260107");
        assert!(names(&copies).contains(&found.replace("finding", "resolved")));
        // A week later than 30 days: of 5, 6 and 7 January, one week, the last stays.
        keep("20260301-1", "applied", &[], "20260301");
        let daily = |copies: &Path| names(copies).into_iter().filter(|name| name.contains("latest")).collect::<Vec<_>>();
        assert_eq!(daily(&copies), ["20260107-latest.json", "20260301-latest.json"]);
        keep("20260115-1", "applied", &[], "20260301");
        assert_eq!(daily(&copies).len(), 3);
        keep("20261225-1", "applied", &[], "20261225");
        assert_eq!(daily(&copies), ["20260115-latest.json", "20260301-latest.json", "20261225-latest.json"]);
        // Every copy left is named, opens, and holds the evidence that was there.
        let whole = listed(&copies, ".json.lzfse").unwrap();
        for file in &whole {
            let copy: Value = serde_json::from_slice(&checkpoint(file).unwrap()).unwrap();
            assert_eq!(copy["_checkpoint_files"], json!({"secretary/runs/1/run.json": "e30="}));
        }
        assert!(!whole.is_empty());
        assert!(checkpoint(&copies.join("first.json")).unwrap_err().contains("filename"));
    }
    #[test]
    fn copies_belong_to_their_document_and_the_last_of_one_second_counts() {
        let folder = tempfile::tempdir().unwrap();
        let sessions = folder.path().join("AgentState/SecretaryFileSessions");
        let keep = |id: &str, phase: &str, findings: &[&str], document: &str| {
            let mut state = state(id, phase);
            state.set("document", &json!(file_address(document)));
            state.set_bytes("report", Some(json!({"findings": findings}).to_string().into_bytes()));
            save(&state, &sessions.join(format!("{id}.json")), &[], at("20261109")).unwrap();
        };
        let resolved = || {
            let copies = fs::read_dir(folder.path().join("AgentState/SecretarySessionArchive/checkpoints")).unwrap();
            let copies: Vec<_> = copies.map(|copy| names(&copy.unwrap().path())).collect();
            (copies.len(), copies.concat().iter().filter(|name| name.starts_with("resolved-")).count())
        };
        keep("20261109-010000-ffff", "failed", &["missing source"], "/w/docs/me.md");
        keep("20261109-010100-bbbb", "applied", &[], "/other/docs/other.md");
        assert_eq!(resolved(), (2, 0));
        keep("20261109-010000-0000", "applied", &[], "/w/docs/me.md");
        assert_eq!(resolved(), (2, 1));
        for id in ["20261109-010000-ffff", "20261109-010000-0000"] {
            assert_eq!(load(&sessions.join(format!("{id}.json"))).unwrap().0.id(), id);
        }
    }
}
