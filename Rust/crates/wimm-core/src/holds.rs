//! What the user decides about single rows of the registry, without a model: `wimm-cli secretary
//! hold` and its options. A hold names an exact file, and no pass reads that note until the user
//! releases it. Status, reading evidence and other flags of a row stay as they are.
//!
//! Without `apply` nothing is written. Swift's answers, recorded before this replaced
//! `SecretaryUserHold`, are in `tests/swift_hold.json`.
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use crate::letters::{nfc, swift_trim};
use crate::marking::move_pass_back;
use crate::registry::{path, percent_decoded, stem, whole, Registry};
use crate::registry_edit::{patched, pretty, snapshot, Author, Updates};
use crate::sidecar::{same_value, write_atomically};
use crate::store::sidecar_path;
use crate::waiting::modified;
use crate::workspace::{berlin_day, run_id, stamp, RunLock, Workspace};
use crate::Store;

type Row = Map<String, Value>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    document: PathBuf,
    action: Action,
    files: Vec<String>,
    #[serde(default)]
    reason: String,
    /// The hold run to undo.
    run: Option<String>,
    apply: bool,
    /// Seconds east of UTC, for the run's name and the times in the rows.
    pub(crate) utc_offset: i32,
}

#[derive(Debug, Deserialize, Clone, Copy, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Action {
    Hold,
    Release,
    /// Corrects the closing reason of a settled row.
    Reason,
    Undo,
    /// Only names the files that `run` held, as the registry names them now.
    Held,
}

#[derive(Debug, Serialize, Default)]
pub struct Report {
    pub run: String,
    pub applied: bool,
    /// The rows that change, each with its file.
    pub held: BTreeMap<String, String>,
    /// There is nothing to change.
    pub already: Vec<String>,
    pub missing: Vec<String>,
    pub ambiguous: Vec<String>,
    /// The rows as they were, from the workspace's folder on.
    pub backup: Option<String>,
}

/// `tag` makes the run's name one of a kind.
pub fn run(store: &Store, asked: &Request, now: DateTime<FixedOffset>, tag: &str) -> Result<Report, String> {
    let workspace = Workspace::of(&asked.document)?;
    let reason = swift_trim(&asked.reason);
    let (name, needs, doing) = match asked.action {
        Action::Hold => ("hold", "A hold needs a reason.", "setting holds; nothing applied"),
        Action::Release => ("release", "A release needs a reason.", "releasing holds; nothing was released"),
        Action::Reason => ("reason", "An amendment needs the new reason.", "amending; nothing applied"),
        Action::Undo => ("unhold", "", "undoing holds; nothing applied"),
        Action::Held => ("held", "", ""),
    };
    if reason.is_empty() && !needs.is_empty() {
        return Err(needs.into());
    }
    let run = format!("{}-{name}", run_id(now, tag));
    let _lock = asked.apply.then(|| RunLock::acquire(&workspace.runs(), &run)).transpose()?;
    let undone = asked.run.as_deref().unwrap_or_default();
    let originals = match asked.action {
        Action::Undo | Action::Held => backup(&workspace, undone)?,
        _ => HashMap::new(),
    };
    let file = path(&asked.document);
    let bytes = read(&file)?;
    let registry = Registry::parse(&bytes)?;

    let day = berlin_day(now);
    let report = Report { run: run.clone(), applied: asked.apply, ..Report::default() };
    let mut plan = Plan { rows: &registry.rows, run: &run, day: &day, stamp: stamp(now), reason, report, updates: Updates::new() };
    match asked.action {
        Action::Hold => plan.hold(&asked.files),
        Action::Release => plan.release(&asked.files),
        Action::Reason => plan.amend(&asked.files),
        Action::Undo => plan.undo(&asked.files, undone, &originals),
        Action::Held => plan.list(&originals),
    }
    let Plan { mut report, updates, .. } = plan;
    if !asked.apply || updates.is_empty() {
        return Ok(report);
    }

    let method = match asked.action {
        Action::Hold => "Wimm set explicit user holds (user_exclusion); no reading or status change".into(),
        Action::Release => "Wimm released explicit user holds at the user's request; no reading or status change".into(),
        Action::Reason => "Wimm corrected a closing reason at the user's request; no reading or status change".into(),
        Action::Undo | Action::Held => format!("Wimm undid user holds of run {undone} for named sources; rows restored from its backup"),
    };
    // `parse` found it to be UTF-8.
    let next = patched(&String::from_utf8_lossy(&bytes), &registry, &updates, &Author { run: &run, day: &day, method: &method })?;
    let mut audit = json!({
        "run_id":run, "registry_sha256":Sha256::digest(&bytes).iter().map(|byte| format!("{byte:02x}")).collect::<String>(),
        "sources":registry.rows.iter().filter(|row| id(row).is_some_and(|id| updates.contains_key(id))).collect::<Vec<_>>(),
    });
    if asked.action == Action::Undo {
        audit["undoes"] = json!(undone);
    }
    let directory = workspace.runs().join(&run);
    let before = format!("registry-before-{name}.json");
    fs::create_dir_all(&directory)
        .and_then(|()| write_atomically(&directory.join(&before), pretty(&audit, 0).as_bytes(), None))
        .and_then(|()| snapshot(&bytes, &directory))
        .map_err(|error| format!("The rows could not be saved first ({error}); nothing applied."))?;
    if asked.action == Action::Release {
        // First: a released note behind a boundary that did not move would never be offered, while
        // a boundary that is too early only makes the next pass look at more notes.
        let notes = workspace.root.join("recordings");
        let changed = report.held.values().filter_map(|name| {
            let note = notes.join(name);
            modified(&note).max(modified(&sidecar_path(&note)))
        });
        if let Some(earliest) = changed.min() {
            move_pass_back(store, earliest.into(), "moved back to offer notes released from a user hold", now.into())?;
        }
    }
    if read(&file)? != bytes {
        return Err(format!("Registry changed while {doing}."));
    }
    let mode = fs::metadata(&file).ok().map(|now| now.permissions());
    write_atomically(&file, next.as_bytes(), mode).map_err(|error| format!("The registry was not written ({error})."))?;
    report.backup = Some(format!("secretary/runs/{run}/{before}"));
    Ok(report)
}

struct Plan<'a> {
    rows: &'a [Row],
    run: &'a str,
    day: &'a str,
    stamp: String,
    reason: &'a str,
    report: Report,
    updates: Updates,
}

impl<'a> Plan<'a> {
    /// Only a row whose `path` is the note's sidecar can be held. It takes over the file's name.
    fn hold(&mut self, files: &[String]) {
        let mut by_sidecar: HashMap<String, Vec<&'a Row>> = HashMap::new();
        for row in self.rows {
            let sidecar = text(row, "path").and_then(percent_decoded);
            let base = sidecar.as_deref().and_then(|path| path.strip_prefix("../recordings/")?.strip_suffix(".meta.json"));
            if let Some(base) = base {
                by_sidecar.entry(nfc(base).into_owned()).or_default().push(row);
            }
        }
        for name in files {
            if name.is_empty() || name.contains('/') {
                self.report.ambiguous.push(name.clone());
                continue;
            }
            let Some(rows) = by_sidecar.get(nfc(stem(name)).as_ref()) else {
                self.report.missing.push(name.clone());
                continue;
            };
            let Some((row, source)) = one(rows).filter(|(_, source)| !self.updates.contains_key(*source)) else {
                self.report.ambiguous.push(name.clone());
                continue;
            };
            if is_active(row) {
                self.report.already.push(source.into());
                continue;
            }
            let mut held = row.clone();
            held.insert("user_exclusion".into(), json!({
                "active":true, "authority":"user", "scope":"source", "resume":"explicit_user_release",
                "reason":self.reason, "created_at":self.stamp, "audit":audit(self.run),
            }));
            if !is_named(row, name) {
                add(&mut held, "media_file_history", json!({
                    "run_id":self.run, "date":self.day, "previous_file":row.get("note_file"), "file":name,
                    "reason":"User hold names this file; the hold matches the exact media file. No reading or status change.",
                }));
                held.insert("note_file".into(), json!(name));
            }
            self.change(source, name, held);
        }
    }

    /// The hold stays in the row, no longer active, for whoever asks later.
    fn release(&mut self, files: &[String]) {
        for (name, row, source) in self.named(files) {
            let Some(mut hold) = row.get("user_exclusion").and_then(Value::as_object).cloned() else {
                self.report.ambiguous.push(name.clone());
                continue;
            };
            if !is_active(row) {
                self.report.already.push(source.into());
                continue;
            }
            hold.insert("active".into(), json!(false));
            hold.insert("released_at".into(), json!(self.stamp));
            hold.insert("release_reason".into(), json!(self.reason));
            let mut released = row.clone();
            released.insert("user_exclusion".into(), Value::Object(hold));
            self.change(source, name, released);
        }
    }

    fn amend(&mut self, files: &[String]) {
        for (name, row, source) in self.named(files) {
            // Only a settled row has a closing reason.
            let is_settled = matches!(text(row, "status"), Some("noise" | "applied"));
            let Some(before) = text(row, "reason").filter(|_| is_settled) else {
                self.report.already.push(source.into());
                continue;
            };
            let mut amended = row.clone();
            add(&mut amended, "reason_history", json!({
                "run_id":self.run, "date":self.day, "previous_reason":before, "note":"Explicit user correction; no reading or status change.",
            }));
            amended.insert("reason".into(), json!(self.reason));
            self.change(source, name, amended);
        }
    }

    /// Back to the row that hold run `run` saved, but only while the row is what the run left.
    fn undo(&mut self, files: &[String], run: &str, originals: &HashMap<String, Row>) {
        for name in files {
            let was_held = |row: &&Row| is_named(row, name) && id(row).is_some_and(|id| originals.contains_key(id));
            let rows: Vec<&'a Row> = self.rows.iter().filter(was_held).collect();
            let Some((row, source)) = one(&rows) else {
                self.report.missing.push(name.clone());
                continue;
            };
            let original = &originals[source];
            let mut left = original.clone();
            let hold = row.get("user_exclusion").filter(|hold| hold.is_object());
            if let Some(hold) = hold {
                left.insert("user_exclusion".into(), hold.clone());
            }
            if !is_named(original, name) {
                left.insert("note_file".into(), json!(name));
                let last = row.get("media_file_history").and_then(Value::as_array).and_then(|list| list.last());
                if let Some(last) = last.filter(|last| last["run_id"] == *run) {
                    add(&mut left, "media_file_history", last.clone());
                }
            }
            let is_of_run = hold.is_some_and(|hold| hold["audit"] == *audit(run));
            if !is_of_run || !same_value(&json!(row), &json!(left)) {
                self.report.ambiguous.push(name.clone());
                continue;
            }
            self.change(source, name, original.clone());
        }
    }

    fn list(&mut self, originals: &HashMap<String, Row>) {
        for row in self.rows {
            if let Some((source, name)) = id(row).filter(|id| originals.contains_key(*id)).zip(text(row, "note_file")) {
                self.report.held.insert(source.into(), name.into());
            }
        }
    }

    /// The files that name one row each, with it. The others go to the report.
    fn named<'f>(&mut self, files: &'f [String]) -> Vec<(&'f String, &'a Row, &'a str)> {
        let mut found = Vec::new();
        for name in files {
            let rows: Vec<&'a Row> = self.rows.iter().filter(|row| is_named(row, name)).collect();
            match one(&rows) {
                Some((row, source)) => found.push((name, row, source)),
                None if rows.is_empty() => self.report.missing.push(name.clone()),
                None => self.report.ambiguous.push(name.clone()),
            }
        }
        found
    }

    fn change(&mut self, source: &str, file: &str, row: Row) {
        self.updates.insert(source.into(), row);
        self.report.held.insert(source.into(), file.into());
    }
}

fn read(file: &Path) -> Result<Vec<u8>, String> {
    let name = file.file_name().unwrap_or_default().to_string_lossy();
    fs::read(file).map_err(|error| format!("registry: {name} could not be read ({error})"))
}

/// The rows as hold run `run` found them, by `source_id`.
fn backup(workspace: &Workspace, run: &str) -> Result<HashMap<String, Row>, String> {
    if !run.ends_with("-hold") || run.contains('/') {
        return Err(format!("Not a hold run: {run}"));
    }
    let bytes = fs::read(workspace.root.join(audit(run))).map_err(|error| format!("No hold backup in {run} ({error})."))?;
    let mut saved: Value = serde_json::from_slice(&bytes).map_err(|error| format!("Hold backup of {run} is malformed: {error}"))?;
    let Value::Array(rows) = saved["sources"].take() else { return Err(format!("No hold backup in {run}.")) };
    let mut originals = HashMap::new();
    for row in rows {
        let row = match row {
            Value::Object(row) => id(&row).map(String::from).zip(Some(row)),
            _ => None,
        };
        let (source, row) = row.ok_or_else(|| format!("Hold backup of {run} is malformed: a row without source_id"))?;
        if originals.insert(source, row).is_some() {
            return Err(format!("Hold backup of {run} is malformed: two rows have one source_id"));
        }
    }
    Ok(originals)
}

/// Where hold run `run` keeps the rows as they were.
fn audit(run: &str) -> String {
    format!("secretary/runs/{run}/registry-before-hold.json")
}

fn text<'r>(row: &'r Row, key: &str) -> Option<&'r str> {
    row.get(key).and_then(Value::as_str)
}

fn id(row: &Row) -> Option<&str> {
    text(row, "source_id")
}

fn is_named(row: &Row, name: &str) -> bool {
    text(row, "note_file").is_some_and(|file| nfc(file) == nfc(name))
}

/// The row and its `source_id` when there is exactly one.
fn one<'r>(rows: &[&'r Row]) -> Option<(&'r Row, &'r str)> {
    let [row] = rows else { return None };
    Some((row, id(row)?))
}

/// Anything but a clear no: a hold with an odd `active` is never taken for a free row.
fn is_active(row: &Row) -> bool {
    let active = row.get("user_exclusion").and_then(Value::as_object).and_then(|hold| hold.get("active"));
    active.is_some_and(|active| !active.is_null() && whole(active) != Some(0))
}

/// Appends to a list in the row, which is made if there is none.
fn add(row: &mut Row, key: &str, entry: Value) {
    match row.get_mut(key) {
        Some(Value::Array(list)) => list.push(entry),
        _ => drop(row.insert(key.into(), json!([entry]))),
    }
}
