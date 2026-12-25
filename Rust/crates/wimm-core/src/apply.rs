//! Writes a checked reply into the workspace: the document, its registry, the review queue, the change log and
//! the marks of the notes it settled. The one writer for a pass of the dispatcher, of a file session and of the
//! iPhone.
//!
//! Everything is made in memory first, so a refusal leaves the library as it was. The order of the writes is
//! chosen for a stop between two of them: the document and the registry are saved first, a new source has its row
//! before the document cites it, and marks come after the text they stand for. An apply that was interrupted is
//! not taken up again.
//!
//! Swift's results, recorded before this replaced `SecretaryPacket.apply` and `SecretaryBookkeeping`, are in
//! `tests/swift_apply.json`.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, Local};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::citation_links;
use crate::identity::iso8601;
use crate::letters::nfc;
use crate::marking::{lock, move_pass_on, set_marks};
use crate::marks::{self, Marks};
use crate::open_items::{journal_line, journaled, places};
use crate::prepare::{bytes, bytes_if_any, flag, id, text, Row};
use crate::reconcile::{audit, removals, Bookkeeping, METHOD};
use crate::registry::{self, Registry};
use crate::registry_edit::{patched, pretty, snapshot, with_rows, Author};
use crate::reply_check::{self, Check, Decision, Report};
use crate::review_queue::{self, QUEUE};
use crate::sent_packet::{Packet, Version, CHANGED};
use crate::sidecar::write_atomically;
use crate::waiting;
use crate::workspace::{back_up, berlin_day, is_locked_for, replace, stamp, Workspace};
use crate::Store;

const CHANGE_LOG: &str = "secretary/change_log.md";
const DOCUMENT: &str = "document";
const QUESTIONS: &str = "review queue";
const LOG: &str = "change log";
const DECISIONS: &str = "registry's decisions";
/// Coverage of a text that the model had, itself or as a copy of another.
pub(crate) const SUPPLIED: [&str; 4] = ["full", "duplicate", "default_status", "fallback_copy"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    /// The reply as it was checked before.
    pub(crate) reply: reply_check::Request,
    /// The run whose lock the caller holds.
    pub(crate) run: String,
    /// By source: what the model was given of each note, as it goes into the run's log.
    pub(crate) receipts: BTreeMap<String, Map<String, Value>>,
    /// What changed in the workspace meanwhile and is not Wimm's. The reply is written and its notes are marked,
    /// but the boundary stays.
    pub(crate) findings: Vec<String>,
    /// Why the boundary moves, for whoever reads the marks.
    pub(crate) comment: String,
}

#[derive(Debug, Serialize)]
pub struct Applied {
    pub report: Report,
    /// `None` when the reply settles nothing: then only its report was written.
    pub result: Option<Outcome>,
    /// The document as it was, from the workspace's folder on.
    pub backup: Option<String>,
    pub bookkeeping: Bookkeeping,
    pub findings: Vec<String>,
    /// Notes that still wait for a pass. Not counted after a finding or a rejected reply.
    pub remaining: Option<usize>,
    /// Milliseconds since 1970.
    pub boundary_before: Option<i64>,
    pub boundary_after: Option<i64>,
    /// The disk refused a write after others were made. Those are in `written`.
    pub stopped: Option<String>,
    pub written: Vec<&'static str>,
}

/// `result.json` in the run's folder.
#[derive(Debug, Serialize)]
pub struct Outcome {
    summary: String,
    reviewed_sources: [String; 0],
    pub(crate) source_decisions: Vec<Decision>,
    changed_files: Vec<String>,
    questions: Vec<String>,
}

pub fn apply(store: &Store, asked: Request, now: DateTime<FixedOffset>) -> Result<Applied, String> {
    let (packet, check) = reply_check::decide(asked.reply)?;
    let workspace = Workspace::of(&packet.path)?;
    if !is_locked_for(&workspace.runs(), &asked.run) {
        return Err(format!("The workspace is not locked for the run {}; nothing applied.", asked.run));
    }
    let directory = workspace.runs().join(&asked.run);
    let run = Run { store, packet: &packet, workspace: &workspace, directory, name: &asked.run, now };
    let plan = &check.plan;
    let is_empty = plan.decisions.is_empty() && plan.edits.is_empty() && plan.questions.is_empty();
    let next = if is_empty { None } else { Some(run.next(&check, &asked.receipts)?) };

    let failed = |error: io::Error| format!("The run's folder could not be written ({error}); nothing applied.");
    fs::create_dir_all(&run.directory).map_err(failed)?;
    // Later passes learn from it what was left, also when nothing was accepted.
    write_atomically(&run.directory.join("packet-edit-report.json"), json(&check.report).as_bytes(), None).map_err(failed)?;
    let boundary = |marks: Result<Marks, String>| marks.ok()?.pass.map(|pass| pass.as_of.timestamp_millis());
    let boundary_before = boundary(Marks::read(store));
    let mut applied = Applied {
        report: check.report, result: None, backup: None, bookkeeping: Bookkeeping::default(), findings: asked.findings,
        remaining: None, boundary_before, boundary_after: boundary_before, stopped: None, written: Vec::new(),
    };
    let Some(mut next) = next else {
        if applied.report.is_accepted() && applied.findings.is_empty() {
            match run.waiting() {
                Ok(waiting) => applied.remaining = Some(waiting.pending),
                Err(reason) => applied.findings.push(uncounted(&reason)),
            }
        }
        return Ok(applied);
    };

    applied.backup = Some(run.save_originals(&next).map_err(failed)?);
    if !run.is_unchanged() {
        return Err(CHANGED.into());
    }
    applied.bookkeeping = std::mem::take(&mut next.bookkeeping);
    if let Err(error) = run.write(&next, &mut applied.written) {
        if applied.written.is_empty() {
            return Err(format!("{error} Nothing applied."));
        }
        let book = &mut applied.bookkeeping;
        (book.stored, book.stored_sources) = (0, BTreeSet::new());
        if !applied.written.contains(&DECISIONS) {
            (book.registry_updated, book.removed_sources) = (0, BTreeSet::new());
        }
        if !applied.written.contains(&DOCUMENT) {
            book.references_added = 0;
        }
        next.changed_files.retain(|(name, _)| applied.written.contains(name));
        applied.stopped = Some(error);
    } else {
        applied.bookkeeping.findings.extend(run.verify(&next.document));
    }
    applied.findings.extend(applied.bookkeeping.findings.iter().cloned().chain(applied.stopped.clone()));
    if applied.findings.is_empty() {
        match run.advance(&asked.comment) {
            Ok(remaining) => applied.remaining = Some(remaining),
            Err(reason) => applied.findings.push(uncounted(&reason)),
        }
        applied.boundary_after = boundary(Marks::read(store));
    }
    let result = Outcome {
        summary: check.plan.summary,
        reviewed_sources: [],
        source_decisions: check.plan.decisions,
        changed_files: next.changed_files.into_iter().map(|(_, path)| path).collect(),
        questions: check.plan.questions,
    };
    if let Err(error) = write_atomically(&run.directory.join("result.json"), json(&result).as_bytes(), None) {
        applied.findings.push(format!("result.json could not be written ({error})."));
    }
    applied.result = Some(result);
    Ok(applied)
}

struct Run<'a> {
    store: &'a Store,
    packet: &'a Packet,
    workspace: &'a Workspace,
    directory: PathBuf,
    name: &'a str,
    now: DateTime<FixedOffset>,
}

/// Every file as it will be.
struct Next {
    receipts: String,
    /// With the rows of the new sources, still pending. `None` without any.
    listed: Option<String>,
    document: String,
    queue: String,
    change_log: Vec<u8>,
    /// With the decisions.
    registry: String,
    marks: Vec<(String, Value)>,
    /// The rows that change, as they were.
    audit: Value,
    /// Under the names of `Applied::written`.
    changed_files: Vec<(&'static str, String)>,
    bookkeeping: Bookkeeping,
}

/// A note that the reply settles.
struct Settled<'a> {
    decision: &'a Decision,
    version: &'a Version,
    receipt: &'a Map<String, Value>,
    wording: String,
}

impl Run<'_> {
    fn next(&self, check: &Check, receipts: &BTreeMap<String, Map<String, Value>>) -> Result<Next, String> {
        let packet = self.packet;
        // The packet was read loosely; other bytes than UTF-8 would be lost here.
        if !self.is_unchanged() {
            return Err(CHANGED.into());
        }
        // `parse` found it to be UTF-8.
        let registry_text = String::from_utf8_lossy(&packet.registry);
        let mut registry = Registry::parse(&packet.registry)?;
        registry.check_counts()?;
        registry.check_batches()?;
        let settled = self.settled(&check.plan.decisions, receipts)?;

        let decided: HashSet<&str> = check.plan.decisions.iter().map(|decision| decision.source.as_str()).collect();
        let cited: HashSet<&str> = check.report.used().collect();
        let is_new = |row: &&Row| decided.contains(id(row)) || cited.contains(id(row));
        let added: Vec<Row> = packet.new_sources.iter().filter(is_new).cloned().collect();
        let listed = with_rows(&registry_text, &registry, &added)?;
        if !added.is_empty() {
            registry = Registry::parse(listed.as_bytes())?;
        }

        let day = berlin_day(packet.created);
        let folder = packet.path.parent().unwrap_or(Path::new("/"));
        let mut updates = removals(self.store, folder, &registry.rows, &day);
        let removed_sources = updates.keys().cloned().collect();
        let rows: HashMap<&str, &Row> = registry.rows.iter().map(|row| (id(row), row)).collect();
        for note in &settled {
            let source = &note.decision.source;
            let row = rows.get(source.as_str()).ok_or_else(|| format!("{source}: not in registry."))?;
            updates.insert(source.clone(), self.revised(row, note, &day)?);
        }
        let next = patched(&listed, &registry, &updates, &Author { run: self.name, day: &day, method: METHOD })?;
        let after = Registry::parse(next.as_bytes())?;

        let links = citation_links::missing(&check.texts.document, &after.rows);
        let document = format!("{}{}", check.texts.document, links.added);
        let queue = journaled(&review_queue::asked(&packet.queue, &check.plan.questions), &self.closed(check));
        let mut change_log = bytes_if_any(&self.workspace.root.join(CHANGE_LOG))?;
        let ids: Vec<&str> = settled.iter().map(|note| note.decision.source.as_str()).collect();
        let summary = check.plan.summary.replace('\n', " ");
        change_log.extend(format!("\n{} · {} · packet · {} · {summary}\n", stamp(packet.created), self.name, ids.join(", ")).bytes());

        let mut log = String::new();
        for note in &settled {
            log += &format!("{}\n", crate::document::sorted(&json!(note.receipt)));
        }
        let name = packet.path.strip_prefix(&self.workspace.root).unwrap_or(&packet.path).to_string_lossy().into_owned();
        let mut changed_files = vec![(DOCUMENT, name), (LOG, CHANGE_LOG.to_string())];
        if queue != packet.queue {
            changed_files.push((QUESTIONS, QUEUE.into()));
        }
        Ok(Next {
            receipts: log,
            audit: audit(self.name, &registry, &packet.registry, packet.text.as_bytes(), &updates, &links),
            bookkeeping: Bookkeeping {
                requested: settled.len(),
                stored: settled.len(),
                stored_sources: ids.iter().map(|id| id.to_string()).collect(),
                registry_updated: updates.len(),
                references_added: links.ids.len(),
                registry_backup: Some(format!("secretary/runs/{}/registry-before-host.json", self.name)),
                removed_sources,
                findings: links.findings(),
                ..Bookkeeping::default()
            },
            marks: settled.iter().map(|note| self.mark(note)).collect(),
            listed: (!added.is_empty()).then_some(listed),
            document,
            queue,
            change_log,
            registry: next,
            changed_files,
        })
    }

    /// The decided notes, each with what the model had of it. Refuses when one cannot be marked: its text would
    /// stand in the document while the note is offered again.
    fn settled<'a>(&'a self, decisions: &'a [Decision], receipts: &'a BTreeMap<String, Map<String, Value>>) -> Result<Vec<Settled<'a>>, String> {
        let marks = Marks::read(self.store)?;
        let marked = marks.files_of_sources();
        let mut names = HashSet::new();
        let settle = |decision: &'a Decision| {
            let source = decision.source.as_str();
            let preview = self.packet.previews.iter().find(|version| version.id == source);
            let version = preview.or_else(|| self.packet.sources.iter().find(|version| version.id == source));
            let version = version.ok_or_else(|| format!("{source}: not in this packet."))?;
            let receipt = receipts.get(source).filter(|receipt| is_of(receipt, version, preview.is_some()));
            let receipt = receipt.ok_or_else(|| format!("{source}: no receipt of what the model was given."))?;
            let coverage = receipt.get("suppliedText").and_then(Value::as_array);
            let is_supplied = |text: &Value| text["state"].as_str().is_some_and(|state| SUPPLIED.contains(&state));
            if !coverage.is_some_and(|texts| texts.iter().all(is_supplied)) {
                return Err("Packet has incomplete text coverage; nothing applied.".into());
            }
            if preview.is_some() && decision.status != "noise" {
                return Err(format!("{source}: a partial view of the source can only be marked noise."));
            }
            let now = version.current().ok_or_else(|| format!("Packet source changed while model was working ({source}); nothing applied."))?;
            let name = nfc(&file_name(version)).into_owned();
            let named = marks.of_file(&name).and_then(|mark| mark.source.as_deref());
            let other = marked.get(source).is_some_and(|files| files.iter().any(|file| *file != name));
            if named.is_some_and(|named| named != source) || other || !names.insert(name) {
                return Err(format!("{source}: conflicting source/file mark; nothing applied."));
            }
            Ok(Settled { decision, version, receipt, wording: now.wording() })
        };
        decisions.iter().map(settle).collect()
    }

    /// The row with what was decided. All its other fields stay.
    fn revised(&self, before: &Row, note: &Settled, day: &str) -> Result<Row, String> {
        let (decision, version) = (note.decision, note.version);
        if flag(before, "removed_from_wimm") || flag(before, "wimm_unindexed") {
            return Err(format!("{}: registry says removed/unindexed; nothing applied.", decision.source));
        }
        if before.get("host_review").is_some_and(|review| review["run_id"] == self.name) {
            return Err(format!("{}: this run has settled the source before; nothing applied.", decision.source));
        }
        let mut row = before.clone();
        if text(before, "status") == Some("duplicate") {
            row.remove("duplicate_of");
            row.remove("merged_with");
        }
        let texts = &note.receipt["suppliedText"];
        let is_partial = is_partial(note.receipt);
        let scope = if is_partial { "partial_view" } else { "all_available_text_recheck" };
        let is_local = |text: &Value| {
            matches!(text["transcriptKind"].as_str(), Some("local" | "realtime")) && matches!(text["state"].as_str(), Some("full" | "duplicate"))
        };
        let fields = [
            ("status", json!(decision.status)), ("reason", json!(decision.reason)),
            ("sha256", json!(version.sha256)), ("read_sha256", json!(version.sha256)),
            ("reviewed_on", json!(day)), ("read_scope", json!(scope)), ("primary_text_read", json!(!is_partial)),
            ("local_variant_read", json!(texts.as_array().is_some_and(|texts| texts.iter().any(is_local)))),
            ("host_review", json!({
                "run_id":self.name, "read_sha256":version.sha256, "text_scope":scope, "supplied_text":texts,
                "text_fingerprint":version.text, "analysis_fingerprint":version.analysis,
            })),
        ];
        row.extend(fields.map(|(key, value)| (key.to_string(), value)));
        Ok(row)
    }

    fn mark(&self, note: &Settled) -> (String, Value) {
        let mark = json!({
            "status":note.decision.status, "source":note.decision.source, "markedAt":iso8601(self.now.with_timezone(&Local)),
            "noteId":note.receipt["noteID"], "sidecarSHA256":note.version.sha256, "text":note.version.text,
            "analysis":note.version.analysis, "wording":note.wording,
        });
        (file_name(note.version), mark)
    }

    /// Journal lines: first what the reply closed, then the numbers whose markers were erased.
    fn closed(&self, check: &Check) -> Vec<String> {
        let (closed, vanished) = (&check.report.items_closed, &check.report.items_vanished);
        if closed.is_empty() && vanished.is_empty() {
            return Vec::new();
        }
        let day = &stamp(self.packet.created)[..10];
        let (now, before) = (places(&check.texts.edited), places(&self.packet.text));
        let source = |number| check.plan.closings.iter().find(|closing| closing.number == number).map(|closing| closing.source.as_str());
        let of_reply = closed.iter().map(|number| journal_line(*number, day, source(*number), now.get(number).or(before.get(number))));
        of_reply.chain(vanished.iter().map(|number| journal_line(*number, day, None, before.get(number)))).collect()
    }

    // MARK: - Writing

    /// What the pass started from. Returns the document's copy, from the workspace's folder on.
    fn save_originals(&self, next: &Next) -> io::Result<String> {
        let copy = back_up(&self.packet.path, self.packet.text.as_bytes(), &self.workspace.root, self.now)?;
        snapshot(&self.packet.registry, &self.directory)?;
        write_atomically(&self.directory.join("packet-queue-before.md"), self.packet.queue.as_bytes(), None)?;
        write_atomically(&self.directory.join("registry-before-host.json"), pretty(&next.audit, 0).as_bytes(), None)?;
        if next.receipts.is_empty() {
            return Ok(copy);
        }
        let log = marks::directory(self.store).join("SecretaryReads");
        fs::create_dir_all(&log)?;
        let name = format!("{}.jsonl", self.name);
        let _lock = lock(&log, &name)?;
        File::options().create(true).append(true).open(log.join(name))?.write_all(next.receipts.as_bytes())?;
        Ok(copy)
    }

    /// Read again right before the first write.
    fn is_unchanged(&self) -> bool {
        let packet = self.packet;
        bytes(&packet.path).is_ok_and(|now| now == packet.text.as_bytes())
            && bytes(&registry::path(&packet.path)).is_ok_and(|now| now == packet.registry)
            && bytes_if_any(&self.workspace.root.join(QUEUE)).is_ok_and(|now| now == packet.queue.as_bytes())
    }

    /// `written` gets the name of each file as soon as it is there.
    fn write(&self, next: &Next, written: &mut Vec<&'static str>) -> Result<(), String> {
        let packet = self.packet;
        let registry = registry::path(&packet.path);
        let mut put = |name: &'static str, path: &Path, text: &[u8], is_new: bool| {
            if is_new {
                replace(path, text).map_err(|error| format!("The {name} was not written ({error})."))?;
                written.push(name);
            }
            Ok::<(), String>(())
        };
        put("registry", &registry, next.listed.as_deref().unwrap_or_default().as_bytes(), next.listed.is_some())?;
        put(DOCUMENT, &packet.path, next.document.as_bytes(), next.document != packet.text)?;
        put(QUESTIONS, &self.workspace.root.join(QUEUE), next.queue.as_bytes(), next.queue != packet.queue)?;
        put(LOG, &self.workspace.root.join(CHANGE_LOG), &next.change_log, true)?;
        let is_new = next.registry.as_bytes() != next.listed.as_ref().map_or(packet.registry.as_slice(), String::as_bytes);
        put(DECISIONS, &registry, next.registry.as_bytes(), is_new)?;
        if !next.marks.is_empty() {
            set_marks(self.store, next.marks.clone())?;
            written.push("marks");
        }
        Ok(())
    }

    fn verify(&self, document: &str) -> Vec<String> {
        let folder = self.packet.path.parent().unwrap_or(Path::new("/"));
        let rows = bytes(&registry::path(&self.packet.path)).and_then(|bytes| Ok(Registry::parse(&bytes)?.rows));
        match rows.and_then(|rows| Ok((rows, Marks::read(self.store)?))) {
            Ok((rows, marks)) => citation_links::findings(document, &rows, &marks, folder).into_iter().collect(),
            Err(reason) => vec![reason],
        }
    }

    fn waiting(&self) -> Result<waiting::Waiting, String> {
        let waiting = waiting::scan(self.store, &self.packet.path, true).map_err(|refusal| match refusal {
            waiting::Refusal::Marks(reason) => reason,
            waiting::Refusal::LibraryMissing => "the library is not there".into(),
            waiting::Refusal::LibraryUnreadable => "the library cannot be read".into(),
        });
        Ok(waiting?.unwrap_or_default())
    }

    /// Moves the boundary up to the start of the pass, but past no note that still waits. Returns how many do.
    fn advance(&self, comment: &str) -> Result<usize, String> {
        let waiting = self.waiting()?;
        let started = self.packet.created.to_utc();
        let reached = waiting.oldest.map_or(started, |oldest| oldest.min(started));
        move_pass_on(self.store, reached.into(), comment, self.now.into())?;
        Ok(waiting.pending)
    }
}

/// Unknown is not empty.
fn uncounted(reason: &str) -> String {
    format!("Cannot determine remaining queue coverage: {reason}")
}

/// Whether a receipt is of the version that the packet names.
fn is_of(receipt: &Map<String, Value>, version: &Version, is_preview: bool) -> bool {
    let is = |key: &str, value: &str| text(receipt, key) == Some(value);
    is("file", &version.file) && is("sha256", &version.sha256) && is("text", &version.text) && is("analysis", &version.analysis)
        && text(receipt, "noteID").is_some() && is_partial(receipt) == is_preview
}

/// The model saw only the beginning and the end.
fn is_partial(receipt: &Map<String, Value>) -> bool {
    receipt.get("partialView").is_some_and(|view| !view.is_null())
}

fn file_name(version: &Version) -> String {
    Path::new(&version.file).file_name().unwrap_or_default().to_string_lossy().into_owned()
}

fn json(value: &impl Serialize) -> String {
    crate::document::sorted(&json!(value))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipts::digest;
    use serde_json::json;

    /// Between the check of the reply and the first write the files are read once more.
    #[test]
    fn a_file_that_changes_while_the_result_is_made_is_noticed() {
        let dir = tempfile::tempdir().unwrap();
        let files = [("docs/me.md", "# Я\n"), ("docs/me.sources.json", r#"{"sources":[],"source_count":0,"counts":{}}"#), (QUEUE, "# Очередь\n")];
        for (path, text) in files {
            fs::create_dir_all(dir.path().join(path).parent().unwrap()).unwrap();
            fs::write(dir.path().join(path), text).unwrap();
        }
        let sha256 = |at: usize| digest(files[at].1.as_bytes());
        let given = json!({
            "document":dir.path().join("docs/me.md"), "sha256":{"document":sha256(0), "registry":sha256(1), "queue":sha256(2)},
            "input":"{}", "new_sources":"[]", "sources":[], "previews":[], "created":0, "utc_offset":0,
        });
        let packet = Packet::open(serde_json::from_value(given).unwrap()).unwrap();
        let workspace = Workspace::of(&packet.path).unwrap();
        let store = Store::at(dir.path());
        let run = Run { store: &store, packet: &packet, workspace: &workspace, directory: dir.path().into(), name: "run", now: Default::default() };
        assert!(run.is_unchanged());
        for (path, text) in files {
            fs::write(dir.path().join(path), format!("{text} ")).unwrap();
            assert!(!run.is_unchanged(), "{path}");
            fs::write(dir.path().join(path), text).unwrap();
        }
        assert!(run.is_unchanged());
    }
}
