//! The iPhone's copy of the secretary's workspace, `<library>/SecretaryWorkspace` (`docs/Secretary_On_iPhone.md`): the
//! Mac's files laid out as a workspace, so a pass here is the same as there. The versions that its passes made are kept
//! as a chain, and the last one goes back to the Mac (`workspace_transfer`).
//!
//! `state.json` says which version the copy is. It names a pass before the model is asked, and until that pass is
//! settled the files from before it lie in `before/`: iOS may end the app at any moment.
use std::collections::{BTreeSet, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use chrono::{DateTime, FixedOffset, Local};
use serde::{Deserialize, Serialize, Serializer};
use serde_json::{json, Map, Value};
use uuid::Uuid;

use crate::conversation::{session, Asker, Model, Session};
use crate::identity::iso8601;
use crate::marking::replace_marks;
use crate::marks::{self, Marks};
use crate::prepare::{bytes, bytes_if_any, Refusal};
use crate::receipts::digest;
use crate::registry::{self, Registry};
use crate::registry_edit::{pretty, SNAPSHOT};
use crate::review_queue::QUEUE;
use crate::session::{collect, prepare, Prepare};
use crate::sidecar::write_atomically;
use crate::workspace::{back_up, is_run_id};
use crate::workspace_archive::{pack, unpack, Files};
use crate::workspace_transfer::{
    people, prices, Ledger, Texts, DELTA, DOCUMENT, EDITS_POLICY, MARKS, META, PEOPLE, POLICY, PRICES, QUESTIONS, REGISTRY, RUN_FILES,
};
use crate::Store;

const NO_WORKSPACE: &str = "The secretary workspace has not arrived from the Mac yet.";
const BUSY: &str = "A secretary pass is running.";
const RECORDINGS: &str = "../Recordings";
/// Every pass backs the document up first.
const KEPT_BACKUPS: usize = 5;
const KEPT_RUNS: usize = 2;
const KEPT_SESSIONS: usize = 3;

fn damaged(what: &str) -> String {
    format!("The secretary workspace from the Mac is unusable: {what}.")
}

fn failed(error: io::Error) -> String {
    format!("The secretary's copy could not be written ({error}).")
}

// MARK: - Its state

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct State {
    document_name: String,
    /// The Mac's version that the copy was made from, and the hash of that archive.
    base: String,
    base_archive: String,
    #[serde(serialize_with = "to_second", deserialize_with = "marks::date")]
    adopted_at: DateTime<Local>,
    open_threads: usize,
    steps: Vec<Step>,
    /// Passes that were made for nothing. Shown once.
    dropped_passes: usize,
    /// `state.json` could not be read, so passes may have gone with it. Shown once.
    #[serde(skip_serializing_if = "Option::is_none")]
    state_lost: Option<bool>,
    /// A pass that nobody has settled yet.
    #[serde(skip_serializing_if = "Option::is_none")]
    running: Option<String>,
    /// The files are no version that is known here: only a new copy from the Mac helps.
    #[serde(skip_serializing_if = "Option::is_none")]
    damaged: Option<bool>,
    #[serde(flatten)]
    rest: Map<String, Value>,
}

/// A pass that changed the copy and is not on the Mac yet.
#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Step {
    #[serde(rename = "runID")]
    run_id: String,
    /// After the pass.
    version: String,
    #[serde(serialize_with = "to_second", deserialize_with = "marks::date")]
    finished_at: DateTime<Local>,
    #[serde(rename = "costUSD", skip_serializing_if = "Option::is_none")]
    cost_usd: Option<f64>,
    summary: String,
    used: usize,
    reviewed: usize,
}

fn to_second<S: Serializer>(date: &DateTime<Local>, to: S) -> Result<S::Ok, S::Error> {
    to.serialize_str(&iso8601(*date))
}

impl State {
    /// What the files should be.
    fn version(&self) -> &str {
        self.steps.last().map_or(&self.base, |step| &step.version)
    }

    fn chain(&self) -> String {
        self.steps.iter().map(|step| step.version.as_str()).collect::<Vec<_>>().join(",")
    }
}

/// What an archive from the Mac means for the copy.
#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Decision {
    /// Nothing new.
    Current,
    /// The Mac has not caught up with the passes made here.
    Ahead,
    Adopt,
    /// The Mac's files changed by themselves, or nobody knows what this copy is: the archive replaces it and its
    /// passes, after a backup.
    Conflict,
}

struct Copy<'a> {
    store: &'a Store,
    root: PathBuf,
}

static TURNS: Mutex<BTreeSet<PathBuf>> = Mutex::new(BTreeSet::new());
static STATE: Mutex<()> = Mutex::new(());

fn hold<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// One pass or one adoption at a time. No other process works on the copy.
struct Turn(PathBuf);

impl Drop for Turn {
    fn drop(&mut self) {
        hold(&TURNS).remove(&self.0);
    }
}

impl Copy<'_> {
    fn of(store: &Store) -> Copy<'_> {
        Copy { store, root: store.base_dir().join("SecretaryWorkspace") }
    }

    fn turn(&self) -> Option<Turn> {
        if !hold(&TURNS).insert(self.root.clone()) {
            return None;
        }
        // Whoever left it is not there any more.
        let _ = fs::remove_file(self.runs().join(".lock"));
        Some(Turn(self.root.clone()))
    }

    fn runs(&self) -> PathBuf {
        self.root.join("secretary/runs")
    }

    fn before(&self) -> PathBuf {
        self.root.join("before")
    }

    fn document(&self, state: &State) -> PathBuf {
        self.root.join("docs").join(&state.document_name)
    }

    /// `None` only while there is no such file.
    fn state(&self) -> Result<Option<State>, String> {
        let file = self.root.join("state.json");
        let unreadable = |error: String| damaged(&format!("its state cannot be read ({error})"));
        match fs::read(&file) {
            Ok(bytes) => serde_json::from_slice(&bytes).map(Some).map_err(|error| unreadable(error.to_string())),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(unreadable(error.to_string())),
        }
    }

    fn save(&self, state: &State) -> Result<(), String> {
        write_atomically(&self.root.join("state.json"), pretty(&json!(state), 0).as_bytes(), None).map_err(failed)
    }

    /// Changes the state as it is on disk now.
    fn change(&self, change: impl FnOnce(&mut State)) -> Result<Option<State>, String> {
        let _lock = hold(&STATE);
        let Some(mut state) = self.state()? else { return Ok(None) };
        change(&mut state);
        self.save(&state)?;
        Ok(Some(state))
    }

    /// Of the files as they are. Of one that is gone too: that is no version that is known here.
    fn version(&self, state: &State) -> Result<String, String> {
        let document = self.document(state);
        let texts = Texts {
            document: bytes_if_any(&document)?, registry: bytes_if_any(&registry::path(&document))?, queue: bytes_if_any(&self.root.join(QUEUE))?,
        };
        Ok(texts.version())
    }

    /// The marks that the copy started from. Without them every old mark would travel as new and replace newer ones
    /// on the Mac.
    fn base_marks(&self) -> Result<Map<String, Value>, String> {
        let marks = fs::read(self.root.join("base-marks.json")).ok().and_then(|bytes| marks_in(&bytes));
        marks.ok_or_else(|| damaged("the marks it started from are unreadable"))
    }

    // MARK: - After a pass

    /// The state once the last pass is settled. The caller has the turn.
    fn settled(&self) -> Result<Option<State>, String> {
        let Some(state) = self.state()? else { return Ok(None) };
        let Some(run) = state.running.clone() else { return Ok(Some(state)) };
        let version = self.version(&state)?;
        let folder = self.runs().join(&run);
        let file = |name: &str| fs::read(folder.join(name)).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok()).unwrap_or_default();
        // Written after everything else.
        let record = file("run.json");
        let (mut step, mut is_lost, mut is_damaged) = (None, false, false);
        if version != state.version() {
            if record["result"].is_object() {
                let report = file("apply-report.json");
                let count = |name: &str| report[name].as_array().map_or(0, Vec::len);
                let finished = record["finished_at"].as_str().and_then(|at| DateTime::parse_from_rfc3339(at).ok());
                step = Some(Step {
                    run_id: run, version, finished_at: finished.map_or_else(Local::now, |at| at.with_timezone(&Local)),
                    cost_usd: record["cost_usd"].as_f64(), summary: record["result"]["summary"].as_str().unwrap_or_default().into(),
                    used: count("used_sources"), reviewed: count("reviewed_sources"),
                });
            } else {
                // It stopped between two writes, or before the marks: then a note would be written down and still wait.
                is_lost = true;
                is_damaged = !self.put_back(&state)?;
            }
        }
        let state = self.change(|state| {
            state.running = None;
            state.steps.extend(step);
            state.dropped_passes += usize::from(is_lost);
            if is_damaged {
                state.damaged = Some(true);
            }
        })?;
        let _ = fs::remove_dir_all(self.before());
        Ok(state)
    }

    /// Everything that a pass changes, as it is now.
    fn keep(&self, state: &State) -> Result<(), String> {
        let (before, document) = (self.before(), self.document(state));
        let _ = fs::remove_dir_all(&before);
        fs::create_dir_all(&before).map_err(failed)?;
        for (from, name) in [
            (document.clone(), DOCUMENT), (registry::path(&document), REGISTRY), (self.root.join(QUEUE), QUESTIONS),
            (marks::directory(self.store).join("marks.json"), MARKS),
        ] {
            match fs::copy(from, before.join(name)) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(failed(error)),
                _ => {}
            }
        }
        Ok(())
    }

    /// Returns `false` when what was kept is not the version that the state names.
    fn put_back(&self, state: &State) -> Result<bool, String> {
        let at = |name: &str| bytes_if_any(&self.before().join(name));
        let (texts, marks) = (Texts { document: at(DOCUMENT)?, registry: at(REGISTRY)?, queue: at(QUESTIONS)? }, at(MARKS)?);
        if texts.version() != state.version() || marks_in(&marks).is_none() {
            return Ok(false);
        }
        replace_marks(self.store, &marks)?;
        texts.write(&self.document(state), &self.root)?;
        Ok(true)
    }

    // MARK: - From the Mac

    fn decision(&self, archive: &str, version: Option<&str>) -> Decision {
        // Passes may wait in a state that cannot be read, and nothing says which.
        let Ok(state) = self.state() else { return Decision::Conflict };
        let Some(state) = state else { return Decision::Adopt };
        if state.damaged == Some(true) {
            return Decision::Conflict;
        }
        if state.steps.is_empty() {
            // With no pass of its own to lose, a copy whose marks cannot be read is taken from the Mac again.
            let is_whole = archive == state.base_archive && Marks::read(self.store).is_ok() && self.base_marks().is_ok();
            return if is_whole { Decision::Current } else { Decision::Adopt };
        }
        match version {
            // The Mac has everything that was made here.
            Some(version) if version == state.version() => Decision::Adopt,
            Some(version) if version == state.base || state.steps.iter().any(|step| step.version == version) => Decision::Ahead,
            _ => Decision::Conflict,
        }
    }

    fn adopt(&self, files: &Files, sha256: &str, now: DateTime<FixedOffset>) -> Result<Decision, String> {
        let file = |name: &str| files.get(name).ok_or_else(|| damaged("a file is missing"));
        let (document, registry, marks) = (file(DOCUMENT)?, file(REGISTRY)?, file(MARKS)?);
        let meta: Meta = serde_json::from_slice(file(META)?).map_err(|_| damaged("a file is missing"))?;
        let name = meta.document_name;
        if name.contains(['/', '\0']) || name.starts_with('.') || !name.ends_with(".md") || std::str::from_utf8(document).is_err() {
            return Err(damaged("the document is not a Markdown file"));
        }
        let parsed = Registry::parse(registry).and_then(|registry| registry.check_counts().map(|()| registry)).map_err(|reason| damaged(&reason))?;
        marks_in(marks).ok_or_else(|| damaged("the marks are unreadable"))?;
        if !files.contains_key(POLICY) && !files.contains_key(EDITS_POLICY) {
            return Err(damaged("there is no packet policy"));
        }
        let texts = Texts { document: document.clone(), registry: registry.clone(), queue: files.get(QUESTIONS).cloned().unwrap_or_default() };
        let base = texts.version();
        let decision = self.decision(sha256, Some(&base));
        // Passes that the Mac can still install are never written over.
        if !matches!(decision, Decision::Adopt | Decision::Conflict) {
            return Ok(decision);
        }
        let previous = self.state();

        let (docs, rules) = (self.root.join("docs"), self.root.join("secretary/protocol"));
        for folder in [&docs, &rules, &self.runs()] {
            fs::create_dir_all(folder).map_err(failed)?;
        }
        let entries = || -> Result<Vec<PathBuf>, String> { fs::read_dir(&docs).map_err(failed)?.map(|entry| Ok(entry.map_err(failed)?.path())).collect() };
        if decision == Decision::Conflict {
            // By its ending: a state that cannot be read does not name the document.
            for old in entries()?.iter().filter(|path| path.extension().is_some_and(|ending| ending == "md")) {
                back_up(old, &bytes(old)?, &self.root, now).map_err(failed)?;
            }
        }
        // The state goes first: a copy half written is no workspace until it is whole again.
        let state_file = self.root.join("state.json");
        let gone = if previous.is_err() {
            let tag = &Uuid::new_v4().simple().to_string().to_uppercase()[..8];
            fs::rename(&state_file, self.root.join(format!("state.json.unreadable-{tag}")))
        } else {
            remove(&state_file)
        };
        gone.map_err(failed)?;
        let _ = fs::remove_dir_all(self.before());
        for old in entries()?.iter().filter(|path| path.file_name().is_some_and(|name| name != ".backups")) {
            if old.is_dir() { fs::remove_dir_all(old) } else { fs::remove_file(old) }.map_err(failed)?;
        }
        let document = docs.join(&name);
        let place = |name: &str, path: &Path| match files.get(name) {
            Some(bytes) => write_atomically(path, bytes, None).map_err(failed),
            None => remove(path).map_err(failed),
        };
        place(DOCUMENT, &document)?;
        place(REGISTRY, &registry::path(&document))?;
        place(PEOPLE, &people(&document))?;
        place(QUESTIONS, &self.root.join(QUEUE))?;
        place(POLICY, &rules.join("packet.md"))?;
        place(EDITS_POLICY, &rules.join("packet-edits.md"))?;
        // An archive without prices keeps the ones that are here.
        if files.contains_key(PRICES) {
            let prices = prices(self.store);
            fs::create_dir_all(prices.parent().unwrap_or(&prices)).map_err(failed)?;
            place(PRICES, &prices)?;
        }
        replace_marks(self.store, marks)?;
        place(MARKS, &self.root.join("base-marks.json"))?;
        self.link_recordings()?;

        let (is_lost, previous) = (previous.is_err(), previous.ok().flatten());
        let mut dropped = previous.as_ref().map_or(0, |state| state.dropped_passes);
        if decision == Decision::Conflict {
            // The Mac may have installed them and gone on.
            let batches = parsed.root.get("batches").and_then(Value::as_array);
            let known: HashSet<&str> = batches.into_iter().flatten().filter_map(|batch| batch["run_id"].as_str()).collect();
            dropped += previous.iter().flat_map(|state| &state.steps).filter(|step| !known.contains(step.run_id.as_str())).count();
        }
        self.save(&State {
            document_name: name, base, base_archive: sha256.into(), adopted_at: now.with_timezone(&Local), open_threads: meta.open_threads,
            steps: Vec::new(), dropped_passes: dropped, state_lost: if is_lost { Some(true) } else { previous.and_then(|state| state.state_lost) },
            running: None, damaged: None, rest: Map::new(),
        })?;
        Ok(decision)
    }

    /// The registry names notes as `../recordings/<file>`, so that entry is the library itself. The link is relative:
    /// iOS may move the library as a whole.
    fn link_recordings(&self) -> Result<(), String> {
        let link = self.root.join("recordings");
        match fs::symlink_metadata(&link) {
            Ok(entry) if !entry.is_symlink() => return Err(damaged("recordings is not a link")),
            Ok(_) if fs::read_link(&link).is_ok_and(|to| to == Path::new(RECORDINGS)) => return Ok(()),
            Ok(_) => fs::remove_file(&link).map_err(failed)?,
            Err(_) => {}
        }
        fs::create_dir_all(self.store.recordings_dir()).map_err(failed)?;
        std::os::unix::fs::symlink(RECORDINGS, &link).map_err(failed)
    }

    // MARK: - Room

    /// The pages of a packet and old sessions are heavy and of no use after their pass. The reports for the Mac stay.
    fn clean_up(&self, state: &State) {
        let listed = |folder: PathBuf, is_one: fn(&str) -> bool| {
            let entries = fs::read_dir(folder).into_iter().flatten().flatten().map(|entry| entry.path());
            let mut paths: Vec<PathBuf> = entries.filter(|path| path.file_name().and_then(|name| name.to_str()).is_some_and(is_one)).collect();
            paths.sort();
            paths
        };
        let older = |paths: Vec<PathBuf>, kept: usize| {
            let count = paths.len().saturating_sub(kept);
            paths.into_iter().take(count).collect::<Vec<_>>()
        };
        for run in older(listed(self.runs(), is_run_id), KEPT_RUNS) {
            let _ = fs::remove_dir_all(run.join("export"));
            let _ = fs::remove_file(run.join(SNAPSHOT));
        }
        let backups = self.document(state).with_file_name(".backups");
        for backup in older(listed(backups, |_| true), KEPT_BACKUPS) {
            let _ = fs::remove_file(backup);
        }
        let sessions = marks::directory(self.store).join("SecretaryFileSessions");
        let old = older(listed(sessions, |name| name.ends_with(".json") && !name.starts_with('.')), KEPT_SESSIONS);
        if !old.is_empty() {
            old.iter().for_each(|session| drop(fs::remove_file(session)));
            let _ = collect(self.store);
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Meta {
    document_name: String,
    open_threads: usize,
}

/// `None` when Swift or this program could not read them.
fn marks_in(bytes: &[u8]) -> Option<Map<String, Value>> {
    marks::parse(bytes).ok()?;
    match serde_json::from_slice::<Value>(bytes).ok()?["marks"].take() {
        Value::Object(marks) => Some(marks),
        _ => None,
    }
}

fn remove(file: &Path) -> io::Result<()> {
    match fs::remove_file(file) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

// MARK: - For the app

/// What the screen shows. `null` while there is no copy, or none that can be read.
pub fn state(store: &Store) -> Value {
    let copy = Copy::of(store);
    let Ok(Some(state)) = copy.state() else { return Value::Null };
    json!({
        "document":copy.document(&state), "adopted_at":state.adopted_at.timestamp_millis(), "unsent_passes":state.steps.len(),
        "dropped_passes":state.dropped_passes, "state_lost":state.state_lost == Some(true), "open_threads":state.open_threads,
    })
}

/// The document and the questions while they are newer than what the Mac sent, else `null`.
pub fn texts(store: &Store) -> Value {
    let copy = Copy::of(store);
    let Some(state) = copy.state().ok().flatten().filter(|state| !state.steps.is_empty()) else { return Value::Null };
    let text = |path: &Path| fs::read_to_string(path).ok();
    text(&copy.document(&state)).map_or(Value::Null, |document| json!({"document":document, "queue":text(&copy.root.join(QUEUE))}))
}

/// The user has read that passes were lost.
pub fn acknowledge(store: &Store) -> Result<(), String> {
    Copy::of(store).change(|state| (state.dropped_passes, state.state_lost) = (0, None)).map(drop)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Offered {
    /// Of the archive.
    sha256: String,
    version: Option<String>,
}

/// Whether the Mac's archive is worth its download.
pub fn offered(store: &Store, asked: &Offered) -> Result<Value, String> {
    let copy = Copy::of(store);
    let decision = match copy.turn() {
        Some(_turn) => {
            // What cannot be read is the decision's to judge.
            if copy.state().is_ok() {
                copy.settled()?;
            }
            copy.decision(&asked.sha256, asked.version.as_deref())
        }
        // Asked again at the next sync.
        None => Decision::Current,
    };
    Ok(json!({"decision":decision}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Adopt {
    archive: PathBuf,
    sha256: String,
}

/// Replaces the copy with the Mac's archive, if that is still the decision.
pub fn adopt(store: &Store, asked: &Adopt, now: DateTime<FixedOffset>) -> Result<Value, String> {
    let copy = Copy::of(store);
    let _turn = copy.turn().ok_or(BUSY)?;
    let archive = bytes(&asked.archive)?;
    if digest(&archive) != asked.sha256 {
        return Err("The secretary workspace came damaged; it is fetched again.".into());
    }
    Ok(json!({"decision":copy.adopt(&unpack(&archive)?, &asked.sha256, now)?}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Collected {
    /// Where the archive is put.
    to: PathBuf,
}

/// What the passes made here changed, for the Mac to install. `nothing`: there is none, it was sent, or a pass runs.
pub fn result(store: &Store, asked: &Collected) -> Result<Value, String> {
    let (copy, nothing) = (Copy::of(store), || Ok(json!({"nothing":true})));
    let Some(_turn) = copy.turn() else { return nothing() };
    let Some(state) = copy.settled()?.filter(|state| !state.steps.is_empty() && state.damaged != Some(true)) else { return nothing() };
    let (chain, mut ledger) = (state.chain(), Ledger::read(store));
    if ledger.result_chain.as_ref() == Some(&chain) {
        return nothing();
    }
    // Only marks set here travel, and never the boundary: this library is not the Mac's, and a boundary from here
    // could hide a note that only the Mac has.
    let base = copy.base_marks()?;
    let all = marks::read_bytes(store)?.map(|bytes| marks_in(&bytes).ok_or_else(|| marks::unreadable("it is not a valid marks file")));
    let mut delta = all.transpose()?.unwrap_or_default();
    delta.retain(|file, mark| base.get(file) != Some(mark));
    let document = copy.document(&state);
    let texts = Texts { document: bytes_if_any(&document)?, registry: bytes_if_any(&registry::path(&document))?, queue: bytes_if_any(&copy.root.join(QUEUE))? };
    if texts.version() != state.version() {
        // The next archive from the Mac replaces it.
        copy.change(|state| state.damaged = Some(true))?;
        return Err(damaged("the copy does not match its last pass"));
    }
    let mut files = Files::from([(DOCUMENT.into(), texts.document), (REGISTRY.into(), texts.registry), (DELTA.into(), pretty(&delta.into(), 0).into_bytes())]);
    if copy.root.join(QUEUE).exists() {
        files.insert(QUESTIONS.into(), texts.queue);
    }
    for (step, name) in state.steps.iter().flat_map(|step| RUN_FILES.map(|name| (step, name))) {
        let file = copy.runs().join(&step.run_id).join(name);
        if file.exists() {
            files.insert(format!("runs/{}/{name}", step.run_id), bytes(&file)?);
        }
    }
    let archive = pack(&files)?;
    let sha256 = digest(&archive);
    if ledger.result_archive.as_ref() == Some(&sha256) {
        ledger.result_chain = Some(chain);
        ledger.save(store)?;
        return nothing();
    }
    fs::write(&asked.to, &archive).map_err(failed)?;
    let runs = state.steps.iter().map(|step| step.run_id.as_str()).collect::<Vec<_>>().join(",");
    Ok(json!({"archive":{"sha256":sha256, "bytes":archive.len(), "detail":{"base":state.base, "chain":chain, "runs":runs}}}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sent {
    sha256: String,
    chain: String,
}

/// The result is in the cloud.
pub fn sent(store: &Store, sent: Sent) -> Result<(), String> {
    let mut ledger = Ledger::read(store);
    (ledger.result_archive, ledger.result_chain) = (Some(sent.sha256), Some(sent.chain));
    ledger.save(store)
}

// MARK: - A pass

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pass {
    source_kb: usize,
    pub(crate) model: Model,
}

/// One packet from this library, answered by a model and written into the copy. Only the user starts it.
pub fn pass(store: &Store, asked: Pass, now: DateTime<FixedOffset>, tag: &str, asker: &mut dyn Asker) -> Result<Value, Refusal> {
    let copy = Copy::of(store);
    let _turn = copy.turn().ok_or_else(|| BUSY.to_string())?;
    let state = copy.settled()?.ok_or_else(|| NO_WORKSPACE.to_string())?;
    if state.open_threads > 0 {
        return Err(format!("{} open comment thread(s) wait for the secretary on the Mac first.", state.open_threads).into());
    }
    // A pass that could not be sent to the Mac is not paid for.
    copy.base_marks()?;
    if state.damaged == Some(true) || copy.version(&state)? != state.version() {
        copy.change(|state| state.damaged = Some(true))?;
        return Err(damaged("the copy does not match its last pass").into());
    }
    copy.link_recordings()?;
    let manifest = prepare(store, &Prepare::packet(copy.document(&state), asked.source_kb), now, tag)?;
    let manifest: Value = serde_json::from_str(&manifest).map_err(|error| error.to_string())?;
    let run = manifest["run_id"].as_str().unwrap_or_default().to_string();
    let is_empty = manifest["source_count"].as_u64().unwrap_or(0) == 0 && manifest["oversize_previews"].as_array().is_none_or(Vec::is_empty);
    if is_empty {
        copy.clean_up(&state);
        return Err(Refusal::Nothing);
    }
    copy.keep(&state)?;
    copy.change(|state| state.running = Some(run.clone()))?;
    let answer = session(store, &Session { run, send: true, commit: true, model: asked.model }, now, asker);
    // What could not be settled now is settled before anything else is done with the copy.
    let _ = copy.settled();
    copy.clean_up(&state);
    answer.map_err(Refusal::Because)
}

#[cfg(test)]
mod tests;
