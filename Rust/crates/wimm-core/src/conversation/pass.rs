//! A pass over the notes that wait: one packet, a model without tools that answers it, and the answer applied. At most
//! four requests: the packet; once more with the sections that the answer could not reach; about notes that it did not
//! decide; about the status lines of the topics that it changed. Only the first must succeed.
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, TimeDelta};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use uuid::Uuid;

use super::others::Before;
use super::packet_text::{render, render_continuation, system};
use super::pricing::Prices;
use super::{folder, stopped, write, Asker, Execution, Executor, Model, Question, Thread, Tone, Total, CONTRACT};
use crate::apply::{self, Applied};
use crate::comments;
use crate::document::sorted;
use crate::identity::iso8601;
use crate::prepare::{self, bytes_if_any, Offer, Refusal};
use crate::receipts::digest;
use crate::registry::Registry;
use crate::registry_edit::pretty;
use crate::reply_check::{self, Check, Completion};
use crate::section_round::{self, Want};
use crate::sent_packet::{Digests, Given, Version};
use crate::session::{comments_file, name_in, policy, stages::Stages, DOCUMENT_BYTES, JOURNALS, LEFT_OUT};
use crate::sidecar::write_atomically;
use crate::waiting;
use crate::workspace::{run_id, stamp, RunLock, Workspace};
use crate::Store;

const TOOL_FREE: &str = include_str!("tool_free.txt");
const STATUS_CONTRACT: &str = include_str!("status_contract.txt");
const OPEN_COMMENTS: &str = "Open comments wait in the document. Have the secretary answer them first, then start the pass.";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pass {
    document: PathBuf,
    /// Of notes. 1 KB = 1000 bytes.
    source_kb: usize,
    /// For one answer of a program.
    seconds: u64,
    /// `false`: only what the packet would hold. Nothing is written.
    send: bool,
    pub(super) model: Model,
}

/// What a pass is made from.
struct Ready {
    workspace: Workspace,
    /// The document's, in the workspace.
    name: String,
    packet: prepare::Packet,
    /// The packet as the model gets it, as JSON.
    input: String,
    /// How many notes stayed out, by what they wait for.
    queues: Value,
    system: String,
    ids: Vec<String>,
}

/// After `Ok` a run has its record, whatever became of it.
pub fn pass(store: &Store, asked: &Pass, now: DateTime<FixedOffset>, tag: &str, asker: &mut dyn Asker) -> Result<Value, Refusal> {
    let mut stages = Stages::new("pass");
    asked.model.check()?;
    let workspace = Workspace::of(&asked.document)?;
    let run = run_id(now, tag);
    let lock = if asked.send { Some(RunLock::acquire(&workspace.runs(), &run)?) } else { None };
    let ready = ready(store, asked, workspace, &run, now)?;
    let prices = asked.model.prices(store);
    if lock.is_none() {
        return Ok(preview(&ready)?);
    }
    stages.mark("packet_prepare");

    let place = folder(ready.workspace.runs().join(&run))?;
    let mut model = asked.model.clone();
    // Haiku answers without thinking unless it is told to: of six such answers four said that there was nothing to do.
    if model.effort.is_none() && model.model.as_ref().is_some_and(|model| model.to_lowercase().contains("haiku")) {
        model.effort = Some("high".into());
    }
    let mut record = json!({
        "id":run, "kind":"pass", "doc":ready.name, "workflow":"packet", "executor":model.executor, "thread_ids":[], "findings":[],
        "started_at":stamp(now), "host_queues":ready.queues,
    });
    record["model"] = json!(model.model);
    save(&mut record, &place)?;
    write(&place.join("packet-host-queues.json"), &sorted(&ready.queues))?;
    let before = Before::of(&ready.workspace.root);
    asker.began(&run, &place);
    let count = |name: &str| ready.queues[name].as_u64().unwrap_or(0);
    asker.tell(Tone::Info, format!(
        "kept out of the packet: {} waiting for text, {} waiting for viewing, {} skipped",
        count("waiting_for_text"), count("waiting_for_viewing"), count("skipped"),
    ));

    let mut talk = Talk {
        ready: &ready, model: &model, prices, seconds: asked.seconds, folder: &place, now, total: Total::new(), main: Execution::default(), stages, asker,
    };
    let applied = talk.agreed().and_then(|agreed| talk.apply(store, &run, agreed, &before));
    if let Err(reason) = &applied {
        let _ = talk.audit("blocked", reason);
        talk.tell(Tone::Error, format!("packet blocked: {reason}"));
        (talk.main.is_error, talk.main.error) = (true, Some(reason.clone()));
        let _ = talk.save_execution();
    }
    let told = talk.total.with(&talk.main);
    let (is_cancelled, mut stages) = (talk.asker.is_cancelled(), talk.stages);
    stages.mark("packet_apply");

    let mut error = applied.as_ref().err().cloned();
    let mut outcome = if error.is_some() { "failed" } else { "succeeded" };
    match applied {
        Ok((applied, nothing_written)) => {
            if applied.stopped.is_some() || !applied.findings.is_empty() {
                (outcome, error) = ("failed", applied.stopped.clone());
            } else if applied.remaining.unwrap_or(0) > 0 {
                outcome = "incomplete";
            }
            record["backup"] = json!(applied.backup);
            record["remaining_notes"] = json!(applied.remaining);
            if applied.result.is_some() {
                record["bookkeeping"] = json!(applied.bookkeeping);
            }
            record["result"] = applied.result.map_or(nothing_written, |result| json!(result));
            record["findings"] = json!(applied.findings);
        }
        // What was written stays, however late the stop came.
        Err(_) if is_cancelled => (outcome, error) = ("cancelled", Some("Cancelled".into())),
        Err(_) => {}
    }
    finished(&mut record, &told, outcome, error, &stages, now);
    // The pass is made; that its record could not be saved must not look like a pass that was not.
    if let Err(reason) = save(&mut record, &place) {
        record["findings"].as_array_mut().into_iter().for_each(|findings| findings.push(json!(reason)));
    }
    Ok(json!({"record":record}))
}

/// How a run ended, in its record.
pub(super) fn finished(record: &mut Value, told: &Execution, outcome: &str, error: Option<String>, stages: &Stages, now: DateTime<FixedOffset>) {
    let mut times = stages.so_far();
    if let Some(times) = times.as_object_mut() {
        times.retain(|name, time| name == "total" || time.as_f64() >= Some(0.5));
    }
    for (name, value) in [
        ("outcome", json!(outcome)), ("error", json!(error)), ("exit_status", json!(told.exit_status)), ("cost_usd", json!(told.cost_usd)),
        ("tokens_in", json!(told.tokens_in)), ("tokens_out", json!(told.tokens_out)), ("turns", json!(told.turns)),
        ("session_id", json!(told.session_id)), ("final_text", json!(told.final_text)), ("timings_ms", times),
        ("finished_at", json!(stamp(now + TimeDelta::from_std(stages.age()).unwrap_or_default()))),
    ] {
        record[name] = value;
    }
    if told.model.is_some() {
        record["model"] = json!(told.model);
    }
}

pub(super) fn save(record: &mut Value, folder: &Path) -> Result<(), String> {
    if let Some(record) = record.as_object_mut() {
        record.retain(|_, value| !value.is_null());
    }
    write(&folder.join("run.json"), &pretty(record, 0))
}

fn preview(ready: &Ready) -> Result<Value, String> {
    let input: Value = serde_json::from_str(&ready.packet.payload).unwrap_or_default();
    Ok(json!({"preview":{
        "sources":ready.ids, "input_bytes":render(&ready.input)?.len(), "policy_bytes":ready.system.len(), "remaining":input["remaining"],
        "solo_large_source":input["solo_large_source"] == true,
    }}))
}

/// Everything that can refuse a pass, before a model is paid.
fn ready(store: &Store, asked: &Pass, workspace: Workspace, run: &str, now: DateTime<FixedOffset>) -> Result<Ready, Refusal> {
    let name = name_in(&workspace, &asked.document);
    let (_, rules) = policy(&workspace)?;
    if comments::has_open(&bytes_if_any(&comments_file(&workspace))?, &name) {
        return Err(OPEN_COMMENTS.to_string().into());
    }
    let waits = waiting::scan(store, &asked.document, true).map_err(|refusal| match refusal {
        waiting::Refusal::Marks(reason) => Refusal::Because(reason),
        waiting::Refusal::LibraryMissing => Refusal::LibraryMissing,
        waiting::Refusal::LibraryUnreadable => Refusal::LibraryUnreadable,
    })?;
    if waits.is_none_or(|waits| waits.pending == 0) {
        return Err(Refusal::Nothing);
    }
    let packet = prepare::prepare(store, &prepare::Request {
        document: asked.document.clone(), name: name.clone(), run: run.into(), now: now.timestamp_millis(), source_bytes: asked.source_kb * 1000,
        document_bytes: DOCUMENT_BYTES, offer: Offer::Changed, retry: false, max_sources: None, admit_images: false,
    })?;
    let registry = Registry::parse(&packet.registry)?;
    registry.check_counts()?;
    registry.check_batches()?;
    let mut input: Map<String, Value> = serde_json::from_str(&packet.payload).map_err(|error| error.to_string())?;
    let mut count = |name: &str| input.remove(name).and_then(|list| list.as_array().map(Vec::len)).unwrap_or(0);
    let lists: HashMap<&str, usize> = LEFT_OUT.into_iter().chain(["held_sources", JOURNALS]).map(|name| (name, count(name))).collect();
    let queues = json!({
        "waiting_for_text":lists["no_text_sources"], "waiting_for_viewing":lists["viewing_sources"], "skipped":lists["skipped_sources"],
        "unfinished":lists["unfinished_sources"],
    });
    let sources = input.get("sources").and_then(Value::as_array).into_iter().flatten();
    let ids = sources.filter_map(|source| source["source"].as_str()).map(str::to_string).collect();
    let system = system(&format!("{CONTRACT}{TOOL_FREE}{rules}"));
    Ok(Ready { workspace, name, input: sorted(&input.into()), packet, queues, system, ids })
}

impl Ready {
    /// The packet for whoever works out what an answer to it does.
    fn given(&self, document: &Path, input: &str, now: DateTime<FixedOffset>) -> Given {
        let packet = &self.packet;
        let version = |(id, receipt): (&String, &crate::receipts::ReadReceipt)| Version {
            id: id.clone(), file: receipt.file.clone(), sha256: receipt.sha256.clone(), text: receipt.text.clone(), analysis: receipt.analysis.clone(),
        };
        Given {
            document: document.into(),
            sha256: Digests { document: digest(&packet.document), registry: digest(&packet.registry), queue: digest(&packet.queue) },
            input: input.into(),
            new_sources: packet.new_sources.clone(),
            sources: self.ids.iter().zip(&packet.receipts).map(version).collect(),
            previews: packet.previews.iter().map(version).collect(),
            created: now.timestamp_millis(),
            utc_offset: now.offset().local_minus_utc(),
        }
    }
}

/// An answer that can be read, and what it would do.
struct Round {
    /// The packet it answers.
    input: String,
    reply: String,
    check: Check,
    /// Where more can be asked about the same packet.
    thread: Option<Thread>,
}

struct Talk<'a> {
    ready: &'a Ready,
    model: &'a Model,
    prices: Prices,
    seconds: u64,
    /// The run's.
    folder: &'a Path,
    now: DateTime<FixedOffset>,
    total: Total,
    /// The answer that the run's record tells of.
    main: Execution,
    stages: Stages,
    asker: &'a mut dyn Asker,
}

impl Talk<'_> {
    fn time(&self) -> DateTime<FixedOffset> {
        self.now + TimeDelta::from_std(self.stages.age()).unwrap_or_default()
    }

    // MARK: - Asking

    /// Whether a request of so many bytes may go out.
    fn room(&self, bytes: usize) -> Result<(), String> {
        if let Some(reason) = stopped(self.asker) {
            return Err(reason.into());
        }
        let left = self.total.left(self.model)?;
        self.prices.refusal(bytes, self.model.executor, self.model.model.as_deref(), left).map_or(Ok(()), Err)
    }

    /// `Ok` also when the attempt failed.
    fn ask(&mut self, stage: &'static str, folder: &Path, system: &str, prompt: &str, earlier: Option<&Thread>) -> Result<Execution, String> {
        let question = Question { folder, record: "execution.json", system, prompt, earlier, schema: None, seconds: self.seconds };
        let attempt = self.model.attempt(&question, &self.prices)?;
        self.stages.mark("packet_apply");
        let mut execution = self.asker.ask(attempt);
        self.stages.mark(stage);
        if let Some(earlier) = earlier {
            execution.cost_usd = earlier.cost_of(&execution);
        }
        self.total.add(&execution);
        execution.save(&folder.join(question.record))?;
        self.save_execution()?;
        Ok(execution)
    }

    /// What all requests so far took. A run that breaks off keeps its cost.
    fn save_execution(&self) -> Result<(), String> {
        self.total.with(&self.main).save(&self.folder.join("packet-execution.json"))
    }

    fn keep(&mut self, main: &Execution) -> Result<(), String> {
        self.main = main.clone();
        self.save_execution()
    }

    /// One line in the run's journal.
    fn audit(&self, stage: &str, detail: impl AsRef<str>) -> Result<(), String> {
        let file = self.folder.join("packet-validation.jsonl");
        let mut lines = bytes_if_any(&file)?;
        let at = iso8601(self.time().to_utc());
        lines.extend(format!("{}\n", json!({"at":at, "detail":detail.as_ref(), "stage":stage})).bytes());
        write_atomically(&file, &lines, None).map_err(|error| format!("The run's journal could not be written ({error})."))
    }

    fn tell(&mut self, kind: Tone, text: impl Into<String>) {
        self.asker.tell(kind, text.into());
    }

    fn check(&self, request: &reply_check::Request) -> Result<Check, String> {
        reply_check::check(request.clone())
    }

    fn request(&self, input: &str, reply: &str) -> reply_check::Request {
        let document = self.ready.workspace.root.join(&self.ready.name);
        reply_check::Request { packet: self.ready.given(&document, input, self.now), reply: reply.into(), completion: None, status: None, lazy_check: true }
    }

    // MARK: - The rounds

    fn agreed(&mut self) -> Result<reply_check::Request, String> {
        let round = self.first()?;
        let mut request = self.request(&round.input, &round.reply);
        let mut check = round.check;
        if let (Some(prompt), Some(thread)) = (&check.completion_prompt, &round.thread) {
            match self.completed(&request, &check, prompt, thread, &round.input) {
                Ok((completion, merged)) => (request.completion, check) = (Some(completion), merged),
                Err(reason) => {
                    self.audit("completion_skipped", &reason)?;
                    self.tell(Tone::Info, format!("undecided sources stay queued: {reason}"));
                }
            }
        }
        if let Some(prompt) = &check.status_prompt {
            match self.refreshed(&request, prompt, &check.report.status_needed) {
                Ok((status, refreshed)) => (request.status, check) = (Some(status), refreshed),
                Err(reason) => {
                    self.audit("status_skipped", &reason)?;
                    self.tell(Tone::Info, format!("status lines not refreshed: {reason}"));
                }
            }
        }
        let report = sorted(&json!(check.report));
        write(&self.folder.join("packet-edit-report.json"), &report)?;
        self.audit("edits_validated", &report)?;
        if let Some(reason) = &check.report.rejection {
            return Err(reason.clone());
        }
        let summary: String = check.plan.summary.chars().take(300).collect();
        self.tell(Tone::Info, summary + if check.report.lazy_reply { " (lists without edits not trusted)" } else { "" });
        for reason in check.report.refused() {
            self.tell(Tone::Info, format!("edit dropped with its sources: {reason}"));
        }
        Ok(request)
    }

    fn round(&mut self, number: usize, input: &str, wire: &str) -> Result<PathBuf, String> {
        self.room(wire.len() + self.ready.system.len())?;
        let folder = folder(self.folder.join(format!("packet-{number}")))?;
        write(&folder.join("input.json"), input)?;
        write(&folder.join("input.txt"), wire)?;
        self.tell(Tone::Info, format!("packet {number}: {} sources, {} input bytes (text)", self.ready.ids.len(), wire.len()));
        Ok(folder)
    }

    fn first(&mut self) -> Result<Round, String> {
        let ready = self.ready;
        let wire = render(&ready.input)?;
        let folder = self.round(1, &ready.input, &wire)?;
        self.audit("packet_request", format!("round=1; format=text; input_bytes={}", wire.len()))?;
        let execution = self.ask("model_round_1", &folder, &ready.system, &wire, None)?;
        self.keep(&execution)?;
        if let Some(problem) = execution.problem() {
            return Err(problem);
        }
        let reply = execution.final_text.clone().unwrap_or_default();
        let thread = Thread::begun(&execution, &folder);
        let want = section_round::Request { packet: self.request(&ready.input, "").packet, want: Want::Reply(reply.clone()) };
        let Some(more) = section_round::read(want)? else { return self.read(ready.input.clone(), reply, thread) };

        let (is_asked, sections) = (more.is_asked, more.sections.join(", "));
        self.audit("sections_read", format!("{}{sections}", if is_asked { "" } else { "implicit: " }))?;
        self.tell(Tone::Info, if is_asked {
            format!("secretary read sections {sections}")
        } else {
            format!("edits targeted unsupplied sections {sections}; reading them once")
        });
        match self.second(more, thread) {
            Err(reason) if !is_asked => {
                // The first answer is paid, and what it could place is as good as before.
                self.audit("second_round_failed", &reason)?;
                self.tell(Tone::Info, format!("no second answer ({reason}); the first one is applied where it can be"));
                self.read(ready.input.clone(), reply, None)
            }
            second => second,
        }
    }

    fn read(&self, input: String, reply: String, thread: Option<Thread>) -> Result<Round, String> {
        let check = self.check(&self.request(&input, &reply))?;
        Ok(Round { input, reply, check, thread })
    }

    /// With the sections that the first answer needs. They go into its session when there is one: what the session has
    /// is cheap to read again.
    fn second(&mut self, more: section_round::Read, first: Option<Thread>) -> Result<Round, String> {
        let ready = self.ready;
        let wire = render(&more.input)?;
        let folder = self.round(2, &more.input, &wire)?;
        let mut asked = None;
        let mut detail = format!("round=2; format=text; input_bytes={}", wire.len());
        if let (Some(thread), Some(added)) = (first, &more.continuation) {
            write(&folder.join("continuation.json"), added)?;
            let text = render_continuation(added)?;
            write(&folder.join("continuation.txt"), &text)?;
            detail += &format!("; continued_bytes={}", text.len());
            self.audit("packet_request", &detail)?;
            let execution = self.ask("model_round_2", &folder, &ready.system, &text, Some(&thread))?;
            match execution.problem() {
                // It could not go on, and nothing was sent.
                Some(problem) if execution.cost_usd == Some(0.0) => {
                    execution.save(&folder.join("continuation-execution.json"))?;
                    self.audit("continuation_failed", &problem)?;
                    self.tell(Tone::Info, "could not continue the first round's session; sending the whole packet");
                    self.room(wire.len() + ready.system.len())?;
                }
                _ => asked = Some((thread.gone_on(&execution), execution)),
            }
        } else {
            self.audit("packet_request", &detail)?;
        }
        let (thread, execution) = match asked {
            Some(asked) => asked,
            None => {
                let execution = self.ask("model_round_2", &folder, &ready.system, &wire, None)?;
                (Thread::begun(&execution, &folder), execution)
            }
        };
        if more.is_asked {
            self.keep(&execution)?;
        }
        if let Some(problem) = execution.problem() {
            return Err(problem);
        }
        let round = self.read(more.input, execution.final_text.clone().unwrap_or_default(), thread)?;
        match &round.check.report.rejection {
            Some(reason) if !more.is_asked => Err(reason.clone()),
            _ => self.keep(&execution).map(|()| round),
        }
    }

    /// Asks about the notes that the answer names nowhere, in the same session. What it had decided must stay.
    fn completed(
        &mut self, request: &reply_check::Request, check: &Check, prompt: &str, thread: &Thread, input: &str,
    ) -> Result<(Completion, Check), String> {
        let ready = self.ready;
        self.room(render(input)?.len() + prompt.len() + ready.system.len())?;
        let undecided = check.undecided.clone().unwrap_or_default();
        let folder = folder(self.folder.join("packet-completion"))?;
        write(&folder.join("continuation.json"), prompt)?;
        self.audit("completion_request", format!("undecided={}; input_bytes={}", undecided.join(", "), prompt.len()))?;
        self.tell(Tone::Info, format!("the reply decided nothing for {} source(s); asking once more in the same session", undecided.len()));
        let execution = self.ask("model_completion", &folder, &ready.system, prompt, Some(thread))?;
        if let Some(problem) = execution.problem() {
            return Err(problem);
        }
        let completion = Completion {
            reply: execution.final_text.unwrap_or_default(), undecided: undecided.iter().cloned().collect(), before: Some(check.report.outcomes().collect()),
        };
        let merged = self.check(&reply_check::Request { completion: Some(completion.clone()), ..request.clone() })?;
        let decided = merged.report.outcomes().filter(|(id, outcome)| undecided.contains(id) && outcome != "unmentioned").count();
        self.audit("completion_merged", format!("decided {decided} of {}", undecided.len()))?;
        self.tell(Tone::Info, format!("the follow-up decided {decided} of {} source(s)", undecided.len()));
        Ok((Completion { before: None, ..completion }, merged))
    }

    /// Asks for the status lines of the topics that the edits touch, a short request without the packet.
    fn refreshed(&mut self, request: &reply_check::Request, prompt: &str, needed: &[String]) -> Result<(String, Check), String> {
        let contract = STATUS_CONTRACT.trim_end();
        self.room(prompt.len() + contract.len())?;
        let folder = folder(self.folder.join("packet-status"))?;
        write(&folder.join("input.json"), prompt)?;
        let needed = needed.join(", ");
        self.audit("status_request", format!("lines={needed}; input_bytes={}", prompt.len()))?;
        self.tell(Tone::Info, format!("status lines {needed}: {} input bytes", prompt.len()));
        let execution = self.ask("model_status", &folder, contract, prompt, None)?;
        if let Some(problem) = execution.problem() {
            return Err(problem);
        }
        let status = execution.final_text.unwrap_or_default();
        let check = self.check(&reply_check::Request { status: Some(status.clone()), ..request.clone() })?;
        if let Some(reason) = check.report.rejection {
            return Err(reason);
        }
        for (block, reason) in check.report.kept_lines() {
            self.tell(Tone::Info, format!("status line {block} kept as it was: {reason}"));
        }
        Ok((status, check))
    }

    // MARK: - Applying

    fn apply(&mut self, store: &Store, run: &str, agreed: reply_check::Request, before: &Before) -> Result<(Applied, Value), String> {
        if let Some(reason) = stopped(self.asker) {
            return Err(reason.into());
        }
        let packet = &self.ready.packet;
        let receipts = self.ready.ids.iter().zip(&packet.receipts).chain(&packet.previews);
        let receipts: BTreeMap<String, Map<String, Value>> =
            receipts.filter_map(|(id, receipt)| Some((id.clone(), json!(receipt).as_object()?.clone()))).collect();
        let now = self.time();
        let applied = apply::apply(store, apply::Request {
            reply: agreed, run: run.into(), receipts, findings: before.findings(&self.ready.workspace.root),
            comment: "advanced by Wimm after a verified secretary batch".into(),
        }, now)?;
        // A note changed since the check, and nothing of the answer is left to write.
        if let Some(reason) = applied.report.rejection {
            return Err(reason);
        }
        let nothing_written = json!({"summary":applied.report.summary, "reviewed_sources":[], "source_decisions":[], "changed_files":[], "questions":[]});
        if applied.result.is_none() {
            write(&self.folder.join("result.json"), &sorted(&nothing_written))?;
        }
        let _ = self.audit("applied", &applied.report.summary);
        Ok((applied, nothing_written))
    }
}

impl Thread {
    /// `None`: it cannot be gone on with, or at no known price.
    fn begun(execution: &Execution, folder: &Path) -> Option<Thread> {
        let id = execution.session_id.clone().filter(|id| execution.executor == Some(Executor::ClaudeCode) && Uuid::parse_str(id).is_ok())?;
        execution.problem().is_none().then_some(Thread { id, folder: folder.into(), total: execution.cost_usd? })
    }

    fn gone_on(&self, execution: &Execution) -> Option<Thread> {
        let is_same = execution.problem().is_none() && execution.session_id.as_ref() == Some(&self.id);
        is_same.then_some(Thread { total: self.total + execution.cost_usd?, ..self.clone() })
    }

    /// Of the last request alone: Claude Code tells what the whole session has cost.
    fn cost_of(&self, execution: &Execution) -> Option<f64> {
        let total = execution.cost_usd?;
        if total == 0.0 && execution.problem().is_some() {
            return Some(0.0);
        }
        (total >= self.total).then_some(total - self.total)
    }
}
