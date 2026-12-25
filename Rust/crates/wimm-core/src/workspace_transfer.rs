//! The secretary's workspace between the Mac and an iPhone that makes passes itself (`docs/Secretary_On_iPhone.md`):
//! what both sides share, and the Mac's side. The Mac sends its workspace as one archive (`export`), the iPhone works
//! on its copy (`phone_copy`), and what its passes changed comes back as a second archive (`install`).
//!
//! Neither side merges texts: a result goes in only while the Mac's files are a version that the iPhone started from
//! or made itself. What Swift did, recorded before this replaced it, is in `tests/swift_workspace.json`.
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, Local};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::archive::decompressed;
use crate::comments::{threads, Thread};
use crate::document::sorted;
use crate::marking::set_marks;
use crate::marks::{self, Mark, Marks};
use crate::prepare::{bytes, bytes_if_any};
use crate::receipts::digest;
use crate::registry::{self, Registry};
use crate::registry_edit::{pretty, snapshot, SNAPSHOT};
use crate::review_queue::QUEUE;
use crate::session::{comments_file, name_in};
use crate::sidecar::write_atomically;
use crate::workspace::{back_up, is_busy, is_run_id, replace, run_id, stamp, RunLock, Workspace};
use crate::workspace_archive::{pack, unpack, Files};
use crate::Store;

/// Names in the archives. They do not depend on the document's own name.
pub(crate) const DOCUMENT: &str = "document.md";
pub(crate) const REGISTRY: &str = "registry.json";
pub(crate) const QUESTIONS: &str = "queue.md";
pub(crate) const PEOPLE: &str = "people.json";
pub(crate) const POLICY: &str = "policy/packet.md";
pub(crate) const EDITS_POLICY: &str = "policy/packet-edits.md";
pub(crate) const MARKS: &str = "marks.json";
pub(crate) const PRICES: &str = "prices.json";
pub(crate) const META: &str = "meta.json";
/// Of a result: the marks that the iPhone's passes set, without the boundary.
pub(crate) const DELTA: &str = "marks-delta.json";
/// What a run did. Its packet stays on the iPhone.
pub(crate) const RUN_FILES: [&str; 5] = ["run.json", "apply-report.json", "packet-edit-report.json", "response.json", "result.json"];

const MOVED_ON: &str = "The document, registry or question queue changed on this Mac after the phone's copy was made.";
const RECORD: &str = "phone-install.json";
const OLD_QUEUE: &str = "review_queue-before.md";
/// In the install's folder until everything is in its place.
const ARCHIVE: &str = "phone-result.wsa";

pub(crate) fn people(document: &Path) -> PathBuf {
    document.with_extension("people.json")
}

pub(crate) fn prices(store: &Store) -> PathBuf {
    store.base_dir().join("config/model_prices.json")
}

/// The three files that a pass rewrites. Two workspaces of one version hold the same.
pub(crate) struct Texts {
    pub(crate) document: Vec<u8>,
    pub(crate) registry: Vec<u8>,
    /// Empty when there is none.
    pub(crate) queue: Vec<u8>,
}

impl Texts {
    pub(crate) fn read(document: &Path, root: &Path) -> Result<Texts, String> {
        Ok(Texts { document: bytes(document)?, registry: bytes(&registry::path(document))?, queue: bytes_if_any(&root.join(QUEUE))? })
    }

    pub(crate) fn version(&self) -> String {
        digest([&self.document, &self.registry, &self.queue].map(|text| digest(text)).join("\n").as_bytes())
    }

    /// The document goes last: it is what others watch.
    pub(crate) fn write(&self, document: &Path, root: &Path) -> Result<(), String> {
        let failed = |error: io::Error| format!("The workspace could not be written ({error}).");
        replace(&registry::path(document), &self.registry).map_err(failed)?;
        let queue = root.join(QUEUE);
        if !self.queue.is_empty() || queue.exists() {
            replace(&queue, &self.queue).map_err(failed)?;
        }
        replace(document, &self.document).map_err(failed)
    }
}

// MARK: - What was sent and received

/// `SecretarySync/ledger.json`: what this device last sent, and on the Mac which results it has dealt with. When it is
/// lost, things are sent and looked at once more.
#[derive(Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Ledger {
    #[serde(skip_serializing_if = "Option::is_none")]
    workspace_stamp: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    workspace_archive: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) result_archive: Option<String>,
    /// Of the result last sent: while it stands, the archive is not made again.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) result_chain: Option<String>,
    /// By the archive's hash: `installed`, or why not.
    #[serde(default)]
    results: BTreeMap<String, String>,
}

impl Ledger {
    fn file(store: &Store) -> PathBuf {
        store.base_dir().join("SecretarySync/ledger.json")
    }

    pub(crate) fn read(store: &Store) -> Ledger {
        fs::read(Ledger::file(store)).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default()
    }

    pub(crate) fn save(&self, store: &Store) -> Result<(), String> {
        let file = Ledger::file(store);
        let written = fs::create_dir_all(file.parent().unwrap_or(&file)).and_then(|()| write_atomically(&file, pretty(&json!(self), 0).as_bytes(), None));
        written.map_err(|error| format!("The secretary's sync ledger could not be saved ({error})."))
    }

    fn settle(&mut self, store: &Store, result: &str, outcome: &str) -> Result<(), String> {
        // The cloud holds one result at a time.
        if self.results.len() >= 20 {
            self.results.clear();
        }
        self.results.insert(result.into(), outcome.into());
        self.save(store)
    }
}

// MARK: - To the iPhone

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Export {
    document: PathBuf,
    /// Where the archive is put.
    to: PathBuf,
}

/// Everything that a pass reads, in one archive. `unchanged`: it is what was sent last. `nothing`: a run holds the
/// workspace, it is changing right now, or it has no rules for a packet; the next sync asks again.
pub fn export(store: &Store, asked: &Export) -> Result<Value, String> {
    let (workspace, document) = (Workspace::of(&asked.document)?, asked.document.as_path());
    let at = |path: &str| workspace.root.join(path);
    let sources = [
        (DOCUMENT, document.to_path_buf()), (REGISTRY, registry::path(document)), (QUESTIONS, at(QUEUE)), (PEOPLE, people(document)),
        (POLICY, at("secretary/protocol/packet.md")), (EDITS_POLICY, at("secretary/protocol/packet-edits.md")),
        (MARKS, marks::directory(store).join("marks.json")), (PRICES, prices(store)), ("threads", comments_file(&workspace)),
    ];
    // Sizes and times: while they stand, nothing is read again.
    let stamp = || {
        let of = |(name, path): &(&str, PathBuf)| match fs::metadata(path) {
            Ok(file) => format!("{name}:{}:{}.{}", file.len(), file.mtime(), file.mtime_nsec()),
            Err(_) => format!("{name}:-"),
        };
        sources.iter().map(of).collect::<Vec<_>>().join("|")
    };
    let (before, mut ledger) = (stamp(), Ledger::read(store));
    if ledger.workspace_stamp.as_ref() == Some(&before) {
        return Ok(json!({"unchanged":true}));
    }
    let nothing = || Ok(json!({"nothing":true}));
    if is_busy(&workspace.runs()) {
        return nothing();
    }
    mend(store, &workspace, document)?;
    // Marks that cannot be read never replace the good copy that the iPhone works with.
    Marks::read(store)?;
    let mut files = Files::new();
    for (name, path) in &sources[..sources.len() - 1] {
        match fs::read(path) {
            Ok(bytes) => drop(files.insert(name.to_string(), bytes)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            // One that is left out would look as if there were none.
            Err(error) => return Err(format!("{name} could not be read ({error}).")),
        }
    }
    let has = |name: &str| files.contains_key(name);
    if !has(DOCUMENT) || !has(REGISTRY) || !(has(POLICY) || has(EDITS_POLICY)) {
        return nothing();
    }
    let texts = Texts { document: files[DOCUMENT].clone(), registry: files[REGISTRY].clone(), queue: files.get(QUESTIONS).cloned().unwrap_or_default() };
    let open = threads(&bytes_if_any(&comments_file(&workspace))?, &name_in(&workspace, document)).iter().filter(|thread| Thread::is_open(thread)).count();
    let name = document.file_name().unwrap_or_default().to_string_lossy();
    files.insert(META.into(), sorted(&json!({"documentName":name, "openThreads":open})).into_bytes());
    if is_busy(&workspace.runs()) || stamp() != before {
        return nothing();
    }
    let archive = pack(&files)?;
    let sha256 = digest(&archive);
    if ledger.workspace_archive.as_ref() == Some(&sha256) {
        ledger.workspace_stamp = Some(before);
        ledger.save(store)?;
        return Ok(json!({"unchanged":true}));
    }
    fs::write(&asked.to, &archive).map_err(|error| format!("The archive could not be written ({error})."))?;
    Ok(json!({"archive":{"sha256":sha256, "bytes":archive.len(), "detail":{"version":texts.version()}, "stamp":before}}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Published {
    sha256: String,
    stamp: String,
}

/// The archive is in the cloud.
pub fn published(store: &Store, sent: Published) -> Result<(), String> {
    Ledger { workspace_stamp: Some(sent.stamp), workspace_archive: Some(sent.sha256), ..Ledger::read(store) }.save(store)
}

// MARK: - From the iPhone

/// What stands beside the archive in the cloud: the Mac's version that the iPhone started from, and the version after
/// each of its passes, oldest first.
struct Origin {
    base: Option<String>,
    chain: Vec<String>,
}

impl Origin {
    fn of(detail: &HashMap<String, String>) -> Origin {
        let chain = detail.get("chain").map_or("", String::as_str).split(',').filter(|version| !version.is_empty());
        Origin { base: detail.get("base").cloned(), chain: chain.map(String::from).collect() }
    }

    fn is_last(&self, version: &str) -> bool {
        self.chain.last().is_some_and(|last| last == version)
    }

    /// Whether the result can go on top of `version`.
    fn follows(&self, version: &str) -> bool {
        self.base.as_deref() == Some(version) || self.chain.iter().rev().skip(1).any(|earlier| earlier == version)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Offered {
    document: PathBuf,
    /// Of the archive.
    sha256: String,
    detail: HashMap<String, String>,
}

/// Whether a result is worth its download: `known`, `rejected` with the reason, or `wanted`. Each is judged once.
pub fn offered(store: &Store, asked: &Offered) -> Result<Value, String> {
    let mut ledger = Ledger::read(store);
    if ledger.results.contains_key(&asked.sha256) {
        return Ok(json!({"known":true}));
    }
    let (workspace, origin) = (Workspace::of(&asked.document)?, Origin::of(&asked.detail));
    mend(store, &workspace, &asked.document)?;
    let version = Texts::read(&asked.document, &workspace.root)?.version();
    if !origin.is_last(&version) && !origin.follows(&version) {
        ledger.settle(store, &asked.sha256, MOVED_ON)?;
        return Ok(json!({"rejected":MOVED_ON}));
    }
    // Without them `install` refuses.
    Marks::read(store)?;
    Ok(json!({"wanted":true}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Install {
    result: Offered,
    archive: PathBuf,
}

/// Puts the iPhone's document, registry and queue in the place of the Mac's, adds its marks and what its runs left.
/// Everything is checked before anything is written.
pub fn install(store: &Store, asked: &Install, now: DateTime<FixedOffset>, tag: &str) -> Result<Value, String> {
    let archive = bytes(&asked.archive)?;
    if digest(&archive) != asked.result.sha256 {
        return Err("The phone's secretary result came damaged; it is fetched again.".into());
    }
    let answer = installed(store, &asked.result, &archive, now, tag)?;
    Ledger::read(store).settle(store, &asked.result.sha256, answer["rejected"].as_str().unwrap_or("installed"))?;
    Ok(answer)
}

fn installed(store: &Store, asked: &Offered, archive: &[u8], now: DateTime<FixedOffset>, tag: &str) -> Result<Value, String> {
    let mut files = unpack(archive)?;
    let (workspace, document, origin) = (Workspace::of(&asked.document)?, asked.document.as_path(), Origin::of(&asked.detail));
    let queue = files.remove(QUESTIONS).unwrap_or_default();
    let (Some(text), Some(registry), Some(delta), false) = (files.remove(DOCUMENT), files.remove(REGISTRY), files.get(DELTA), origin.chain.is_empty()) else {
        return Err("The phone's secretary result is incomplete.".into());
    };
    let next = Texts { document: text, registry, queue };
    let version = next.version();
    if !origin.is_last(&version) {
        return Err("The phone's secretary result does not match its description.".into());
    }
    if next.document.is_empty() || std::str::from_utf8(&next.document).is_err() {
        return Err("The phone's secretary result holds no readable document.".into());
    }
    Registry::parse(&next.registry)?.check_counts()?;
    let delta = marks_of(delta)?;
    Marks::read(store)?;

    let _lock = RunLock::acquire(&workspace.runs(), "phone-result")?;
    repair(store, &workspace, document)?;
    let current = Texts::read(document, &workspace.root)?;
    let base = current.version();
    let runs = runs_in(&files);
    if base == version {
        // The ledger was lost, or the install was cut off after the document.
        finish(store, &workspace, &files)?;
        return Ok(json!({"already":true}));
    }
    if !origin.follows(&base) {
        return Ok(json!({"rejected":MOVED_ON}));
    }
    let failed = |error: io::Error| format!("The phone's result was not installed ({error}).");
    let backup = back_up(document, &current.document, &workspace.root, now).map_err(failed)?;
    let folder = workspace.runs().join(format!("phone-install-{}", run_id(now, tag)));
    fs::create_dir_all(&folder).map_err(failed)?;
    snapshot(&current.registry, &folder).map_err(failed)?;
    if workspace.root.join(QUEUE).exists() {
        write_atomically(&folder.join(OLD_QUEUE), &current.queue, None).map_err(failed)?;
    }
    write_atomically(&folder.join(ARCHIVE), archive, None).map_err(failed)?;
    let change = |before: &[u8], after: &[u8]| json!([digest(before), digest(after)]);
    let mut record = json!({
        "state":"started", "installed_at":stamp(now), "base":base, "final":version, "runs":runs, "marks":delta.len(), "backup":backup,
        "document":change(&current.document, &next.document), "registry":change(&current.registry, &next.registry), "queue":change(&current.queue, &next.queue),
    });
    save(&folder, &record)?;
    next.write(document, &workspace.root)?;
    finish(store, &workspace, &files)?;
    record["state"] = json!("installed");
    save(&folder, &record)?;
    Ok(json!({"installed":{"runs":runs, "backup":backup}}))
}

/// The marks that the iPhone's passes set, each with its time.
fn marks_of(delta: &[u8]) -> Result<Vec<(String, Value, DateTime<Local>)>, String> {
    let unreadable = |error| format!("The phone's marks cannot be read ({error}).");
    let delta: Map<String, Value> = serde_json::from_slice(delta).map_err(unreadable)?;
    let timed = |(file, mark): (String, Value)| {
        let at = Mark::deserialize(&mark).map_err(unreadable)?.marked_at;
        Ok((file, mark, at))
    };
    delta.into_iter().map(timed).collect()
}

/// What follows the document: the reports of the runs and the marks. A mark that was set here later stays.
fn finish(store: &Store, workspace: &Workspace, files: &Files) -> Result<(), String> {
    keep_runs(workspace, files)?;
    let (delta, known) = (marks_of(files.get(DELTA).map_or(b"{}", Vec::as_slice))?, Marks::read(store)?);
    let news = delta.into_iter().filter(|(file, _, at)| known.of_file(file).is_none_or(|mark| mark.marked_at <= *at));
    set_marks(store, news.map(|(file, mark, _)| (file, mark)).collect())
}

fn save(folder: &Path, record: &Value) -> Result<(), String> {
    write_atomically(&folder.join(RECORD), pretty(record, 0).as_bytes(), None).map_err(|error| format!("The record of the install could not be saved ({error})."))?;
    if record["state"] != "started" {
        let _ = fs::remove_file(folder.join(ARCHIVE));
    }
    Ok(())
}

/// The newest install that did not come to its end.
fn started(workspace: &Workspace) -> Result<Option<(PathBuf, Value)>, String> {
    let entries = match fs::read_dir(workspace.runs()) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        entries => entries.map_err(|error| format!("The runs cannot be listed ({error})."))?,
    };
    let is_install = |folder: &PathBuf| folder.file_name().and_then(|name| name.to_str()).is_some_and(|name| name.starts_with("phone-install-"));
    let newest = entries.flatten().map(|entry| entry.path()).filter(is_install).max();
    let record = newest.and_then(|folder| Some((serde_json::from_slice::<Value>(&fs::read(folder.join(RECORD)).ok()?).ok()?, folder)));
    Ok(record.filter(|(record, _)| record["state"] == "started").map(|(record, folder)| (folder, record)))
}

fn mend(store: &Store, workspace: &Workspace, document: &Path) -> Result<(), String> {
    if started(workspace)?.is_none() {
        return Ok(());
    }
    let _lock = RunLock::acquire(&workspace.runs(), "phone-result")?;
    repair(store, workspace, document)
}

/// Finishes an install that was cut off after the document, and takes back one that did not come so far: registry and
/// queue as they were. The caller holds the run lock. What somebody else has changed since is not touched.
fn repair(store: &Store, workspace: &Workspace, document: &Path) -> Result<(), String> {
    let Some((folder, mut record)) = started(workspace)? else { return Ok(()) };
    let now = Texts::read(document, &workspace.root)?;
    let is = |name: &str, text: &[u8], at: usize| record[name][at] == digest(text);
    let is_either = |name: &str, text: &[u8]| is(name, text, 0) || is(name, text, 1);
    record["state"] = if now.version() == record["final"] {
        finish(store, workspace, &unpack(&bytes(&folder.join(ARCHIVE))?)?)?;
        json!("installed")
    } else if is("document", &now.document, 0) && is_either("registry", &now.registry) && is_either("queue", &now.queue) {
        let queue = bytes_if_any(&folder.join(OLD_QUEUE))?;
        let before = Texts { registry: decompressed(&bytes(&folder.join(SNAPSHOT))?, None)?, queue, document: now.document };
        if before.version() != record["base"] {
            return Err("An install of the phone's result was cut off, and the copies made before it are damaged.".into());
        }
        before.write(document, &workspace.root)?;
        json!("taken back")
    } else {
        json!("left as it was")
    };
    save(&folder, &record)
}

/// The run and the file that a name in an archive stands for.
fn run_file(path: &str) -> Option<(&str, &str)> {
    let (run, file) = path.strip_prefix("runs/")?.split_once('/')?;
    (is_run_id(run) && RUN_FILES.contains(&file)).then_some((run, file))
}

fn runs_in(files: &Files) -> Vec<&str> {
    let mut runs: Vec<&str> = files.keys().filter_map(|path| Some(run_file(path)?.0)).collect();
    runs.dedup();
    runs
}

/// A file that is there already stays.
fn keep_runs(workspace: &Workspace, files: &Files) -> Result<(), String> {
    for (path, bytes) in files {
        let Some((run, file)) = run_file(path) else { continue };
        let folder = workspace.runs().join(run);
        if folder.join(file).exists() {
            continue;
        }
        let written = fs::create_dir_all(&folder).and_then(|()| write_atomically(&folder.join(file), bytes, None));
        written.map_err(|error| format!("The phone's run {run} could not be kept ({error})."))?;
    }
    Ok(())
}
