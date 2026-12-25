//! An answer to a session's packet: what it would do, and the pass itself with its run's record.
use std::collections::BTreeMap;

use chrono::{DateTime, FixedOffset, TimeDelta};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::stages::Stages;
use super::{list, name_in, text, New, Session};
use crate::apply::{self, Applied};
use crate::conversation::{Execution, Executor};
use crate::letters::swift_trim;
use crate::marks::Marks;
use crate::receipts::digest;
use crate::registry_edit::pretty;
use crate::reply_check::{self, Check};
use crate::section_round::{self, Want};
use crate::sidecar::write_atomically;
use crate::workspace::stamp;
use crate::Store;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Apply {
    pub(crate) run: String,
    pub(crate) response: String,
    /// Only what it would do. Sections that it needs join the packet.
    pub(crate) dry_run: bool,
    /// How a model was asked. `None`: the secretary is an agent of its own.
    #[serde(skip)]
    pub(crate) asked: Option<Asked>,
}

pub(crate) struct Asked {
    /// Of the packet that it answered.
    pub(crate) input_sha256: String,
    pub(crate) execution: Execution,
}

#[derive(Debug, Serialize)]
pub struct Answer {
    /// For the secretary, as JSON text.
    pub report: String,
    /// `run.json`, when a pass was made now.
    pub record: Option<Value>,
}

/// A refusal leaves the document, the registry and the marks as they were, unless it says that the answer was applied.
pub fn apply(store: &Store, asked: &Apply, now: DateTime<FixedOffset>) -> Result<Answer, String> {
    let mut stages = Stages::new(if asked.dry_run { "apply.dry_run" } else { "apply" });
    let made = answered(store, asked, now, &mut stages);
    stages.write(store, &asked.run);
    made
}

fn answered(store: &Store, asked: &Apply, now: DateTime<FixedOffset>, stages: &mut Stages) -> Result<Answer, String> {
    let (mut session, _lock) = Session::locked(store, &asked.run)?;
    stages.mark("state_load");
    if session.is_packet_only() && !asked.dry_run {
        return Err("A packet prepared with --packet-only can only be checked with apply --dry-run.".into());
    }
    let (sha256, phase) = (digest(asked.response.as_bytes()), session.state.phase());
    if phase == "applied" && session.state.get::<String>("responseHash").as_ref() == Some(&sha256) && session.state.has("report") {
        stages.replayed();
        return Ok(Answer { report: String::from_utf8_lossy(session.state.bytes("report")).into_owned(), record: None });
    }
    if phase != "prepared" {
        return Err(format!("Session is {phase}; cannot replay a different or interrupted apply."));
    }
    session.check_workspace()?;
    stages.mark("workspace_validation");
    if let Some(model) = &asked.asked {
        if model.input_sha256 != digest(session.state.bytes("input")) {
            return Err("Packet changed while the model was working; review the saved response against a new packet.".into());
        }
        session.check_sources()?;
    }
    let check = reply_check::check(session.reply(asked))?;
    if check.asks_to_read {
        return Err("Read sections with secretary read RUN --section before applying; nothing applied.".into());
    }
    stages.mark("edit_validation");
    if asked.dry_run {
        return session.tried(store, asked, &check, now, stages);
    }

    // Of an apply that was killed nobody knows how far it came, so it is not made again.
    session.enter("applying", Some(&sha256), now)?;
    let folder = session.folder();
    let written = write_atomically(&folder.join("response.json"), asked.response.as_bytes(), None);
    let applied = written.map_err(|error| format!("The run's folder could not be written ({error}); nothing applied.")).and_then(|()| {
        let receipts = session.source_ids().into_iter().zip(session.receipts());
        apply::apply(store, apply::Request {
            reply: session.reply(asked),
            run: asked.run.clone(),
            receipts: session.preview_receipts().into_iter().chain(receipts).collect(),
            findings: Vec::new(),
            comment: "verified secretary file packet".into(),
        }, now)
    });
    let began = now;
    let now = now + TimeDelta::from_std(stages.age()).unwrap_or_default();
    let record = |outcome: &str| session.record(asked, outcome, began, now);
    let applied = match applied {
        Ok(applied) => applied,
        // Nothing was written, so the answer, which may have cost money, can be applied once the reason is gone.
        Err(reason) => {
            let mut record = record("failed");
            record["error"] = json!(reason);
            let _ = write_atomically(&folder.join("run.json"), pretty(&record, 0).as_bytes(), None);
            let _ = session.enter("prepared", None, now);
            return Err(reason);
        }
    };
    stages.mark("apply");
    let report = session.report(asked, &check, Some(&applied), Sections::left(&check), boundary(&applied, now));
    let Some(result) = &applied.result else {
        session.enter("prepared", None, now)?;
        return Ok(Answer { report: pretty(&stages.finish(report), 0), record: None });
    };
    let is_failed = !applied.findings.is_empty() || applied.stopped.is_some();
    let waits = !list(&report, "queued_sources").is_empty() || !list(&report, "unfinished_sources").is_empty() || applied.remaining.unwrap_or(0) > 0;
    let mut record = record(if is_failed { "failed" } else if waits { "incomplete" } else { "succeeded" });
    for (name, value) in [
        ("backup", json!(applied.backup)), ("result", json!(result)), ("bookkeeping", json!(applied.bookkeeping)),
        ("remaining_notes", json!(applied.remaining)), ("error", json!(applied.stopped)),
    ] {
        if !value.is_null() {
            record[name] = value;
        }
    }
    record["findings"] = json!(applied.findings);
    let report = stages.finish(report);
    let text = pretty(&report, 0);
    // The archive keeps a copy of these files, so they come before the session.
    let kept = write_atomically(&folder.join("run.json"), pretty(&record, 0).as_bytes(), None)
        .and_then(|()| write_atomically(&folder.join("apply-report.json"), text.as_bytes(), None));
    session.state.set_bytes("report", Some(text.into_bytes()));
    session.enter(if is_failed { "failed" } else { "applied" }, Some(&sha256), now)
        .and(kept.map_err(|error| error.to_string()))
        .map_err(|error| format!("The answer was applied, but the record of its run could not be saved: {error}"))?;
    // The session cannot hold how long its own saving took.
    let text = pretty(&stages.close(report, Some("session_save")), 0);
    let _ = write_atomically(&folder.join("apply-report.json"), text.as_bytes(), None);
    Ok(Answer { report: text, record: Some(record) })
}

/// What became of the sections that a refused edit needs.
struct Sections {
    read: Option<section_round::Read>,
    /// They must be read first.
    needed: Vec<String>,
}

impl Sections {
    fn left(check: &Check) -> Sections {
        Sections { read: None, needed: check.sections_needed.clone() }
    }
}

/// Before the pass and after it.
type Boundary = [Option<String>; 2];

fn boundary(applied: &Applied, now: DateTime<FixedOffset>) -> Boundary {
    let at = |time: i64| Some(stamp(DateTime::from_timestamp_millis(time)?.with_timezone(now.offset())));
    [applied.boundary_before, applied.boundary_after].map(|time| time.and_then(at))
}

impl Session {
    fn reply(&self, asked: &Apply) -> reply_check::Request {
        let packet = self.given();
        reply_check::Request { packet, reply: asked.response.clone(), completion: None, status: None, lazy_check: false }
    }

    fn enter(&mut self, phase: &str, response: Option<&str>, now: DateTime<FixedOffset>) -> Result<(), String> {
        self.state.set("phase", &json!(phase));
        self.state.set("responseHash", &json!(response));
        self.save(now.to_utc())
    }

    /// The outside agent has no second round, so a trial hands it the missing sections at once.
    fn tried(&mut self, store: &Store, asked: &Apply, check: &Check, now: DateTime<FixedOffset>, stages: &mut Stages) -> Result<Answer, String> {
        let pass = Marks::read(store)?.pass.map(|pass| stamp(pass.as_of.with_timezone(now.offset())));
        let mut sections = Sections::left(check);
        if !sections.needed.is_empty() {
            let round = section_round::Request { packet: self.given(), want: Want::Sections(sections.needed.clone()) };
            // What does not fit stays among the needed ones.
            if let Some(read) = section_round::read(round).ok().flatten().filter(|read| read.growth <= self.room()) {
                self.add_blocks(serde_json::from_str(&read.input).map_err(|error| error.to_string())?, read.growth);
                self.export(New::Blocks, stages)?;
                self.save(now.to_utc())?;
                sections = Sections { needed: read.not_supplied.clone(), read: Some(read) };
                stages.mark("sections_supplied");
            }
        }
        let report = self.report(asked, check, None, sections, [pass.clone(), pass]);
        Ok(Answer { report: pretty(&stages.finish(report), 0), record: None })
    }

    /// `applied`: `None` after a trial.
    fn report(&self, asked: &Apply, check: &Check, applied: Option<&Applied>, sections: Sections, [before, after]: Boundary) -> Value {
        // Right before it is written the answer is checked again.
        let found = json!(applied.map_or(&check.report, |applied| &applied.report));
        let done = applied.filter(|applied| applied.result.is_some());
        let or_none = |name: &str| if found[name].is_null() { json!([]) } else { found[name].clone() };
        let sources = |outcomes: &[&str]| -> Vec<&str> {
            let of = |outcome: &str| list(&found, "sources").iter().filter(|source| source["outcome"] == outcome).map(|source| text(source, "id")).collect::<Vec<_>>();
            outcomes.iter().flat_map(|outcome| of(outcome)).collect()
        };
        let rows = |name: &str, is_shown: fn(&Value) -> bool, fields: [(&str, &str); 3]| -> Value {
            let row = |row: &Value| fields.iter().map(|(name, field)| (name.to_string(), json!(text(row, field)))).collect::<Value>();
            list(&found, name).iter().filter(|row| is_shown(row)).map(row).collect()
        };
        let mut previews = rows("previews", |_| true, [("source", "id"), ("file", "file"), ("reason", "reason")]);
        for (row, preview) in previews.as_array_mut().into_iter().flatten().zip(list(&found, "previews")) {
            row["outcome"] = preview["outcome"].clone();
        }
        let document = self.document();
        let line = |id: &Value| {
            let block = document.all.iter().find(|block| *id == block.id);
            json!({"block":id, "current":block.map_or("", |block| swift_trim(&block.text))})
        };
        let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
        for decision in done.and_then(|applied| applied.result.as_ref()).map_or(&check.plan.decisions, |result| &result.source_decisions) {
            *counts.entry(decision.status).or_default() += 1;
        }
        let read = sections.read.as_ref();
        let model = asked.asked.as_ref().map(|model| &model.execution);
        let usage = match model {
            None => "external secretary usage not measured",
            Some(Execution { cost_usd: Some(_), .. }) => "provider reported cost",
            Some(_) => "provider cost unknown; see execution and raw usage",
        };
        json!({
            "committed":done.is_some(), "response_format":2, "accepted":found["accepted"], "rejection":found["rejection"],
            "summary":found["summary"],
            "pass_boundary":{"before":before, "after":after},
            // Those that wait after this pass, new ones too.
            "remaining_notes":applied.and_then(|applied| applied.remaining),
            // A trial supplies the sections that a refused edit needs, a very long one in part: its heading and its last
            // blocks. The others must be read.
            "sections_supplied":read.map_or(&[][..], |read| &read.supplied), "sections_partial":read.map_or(&[][..], |read| &read.partial),
            "supplied_blocks":read.map_or(json!([]), |read| read.blocks.clone()), "read_sections_needed":sections.needed,
            "edits":found["edits"], "rejected_edits":or_none("rejectedEdits"),
            // State lines over the changed topics that the answer left as they were.
            "status_refresh_needed":list(&found, "statusNeeded").iter().map(line).collect::<Vec<_>>(), "status_updates":or_none("statusUpdates"),
            "items_opened":or_none("itemsOpened"), "items_closed":or_none("itemsClosed"), "items_vanished":or_none("itemsVanished"),
            "items_rejected":or_none("itemsRejected"),
            "used_sources":sources(&["used"]), "reviewed_sources":sources(&["reviewed"]),
            "unfinished_sources":rows("sources", |source| source["outcome"] == "unfinished", [("source", "id"), ("obstacle", "reason"), ("section", "section")]),
            "queued_sources":sources(&["unmentioned", "rejected"]), "undecided_sources":sources(&["unmentioned"]),
            "previews":previews, "lazy_reply":found["lazyReply"], "ignored_sources":found["ignoredSources"],
            "status_counts":counts, "host_queues":self.host_queues(),
            "stored_sources":done.map(|applied| json!(applied.bookkeeping.stored_sources)).unwrap_or(json!([])),
            "bookkeeping":done.map(|applied| &applied.bookkeeping),
            "findings":applied.map_or(&[][..], |applied| &applied.findings),
            "usage":{
                "tokens_in":model.and_then(|model| model.tokens_in), "tokens_out":model.and_then(|model| model.tokens_out),
                "cost_usd":model.and_then(|model| model.cost_usd), "status":usage,
            },
        })
    }

    /// `run.json`, as every pass leaves it.
    fn record(&self, asked: &Apply, outcome: &str, began: DateTime<FixedOffset>, ended: DateTime<FixedOffset>) -> Value {
        let mut record = json!({
            "id":asked.run, "kind":"pass", "doc":name_in(&self.workspace, &self.state.document()), "workflow":"file-packet",
            "executor":asked.asked.as_ref().and_then(|model| model.execution.executor).map_or("external-file", Executor::name), "thread_ids":[], "findings":[],
            "started_at":stamp(began), "finished_at":stamp(ended), "outcome":outcome, "host_queues":self.host_queues(),
        });
        let Some(Asked { execution: model, .. }) = &asked.asked else { return record };
        for (name, value) in [
            ("model", json!(model.model)), ("cost_usd", json!(model.cost_usd)), ("turns", json!(model.turns)),
            ("tokens_in", json!(model.tokens_in)), ("tokens_out", json!(model.tokens_out)),
        ] {
            if !value.is_null() {
                record[name] = value;
            }
        }
        record
    }
}
