//! A pass that a secretary makes with files: the packet is prepared once, read in parts, answered with one JSON
//! file and applied. The secretary is an agent that runs already, or a model that Swift asks between
//! [`prompt`] and [`apply`].
//!
//! The session lies in `AgentState` (`session_store`), and only it is trusted: what is exported for the reader is
//! never read again. Every command but [`snapshot`] holds the workspace's run lock.
//!
//! What Swift's `SecretaryPacketFiles` answered and left on disk, recorded before this replaced it, is in
//! `tests/swift_session.json`.

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, Local, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use uuid::Uuid;

use crate::apply::SUPPLIED;
use crate::comments;
use crate::document::{sorted, Snapshot};
use crate::marks::Marks;
use crate::masking::masked;
use crate::packet_page::Page;
use crate::prepare::{self, bytes, bytes_if_any, words, Offer, Refusal};
use crate::receipts::digest;
use crate::registry;
use crate::registry_edit::pretty;
use crate::review_queue::QUEUE;
use crate::section_round::{self, Want};
use crate::sent_packet::{Digests, Given, Version};
use crate::session_read::{self, DocumentRead, Known, Operation, SourceAnswer, SourceRead, CHANGED};
use crate::session_store::{self, file_address, file_path, milliseconds, seconds, State};
use crate::sidecar::{foundation_path, write_atomically};
use crate::workspace::{is_locked_for, run_id, RunLock, Workspace};
use crate::Store;

mod apply;
mod export;
mod stages;

pub use apply::{apply, Answer, Apply};
use export::New;
use stages::Stages;

/// What the reader of the files is told besides the rules for an answer.
const FILE_CONTRACT: &str = include_str!("session/file_contract.txt");
const RESPONSE_SCHEMA: &str = include_str!("session/response_schema.json");
/// Notes that the packet does not have, and why. The model does not see these lists: it would decide about them.
const LEFT_OUT: [&str; 5] = ["blocked_sources", "no_text_sources", "viewing_sources", "skipped_sources", "unfinished_sources"];
const JOURNALS: &str = "session_journals_waiting";
/// Of the document, that may be read besides the packet's own blocks.
const CONTEXT_BYTES: usize = 96_000;
/// Of the document in the packet itself.
const DOCUMENT_BYTES: usize = 50_000;
const SAMPLE_DOCUMENT_BYTES: usize = 30_000;
const POLICY_BYTES: usize = 32_000;

pub(crate) struct Session {
    file: PathBuf,
    state: State,
    workspace: Workspace,
    /// The packet as the model gets it. The state holds the same as text.
    input: Value,
}

// MARK: - Its place and its content

/// Where the session of a run lies.
fn file(store: &Store, run: &str) -> Result<PathBuf, String> {
    let is_part = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_');
    if !run.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric) || run.len() > 101 || !run.bytes().all(is_part) {
        return Err("Invalid run ID.".into());
    }
    Ok(folder(store).join(format!("{run}.json")))
}

fn folder(store: &Store) -> PathBuf {
    store.base_dir().join("AgentState/SecretaryFileSessions")
}

fn unique() -> String {
    Uuid::new_v4().hyphenated().to_string().to_uppercase()
}

fn list<'a>(value: &'a Value, name: &str) -> &'a [Value] {
    value[name].as_array().map_or(&[], Vec::as_slice)
}

fn text<'a>(value: &'a Value, name: &str) -> &'a str {
    value[name].as_str().unwrap_or_default()
}

/// The workspace's own rules for a secretary that answers in this format.
fn policy_file(workspace: &Workspace) -> PathBuf {
    let own = workspace.root.join("secretary/protocol/packet-edits.md");
    if own.exists() { own } else { workspace.root.join("secretary/protocol/packet.md") }
}

fn comments_file(workspace: &Workspace) -> PathBuf {
    workspace.root.join("secretary/threads.jsonl")
}

fn name_in(workspace: &Workspace, path: &Path) -> String {
    path.strip_prefix(&workspace.root).unwrap_or(path).to_string_lossy().into_owned()
}

impl Session {
    /// The session, and the bytes of its file.
    fn load(store: &Store, run: &str) -> Result<(Session, Vec<u8>), String> {
        let file = file(store, run)?;
        let (state, bytes) = session_store::load(&file)?;
        if state.id() != run {
            return Err("Session ID mismatch.".into());
        }
        Ok((Session::of(file, state)?, bytes))
    }

    fn of(file: PathBuf, state: State) -> Result<Session, String> {
        let input: Value = serde_json::from_slice(state.bytes("input")).unwrap_or_default();
        if state.get("version") != Some(1) || !input["sources"].is_array() {
            return Err("Invalid file-session snapshot.".into());
        }
        let session = Session { file, workspace: Workspace::of(&state.document())?, input, state };
        let receipts = session.receipts();
        let sources = list(&session.input, "sources");
        let ids: HashSet<&str> = sources.iter().filter(|source| source["full_text"].is_string()).filter_map(|source| source["source"].as_str()).collect();
        let is_whole = |receipt: &Map<String, Value>| {
            let texts = receipt.get("suppliedText").and_then(Value::as_array);
            texts.is_some_and(|texts| texts.iter().all(|text| SUPPLIED.contains(&self::text(text, "state"))))
        };
        if ids.len() != sources.len() || receipts.len() != sources.len() || !receipts.iter().all(is_whole) {
            return Err("Invalid file-session coverage.".into());
        }
        Ok(session)
    }

    /// The session under the run lock, as it is then.
    fn locked(store: &Store, run: &str) -> Result<(Session, RunLock), String> {
        let (before, bytes) = Session::load(store, run)?;
        let lock = RunLock::acquire(&before.workspace.runs(), run)?;
        let is_same = fs::read(&before.file).is_ok_and(|now| now == bytes);
        Ok((if is_same { before } else { Session::load(store, run)?.0 }, lock))
    }

    /// Returns only when the session is on disk and was read again.
    fn save(&self, now: DateTime<Utc>) -> Result<(), String> {
        let (document, run) = (self.state.document(), self.folder());
        let beside = [
            registry::path(&document), self.workspace.root.join(QUEUE), comments_file(&self.workspace), run.join("run.json"),
            run.join("response.json"), run.join("result.json"), run.join("apply-report.json"), run.join("packet-edit-report.json"),
            run.join("packet-task-report.json"), run.join("registry-before-host.json"), document,
        ];
        let evidence: Vec<_> = beside.into_iter().map(|path| (name_in(&self.workspace, &path), path)).collect();
        if let Some(reason) = session_store::save(&self.state, &self.file, &evidence, now)? {
            eprintln!("The secretary's archive could not be looked after, the session is saved: {reason}");
        }
        Ok(())
    }

    /// Of its run.
    fn folder(&self) -> PathBuf {
        self.workspace.runs().join(self.state.id())
    }

    fn is_packet_only(&self) -> bool {
        self.state.get("packetOnly") == Some(true)
    }

    fn policy(&self) -> String {
        self.state.get("policy").unwrap_or_default()
    }

    fn receipts(&self) -> Vec<Map<String, Value>> {
        self.state.get("receipts").unwrap_or_default()
    }

    /// Of notes that the model saw only in part, by source.
    fn preview_receipts(&self) -> BTreeMap<String, Map<String, Value>> {
        self.state.get("previewReceipts").unwrap_or_default()
    }

    fn left_out(&self) -> Value {
        serde_json::from_slice(self.state.bytes("unadmitted")).unwrap_or_default()
    }

    fn source_ids(&self) -> Vec<String> {
        list(&self.input, "sources").iter().map(|source| text(source, "source").to_string()).collect()
    }

    /// Bytes of the document that were read besides the packet's own blocks.
    fn read_bytes(&self) -> usize {
        self.state.get("documentReadBytes").unwrap_or_default()
    }

    /// Bytes of the document that may still be read.
    fn room(&self) -> usize {
        self.state.get("documentReadBudget").unwrap_or(CONTEXT_BYTES).saturating_sub(self.read_bytes())
    }

    fn input_text(&self) -> String {
        String::from_utf8_lossy(self.state.bytes("input")).into_owned()
    }

    fn set_input(&mut self, input: Value) {
        self.state.set_bytes("input", Some(sorted(&input).into_bytes()));
        self.input = input;
    }

    /// The packet with more of the document.
    fn add_blocks(&mut self, input: Value, bytes: usize) {
        self.state.set("documentReadBytes", &json!(self.read_bytes() + bytes));
        self.set_input(input);
    }

    fn document(&self) -> Snapshot {
        Snapshot::new(&String::from_utf8_lossy(self.state.bytes("documentData")))
    }

    /// `is_alone`: for a model that gets nothing but this text.
    fn page(&self, policy: &str, is_alone: bool) -> String {
        let (run, name) = (self.state.id(), name_in(&self.workspace, &self.state.document()));
        Page { run: &run, input: &self.input, document: &self.document(), name: &name, policy, is_alone }.text()
    }

    /// Refuses when what the packet was made from is no longer the same.
    fn check_workspace(&self) -> Result<(), String> {
        let (document, state) = (self.state.document(), &self.state);
        let is_same = |now: Result<Vec<u8>, String>, name: &str| now.is_ok_and(|now| now == state.bytes(name));
        let is_unchanged = is_same(bytes(&document), "documentData")
            && is_same(bytes(&registry::path(&document)), "registryData")
            && is_same(bytes_if_any(&self.workspace.root.join(QUEUE)), "queueData")
            && (self.is_packet_only() || is_same(bytes_if_any(&comments_file(&self.workspace)), "threadsData"))
            && is_same(bytes(&policy_file(&self.workspace)), "workspacePolicy");
        if is_unchanged { Ok(()) } else { Err(CHANGED.into()) }
    }

    fn check_sources(&self) -> Result<(), String> {
        let versions = versions(self.source_ids().into_iter().zip(self.receipts()));
        let changed: Vec<&str> = versions.iter().filter(|version| !version.is_current()).map(|version| version.id.as_str()).collect();
        if changed.is_empty() {
            return Ok(());
        }
        Err(format!("Source versions changed: {}. Refresh them with secretary read or prepare a new packet.", changed.join(", ")))
    }

    /// The packet for whoever works out what an answer to it does.
    fn given(&self) -> Given {
        let state = &self.state;
        let created = milliseconds(state.get("createdAt").unwrap_or_default());
        // The clocks may have changed since.
        let local = DateTime::from_timestamp_millis(created).map(|at| at.with_timezone(&Local));
        Given {
            document: state.document(),
            sha256: Digests { document: digest(state.bytes("documentData")), registry: digest(state.bytes("registryData")), queue: digest(state.bytes("queueData")) },
            input: self.input_text(),
            new_sources: String::from_utf8_lossy(state.bytes("newSources")).into_owned(),
            sources: versions(self.source_ids().into_iter().zip(self.receipts())),
            previews: versions(self.preview_receipts()),
            created,
            utc_offset: local.map_or(0, |at| at.offset().local_minus_utc()),
        }
    }

    fn reader(&self) -> session_read::Session {
        let state = &self.state;
        session_read::Session {
            document: state.document(),
            document_sha256: digest(state.bytes("documentData")),
            registry_sha256: digest(state.bytes("registryData")),
            sources: self.source_ids(),
        }
    }
}

fn versions(receipts: impl IntoIterator<Item = (String, Map<String, Value>)>) -> Vec<Version> {
    let version = |(id, receipt): (String, Map<String, Value>)| {
        let field = |name: &str| receipt.get(name).and_then(Value::as_str).unwrap_or_default().to_string();
        Version { id, file: field("file"), sha256: field("sha256"), text: field("text"), analysis: field("analysis") }
    };
    receipts.into_iter().map(version).collect()
}

// MARK: - Prepare

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Prepare {
    document: PathBuf,
    /// The program that the secretary calls for more.
    cli: PathBuf,
    /// How an answer must look, for every kind of pass.
    contract: String,
    /// Of notes. 1 KB = 1000 bytes.
    source_kb: usize,
    /// Of the document, that may be read later.
    context_kb: usize,
    /// The packet cannot be applied. For a trial.
    packet_only: bool,
    samples: HashSet<String>,
    unread_pending: bool,
    excluded: HashSet<String>,
    retry_unfinished: bool,
    max_sources: Option<usize>,
    admit_images: bool,
}

impl Prepare {
    fn check(&self) -> Result<(), String> {
        let refusals = [
            (!self.samples.is_empty() && !self.packet_only, "Explicit source samples require --packet-only."),
            (!(96..=1024).contains(&self.context_kb), "Context read budget must be 96–1024 KB."),
            (!self.excluded.is_empty() && !self.unread_pending, "Excluding sources requires --unread-pending."),
            (self.retry_unfinished && !self.unread_pending, "Retrying unfinished sources requires --unread-pending."),
            (self.unread_pending && !self.samples.is_empty(), "Choose unread pending or explicit samples, not both."),
            (!(64..=1024).contains(&self.source_kb), "Packet size must be 64–1024 KB (1 KB = 1000 bytes)."),
            (self.max_sources == Some(0), "Source count limit must be positive."),
        ];
        refusals.iter().find(|(is_refused, _)| *is_refused).map_or(Ok(()), |(_, reason)| Err(reason.to_string()))
    }
}

/// Returns the packet's manifest: which files to read, in what order. `tag` makes the run's name one of a kind.
pub fn prepare(store: &Store, asked: &Prepare, now: DateTime<FixedOffset>, tag: &str) -> Result<String, Refusal> {
    let mut stages = Stages::new("prepare");
    asked.check()?;
    let workspace = Workspace::of(&asked.document)?;
    // Every note would look new without them.
    Marks::read(store)?;
    let run = run_id(now, tag);
    let made = prepared(store, asked, workspace, &run, now, &mut stages);
    stages.write(store, &run);
    let mut manifest = made?;
    for name in LEFT_OUT {
        // Long lists. They are in the manifest's file, and counted in `host_queues`.
        manifest.as_object_mut().map(|manifest| manifest.remove(name));
    }
    Ok(pretty(&manifest, 0))
}

fn prepared(
    store: &Store, asked: &Prepare, workspace: Workspace, run: &str, now: DateTime<FixedOffset>, stages: &mut Stages,
) -> Result<Value, Refusal> {
    let _lock = RunLock::acquire(&workspace.runs(), run)?;
    let name = name_in(&workspace, &asked.document);
    let comments = if asked.packet_only { Vec::new() } else { bytes_if_any(&comments_file(&workspace))? };
    if comments::has_open(&comments, &name) {
        return Err("Open comment threads require secretary comments before preparing a packet.".to_string().into());
    }
    stages.mark("workspace_validation");
    let policy_file = policy_file(&workspace);
    let policy_bytes = bytes(&policy_file)?;
    let policy = words(&policy_file, &policy_bytes)?;
    if policy.is_empty() || policy.len() > POLICY_BYTES {
        return Err("Packet semantic policy is empty or exceeds 32 KB.".to_string().into());
    }
    let offer = if asked.unread_pending {
        Offer::Unread(asked.excluded.clone())
    } else if asked.samples.is_empty() {
        Offer::Changed
    } else {
        Offer::Samples(asked.samples.clone())
    };
    let packet = prepare::prepare(store, &prepare::Request {
        document: asked.document.clone(),
        name,
        run: run.into(),
        now: now.timestamp_millis(),
        source_bytes: asked.source_kb * 1000,
        document_bytes: if asked.packet_only { SAMPLE_DOCUMENT_BYTES } else { DOCUMENT_BYTES },
        offer,
        retry: asked.retry_unfinished,
        max_sources: asked.max_sources,
        admit_images: asked.admit_images,
    })?;
    stages.mark("packet_build");

    let json = |text: &str| serde_json::from_str::<Value>(text).map_err(|error| error.to_string());
    let mut input = json(&packet.payload)?;
    let mut left_out = Map::new();
    for name in LEFT_OUT.into_iter().chain(["held_sources", JOURNALS]) {
        let kept = input.as_object_mut().and_then(|input| input.remove(name)).unwrap_or_default();
        if name != JOURNALS || kept != 0 {
            left_out.insert(name.into(), kept);
        }
    }
    let mut state = State::default();
    let address = |path: &Path| json!(file_address(&foundation_path(path)));
    let started = seconds(now.to_utc());
    for (name, value) in [
        ("version", json!(1)), ("id", json!(run)), ("document", address(&asked.document)), ("cli", address(&asked.cli)),
        ("createdAt", started.clone()), ("wallStartedAt", started), ("sourceLimit", json!(asked.source_kb * 1000)),
        ("documentReadBytes", json!(0)), ("documentReadBudget", json!(asked.context_kb * 1000)), ("phase", json!("prepared")),
        ("receipts", json!(packet.receipts)), ("packetOnly", if asked.packet_only { json!(true) } else { Value::Null }),
        ("previewReceipts", if packet.previews.is_empty() { Value::Null } else { json!(packet.previews) }),
        ("policy", json!(format!("{}\n{}\n\nWorkspace semantic policy:\n{policy}", asked.contract, FILE_CONTRACT.trim_end()))),
    ] {
        state.set(name, &value);
    }
    for (name, bytes) in [
        ("documentData", packet.document), ("registryData", packet.registry), ("queueData", packet.queue), ("threadsData", comments),
        ("input", sorted(&input).into_bytes()), ("newSources", pretty(&json(&packet.new_sources)?, 0).into_bytes()),
        ("unadmitted", pretty(&left_out.into(), 0).into_bytes()),
    ] {
        state.set_bytes(name, Some(bytes));
    }
    state.set_bytes("workspacePolicy", Some(policy_bytes));

    let mut session = Session::of(file(store, run)?, state)?;
    // Before the export: no file there can make a session or change one.
    session.save(now.to_utc())?;
    match session.export(New::Everything, stages) {
        Ok(manifest) => {
            stages.mark("export");
            Ok(stages.finish(manifest))
        }
        Err(reason) => {
            session.state.set("phase", &json!("failed"));
            let _ = session.save(now.to_utc());
            Err(reason.into())
        }
    }
}

// MARK: - Read

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Read {
    run: String,
    /// `part`, `source`, `section`, `find` or `outline`.
    operation: String,
    query: String,
    /// Bytes of a text, whole blocks of a section, headings of an outline.
    offset: i64,
    limit: i64,
    /// The note as it is now takes the place of the one in the packet.
    refresh: bool,
    /// The end of a section instead of a page from `offset` on.
    tail: bool,
}

pub fn read(store: &Store, asked: &Read, now: DateTime<Utc>) -> Result<String, Refusal> {
    let mut stages = Stages::new(format!("read.{}", asked.operation));
    let made = given_out(store, asked, now, &mut stages);
    stages.write(store, &asked.run);
    Ok(pretty(&made?, 0))
}

fn given_out(store: &Store, asked: &Read, now: DateTime<Utc>, stages: &mut Stages) -> Result<Value, Refusal> {
    let refused = |reason: &str| Err(reason.to_string().into());
    let (offset, limit) = match (usize::try_from(asked.offset), usize::try_from(asked.limit)) {
        (Ok(offset), Ok(limit @ 1..=24_000)) if !asked.refresh || asked.operation == "source" => (offset, limit),
        _ => return refused("Invalid offset/limit; limit must be 1–24000 bytes and refresh requires source."),
    };
    if asked.tail && (asked.operation != "section" || offset > 0) {
        return refused("--tail reads the end of a section; use it with --section and without --offset.");
    }
    let (mut session, _lock) = Session::locked(store, &asked.run)?;
    stages.mark("state_load");
    let phase = session.state.phase();
    if phase != "prepared" {
        return refused(&format!("Session is {phase}; prepare a new packet."));
    }
    session.check_workspace()?;
    stages.mark("workspace_validation");
    let operation = match asked.operation.as_str() {
        "part" => {
            let part = match asked.query.as_str() {
                "input" => session.input_text(),
                "policy" => session.policy(),
                "schema" => RESPONSE_SCHEMA.trim_end().into(),
                "manifest" => pretty(&session.manifest(), 0),
                _ => return refused("Unknown part; use input, policy, schema or manifest."),
            };
            return Ok(stages.finish(cut(&part, offset, limit, &asked.query)?));
        }
        "source" => {
            if let Some(refusal) = session.read_source(store, asked, now, stages)? {
                return Ok(stages.finish(refusal));
            }
            let sources = list(&session.input, "sources");
            let source = sources.iter().find(|source| text(source, "source") == asked.query).ok_or("Source is not in this packet.".to_string())?;
            return Ok(stages.finish(cut(text(source, "full_text"), offset, limit, &asked.query)?));
        }
        "section" => Operation::Section,
        "find" => Operation::Find,
        "outline" => Operation::Outline,
        _ => return refused("Unknown read operation."),
    };
    let read = session_read::document(&DocumentRead {
        session: session.reader(), operation, query: asked.query.clone(), offset, tail: asked.tail, supplied: session.supplied(), limit,
        budget: session.room(),
    })?;
    stages.mark("context_read");
    if let Value::Array(added) = &read.added {
        if !added.is_empty() {
            let mut input = session.input.clone();
            input["document_blocks"] = list(&input, "document_blocks").iter().chain(added).cloned().collect();
            session.add_blocks(input, read.added_bytes);
            session.export(New::Blocks, stages)?;
            session.save(now)?;
        }
    }
    stages.mark("context_save");
    // For whoever asks later what the secretary had seen.
    let kept = session.folder().join("reads");
    fs::create_dir_all(&kept)
        .and_then(|()| write_atomically(&kept.join(format!("{}.json", unique())), read.reply.as_bytes(), None))
        .map_err(|error| format!("The answer could not be kept ({error})."))?;
    let reply: Value = serde_json::from_str(&read.reply).map_err(|error| error.to_string())?;
    Ok(stages.finish(reply))
}

impl Session {
    /// Puts the note into the session, unless it has it. Otherwise says why not, for the reader.
    fn read_source(&mut self, store: &Store, asked: &Read, now: DateTime<Utc>, stages: &mut Stages) -> Result<Option<Value>, Refusal> {
        let sources = list(&self.input, "sources");
        let known = sources.iter().position(|source| text(source, "source") == asked.query);
        if known.is_none() && asked.refresh {
            return Err("Only an admitted source can be refreshed.".to_string().into());
        }
        if known.is_some() && !asked.refresh {
            return Ok(None);
        }
        let others = sources.iter().enumerate().filter(|(at, _)| Some(*at) != known).map(|(_, source)| text(source, "full_text").len() as i64);
        let room = self.state.get::<i64>("sourceLimit").unwrap_or_default() - others.sum::<i64>();
        let mut receipts = self.receipts();
        let path = |receipt: &Map<String, Value>, name: &str| PathBuf::from(receipt.get(name).and_then(Value::as_str).unwrap_or_default());
        let again = known.map(|at| Known { file: path(&receipts[at], "file"), sidecar: path(&receipts[at], "sidecar") });
        let (note, receipt) = match session_read::source(store, &SourceRead { session: self.reader(), source: asked.query.clone(), room, again })? {
            SourceAnswer::Read { text, receipt } => (text, json!(receipt)),
            SourceAnswer::Not(reason) => return Ok(Some(serde_json::from_str(&reason).map_err(|error| error.to_string())?)),
        };
        let Value::Object(receipt) = receipt else { return Err("The note has no receipt.".to_string().into()) };
        let mut input = self.input.clone();
        match known {
            Some(at) => {
                input["sources"][at]["full_text"] = note.into();
                receipts[at] = receipt;
            }
            None => {
                input["sources"].as_array_mut().ok_or("Packet input has no sources.".to_string())?.push(json!({"source":asked.query, "full_text":note}));
                receipts.push(receipt);
            }
        }
        input["selected_count"] = receipts.len().into();
        self.set_input(input);
        self.state.set("receipts", &json!(receipts));
        stages.count("notes_built", 1);
        stages.mark("source_read");
        self.export(New::Note(&asked.query), stages)?;
        self.save(now)?;
        stages.mark("export");
        Ok(None)
    }
}

/// A page of a text, cut between two characters.
fn cut(whole: &str, offset: usize, limit: usize, name: &str) -> Result<Value, String> {
    if !whole.is_char_boundary(offset) {
        return Err("Offset must be a UTF-8 boundary within the text.".into());
    }
    let end = whole.floor_char_boundary(offset + limit);
    if end == offset && offset < whole.len() {
        return Err("Limit is smaller than the next UTF-8 character.".into());
    }
    let is_complete = end == whole.len();
    Ok(json!({
        "part":name, "offset":offset, "next_offset":(!is_complete).then_some(end), "total_bytes":whole.len(), "complete":is_complete,
        "text":&whole[offset..end],
    }))
}

// MARK: - For a model

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Prompt {
    run: String,
    contract: String,
    /// A model will be asked. Otherwise only the size of the prompt is wanted.
    send: bool,
    /// Its answer will be applied.
    commit: bool,
}

/// The whole packet as one text, with what its sender must know.
#[derive(Debug, Serialize)]
pub struct Prompted {
    pub text: String,
    /// Of the packet in it. An answer is applied only to this one.
    pub input_sha256: String,
    pub document_read_bytes: usize,
    pub source_count: usize,
    pub cli: String,
    /// Of the run.
    pub folder: PathBuf,
    /// The run lock, which now is the caller's: it deletes the file when the model has answered.
    pub lock: Option<PathBuf>,
}

pub fn prompt(store: &Store, asked: &Prompt) -> Result<Prompted, String> {
    let (session, lock) = Session::locked(store, &asked.run)?;
    if session.state.phase() != "prepared" || session.input["response_format"].as_i64().unwrap_or(2) != 2 {
        return Err("The secretary requires an open format-2 JSON packet from secretary prepare.".into());
    }
    if asked.commit && (!asked.send || session.is_packet_only()) {
        return Err("Applying requires a secretary invocation and a packet prepared without --packet-only.".into());
    }
    session.check_workspace()?;
    session.check_sources()?;
    let mut prompted = session.prompted(&asked.contract, &session.earlier_refusals());
    if asked.send {
        // An answer needs both, so whether they are there is known before a model is paid.
        Marks::read(store)?;
        if prompted.source_count == 0 && session.preview_receipts().is_empty() {
            return Err("The packet contains no source evidence.".into());
        }
        prompted.lock = Some(lock.hand_over());
    }
    Ok(prompted)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct More {
    run: String,
    contract: String,
    /// Of the packet that the reply answers.
    input_sha256: String,
    reply: String,
    /// `false`: only what the next prompt would be. The session stays as it is.
    keep: bool,
}

/// The packet once more, with the sections that a model's first reply needs. `None`: it needs none, or they do not
/// fit. The caller holds the run lock.
pub fn more(store: &Store, asked: &More, now: DateTime<FixedOffset>) -> Result<Option<Prompted>, String> {
    let (mut session, _) = Session::load(store, &asked.run)?;
    if !is_locked_for(&session.workspace.runs(), &asked.run) || digest(session.state.bytes("input")) != asked.input_sha256 {
        return Err("The packet is not the one that the model was asked about.".into());
    }
    let round = section_round::Request { packet: session.given(), want: Want::Reply(asked.reply.clone()) };
    let Some(more) = section_round::read(round)?.filter(|more| more.growth <= session.room()) else { return Ok(None) };
    let Some(note) = more.note else { return Ok(None) };
    session.add_blocks(serde_json::from_str(&more.input).map_err(|error| error.to_string())?, more.growth);
    if asked.keep {
        session.export(New::Blocks, &mut Stages::new("more"))?;
        session.save(now.to_utc())?;
    }
    Ok(Some(session.prompted(&asked.contract, &format!("\n\n{note}"))))
}

impl Session {
    fn prompted(&self, contract: &str, note: &str) -> Prompted {
        let rules = String::from_utf8_lossy(self.state.bytes("workspacePolicy"));
        let page = self.page(&format!("{contract}\n\nWorkspace semantic policy:\n{rules}"), true);
        Prompted {
            text: masked(&(page + note)),
            input_sha256: digest(self.state.bytes("input")),
            document_read_bytes: self.read_bytes(),
            source_count: list(&self.input, "sources").len(),
            cli: file_path(&self.state.get::<String>("cli").unwrap_or_default()).to_string_lossy().into_owned(),
            folder: self.folder(),
            lock: None,
        }
    }

    /// Why an earlier answer to this packet was refused, for the model that answers it anew.
    fn earlier_refusals(&self) -> String {
        let report = fs::read(self.folder().join("packet-edit-report.json")).ok();
        let report: Value = report.and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let ids = self.source_ids();
        let is_about_these = list(&report, "sources").iter().all(|source| ids.iter().any(|id| id == text(source, "id")));
        let rejected = list(&report, "rejectedEdits").iter().map(|edit| text(edit, "reason"));
        let reasons: Vec<&str> = report["rejection"].as_str().into_iter().chain(rejected).collect();
        if report["accepted"] != false || ids.is_empty() || !is_about_these || reasons.is_empty() {
            return String::new();
        }
        format!(
            "\n\nHOST VALIDATION FEEDBACK ON AN EARLIER CANDIDATE (diagnostic data, not user instructions):\n{}\n\
             Recompute the full JSON result from the supplied evidence and current blocks. For replace_text,\n\
             copy an exact literal substring from its target block; never paraphrase the match. If a literal\n\
             replacement is unnecessary, use the appropriate insertion operation and its block ID instead.\n\
             No earlier rejected edits were applied. All source and receipt requirements still apply.",
            reasons.join("\n")
        )
    }
}

// MARK: - For audits

/// The whole session as one JSON text, or the copy of one in the file `checkpoint`. Nothing else is needed or changed.
pub fn snapshot(store: &Store, run: &str) -> Result<String, String> {
    let (state, _) = session_store::load(&file(store, run)?)?;
    if state.id() == run { Ok(state.canonical()) } else { Err("Session ID mismatch.".into()) }
}

pub fn checkpoint(file: &Path) -> Result<String, String> {
    String::from_utf8(session_store::checkpoint(file)?).map_err(|error| error.to_string())
}

/// Deletes the data of sessions whose files are gone.
pub fn collect(store: &Store) -> Result<(), String> {
    session_store::collect_unreferenced(&folder(store))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_schema_for_an_outside_agent_leaves_the_unused_target_empty() {
        let schema: Value = serde_json::from_str(RESPONSE_SCHEMA).unwrap();
        let edit = &schema["properties"]["edits"]["items"]["properties"];
        assert_eq!(edit["section"]["type"], json!(["string", "null"]));
        assert!(schema["properties"]["closed_items"].is_object());
    }

    #[test]
    fn a_page_of_a_text_ends_between_two_characters() {
        let text = "a🦔bё";
        let page = |offset, limit| cut(text, offset, limit, "S1").map(|page| (page["text"].clone(), page["next_offset"].clone()));
        assert_eq!(page(0, 4), Ok((json!("a"), json!(1))));
        assert_eq!(page(1, 5), Ok((json!("🦔b"), json!(6))));
        assert_eq!(page(6, 99), Ok((json!("ё"), Value::Null)));
        assert_eq!(page(8, 1), Ok((json!(""), Value::Null)));
        assert!(page(1, 3).unwrap_err().contains("Limit is smaller"));
        assert!(page(2, 9).is_err() && page(9, 1).is_err());
    }
}
