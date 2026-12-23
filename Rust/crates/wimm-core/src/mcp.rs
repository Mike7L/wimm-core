//! A minimal Model Context Protocol server (JSON-RPC 2.0, one message per line
//! on stdio) over the library: find notes, list recent ones, read one in full,
//! and save discussion as a new Markdown note. Existing notes are never edited.
//!
//! stdout is the protocol: nothing this module reaches may print to it.

#[path = "task_probe.rs"]
mod task_probe;

use std::collections::HashSet;
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::Duration;

use chrono::{DateTime, Local};
use serde::Serialize;
use serde_json::{json, Map, Value};

use crate::changes::{self, Cursor};
use crate::document::{self, DocumentTools};
use crate::fingerprint::ChangeKind;
use crate::helper::Helper;
use crate::library::Library;
use crate::marking;
use crate::marks::{self, Marks};
use crate::pictures;
use crate::privacy;
use crate::recall::{self, Window};
use crate::receipts::{self, QueueReceipt};
use crate::retranscription::{self, Queue};
use crate::review;
use crate::store::Store;

pub const SERVER_NAME: &str = "wimm-rust";
pub const DEFAULT_PROTOCOL_VERSION: &str = "2025-06-18";
/// Comma list of tool names; the server offers and runs only those.
pub const TOOLS_ENV: &str = "WIMM_MCP_TOOLS";
/// The most notes one page of a listing holds. A secretary's run sets it: a page of 50 notes is
/// some 9k tokens that every later turn carries along.
pub const PAGE_LIMIT_ENV: &str = "WIMM_MCP_PAGE_LIMIT";
/// Seconds without a request after which the notes leave the memory, 600 by default; 0 keeps them.
pub const IDLE_ENV: &str = "WIMM_MCP_IDLE_RELEASE_SECONDS";
/// The file that records what a secretary's run has read (`receipts`).
pub const READ_LOG_ENV: &str = "WIMM_SECRETARY_READ_LOG";
/// The files of a secretary's run whose edits `secretary_review_document` shows, as JSON.
pub const REVIEW_ENV: &str = "WIMM_SECRETARY_REVIEW";
const REVIEW_TOOL: &str = "secretary_review_document";

const INSTRUCTIONS: &str = "Wimm is the user's personal voice/file note library. Use search_notes to find \
what the user said or wrote about something, recent_notes for \"what did I record today/this week\", \
changed_notes to catch up on everything edited, transcribed or analyzed since a moment, and get_note to \
read one note in full. A note's date is when it was captured (recording start, or the file's \
own date for an import); \"updated\" is when its file or metadata last changed. Times are the Mac's local \
time unless they carry an offset. Answer only from note text, quote it, and cite the note id and date. \
Say so when nothing matches.\n\nWhen the user asks to save the discussion in Wimm, create_note stores a \
new Markdown note without a model call. It never updates an existing note.\n\nThe secretary marks notes \
it has processed (applied, pending, noise, failed). marked_notes lists them; a mark also says whether the \
note's text or analysis changed since.";
const PICTURE_TOOL: &str = "get_note_image";
const REQUEST_TOOL: &str = "request_retranscription";
/// They change files in `AgentState`, so they must be named in `WIMM_MCP_TOOLS`: a server
/// registered for reading does not start to write with an update.
const WRITING_TOOLS: [&str; 3] = ["mark_notes", "set_pass_boundary", REQUEST_TOOL];
/// Offered only where the Swift `wimm-cli` is installed.
const HELPED_TOOLS: [&str; 2] = [PICTURE_TOOL, REQUEST_TOOL];
const READS_ONLY: &str = "This server reads marks and never sets them.";
const MARKS: &str = "mark_notes sets marks with your own source reference. Marks live outside the notes, so \
marking never counts as a change.";
const BOUNDARY: &str = "set_pass_boundary remembers where a pass ended (changed_notes since: \"last_pass\" starts \
there). Saving a note does not mark sources or move the pass boundary.";
const REQUESTS: &str = "request_retranscription queues a fresh transcription of audio notes; a new transcript then \
shows up in changed_notes (changes: transcript), and the replaced one stays readable in get_note.";

const DATE_HELP: &str = "YYYY-MM-DD, YYYY-MM-DDTHH:MM[:SS] in local time, or ISO 8601 with a zone";
const NOTE_REF_HELP: &str = "note id, an unambiguous prefix of it, or the note's file name \
(Wimm_2026-10-13_01-08-40_BD002026.m4a, its .meta.json, or the name without extension)";
/// These stay in private mode: their answers carry no note text, and a request is refused unless
/// its model runs on the Mac.
const PRIVATE_MODE_TOOLS: [&str; 2] = [REQUEST_TOOL, "retranscription_queue"];
const PRIVATE_MODE_REFUSAL: &str =
    "Wimm is in private mode: notes are not handed to an agent. Nothing was read or saved.";

pub struct McpServer {
    library: Library,
    probe: Option<task_probe::Probe>,
    documents: DocumentTools,
    /// The personal document the `document_*` tools read; never an argument.
    document: Box<dyn Fn() -> Option<std::path::PathBuf> + Send>,
    allowed_tools: Option<HashSet<String>>,
    page_limit: Option<usize>,
    read_log: Option<PathBuf>,
    review: Option<review::Context>,
    helper: Option<Helper>,
    is_private: Box<dyn Fn() -> bool + Send>,
    now: Box<dyn Fn() -> DateTime<Local> + Send>,
}

struct ToolError(String);

impl McpServer {
    pub fn new(store: Store) -> McpServer {
        let allowed_tools = std::env::var(TOOLS_ENV).ok().map(|raw| {
            raw.split(',').map(|name| name.trim().to_string()).filter(|name| !name.is_empty()).collect()
        });
        let document_store = store.clone();
        McpServer {
            library: Library::new(store),
            probe: None,
            documents: DocumentTools::default(),
            document: Box::new(move || document::configured(&document_store)),
            allowed_tools,
            page_limit: std::env::var(PAGE_LIMIT_ENV).ok().and_then(|raw| page_limit(&raw)),
            read_log: std::env::var_os(READ_LOG_ENV).filter(|path| !path.is_empty()).map(PathBuf::from),
            review: std::env::var(REVIEW_ENV).ok().and_then(|raw| review::Context::parse(&raw)),
            helper: Helper::installed(),
            is_private: Box::new(privacy::is_private),
            now: Box::new(Local::now),
        }
    }

    pub fn with_task_probe(mut self) -> Self {
        self.probe = Some(task_probe::Probe::default());
        self
    }

    fn definitions(&self) -> Vec<Value> {
        if self.probe.is_some() {
            return task_probe::tools();
        }
        let mut all = tools(self.page_limit);
        all.extend(document::tools());
        all
    }

    pub fn with_document(mut self, document: impl Fn() -> Option<std::path::PathBuf> + Send + 'static) -> McpServer {
        self.document = Box::new(document);
        self
    }

    pub fn with_private_mode(mut self, is_private: impl Fn() -> bool + Send + 'static) -> McpServer {
        self.is_private = Box::new(is_private);
        self
    }

    pub fn with_clock(mut self, now: impl Fn() -> DateTime<Local> + Send + 'static) -> McpServer {
        self.now = Box::new(now);
        self
    }

    pub fn with_allowed_tools(mut self, tools: Option<HashSet<String>>) -> McpServer {
        self.allowed_tools = tools;
        self
    }

    pub fn with_helper(mut self, helper: Option<Helper>) -> McpServer {
        self.helper = helper;
        self
    }

    pub fn with_page_limit(mut self, limit: Option<usize>) -> McpServer {
        self.page_limit = limit;
        self
    }

    pub fn with_read_log(mut self, log: Option<PathBuf>) -> McpServer {
        self.read_log = log;
        self
    }

    pub fn with_review(mut self, context: Option<review::Context>) -> McpServer {
        self.review = context;
        self
    }

    /// Serves until stdin closes.
    pub fn serve_stdio(&mut self) -> io::Result<()> {
        let idle = idle_release(std::env::var(IDLE_ENV).ok().as_deref());
        let (send, lines) = mpsc::sync_channel(0);
        std::thread::spawn(move || {
            for line in io::stdin().lock().lines() {
                if send.send(line).is_err() {
                    break;
                }
            }
        });
        self.serve(&lines, &mut io::stdout().lock(), idle)
    }

    /// Answers until the client closes. After `idle` without a request the notes are dropped: every
    /// agent session has a server of its own, and most ask only now and then.
    fn serve(
        &mut self, lines: &Receiver<io::Result<String>>, out: &mut impl Write, idle: Option<Duration>,
    ) -> io::Result<()> {
        let mut is_warm = false;
        loop {
            let line = match idle.filter(|_| is_warm) {
                Some(idle) => match lines.recv_timeout(idle) {
                    Err(RecvTimeoutError::Timeout) => {
                        self.library = Library::new(self.library.store().clone());
                        self.documents = DocumentTools::default();
                        is_warm = false;
                        continue;
                    }
                    line => line.ok(),
                },
                None => lines.recv().ok(),
            };
            let Some(line) = line else { return Ok(()) };
            is_warm = true;
            if let Some(reply) = self.handle_line(&line?) {
                out.write_all(reply.as_bytes())?;
                out.write_all(b"\n")?;
                out.flush()?;
            }
        }
    }

    /// One incoming line → the reply line, or `None` for notifications.
    pub fn handle_line(&mut self, line: &str) -> Option<String> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }
        let Ok(Value::Object(message)) = serde_json::from_str::<Value>(trimmed) else {
            return Some(
                json!({"jsonrpc": "2.0", "id": null, "error": {"code": -32700, "message": "Parse error"}})
                    .to_string(),
            );
        };
        // Notifications (no id) never get a reply.
        let id = message.get("id")?.clone();
        let method = message.get("method").and_then(Value::as_str).unwrap_or("");
        let empty = Map::new();
        let params = message.get("params").and_then(Value::as_object).unwrap_or(&empty);

        let result = match method {
            "initialize" => json!({
                "protocolVersion": params.get("protocolVersion").and_then(Value::as_str)
                    .unwrap_or(DEFAULT_PROTOCOL_VERSION),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION")},
                "instructions": if self.probe.is_some() {
                    task_probe::HELP.to_string()
                } else {
                    let mut writing = match ["mark_notes", "set_pass_boundary"].map(|tool| self.allows(tool)) {
                        [false, false] => READS_ONLY.to_string(),
                        [true, false] => MARKS.to_string(),
                        [false, true] => BOUNDARY.to_string(),
                        [true, true] => format!("{MARKS} {BOUNDARY}"),
                    };
                    if self.lists(REQUEST_TOOL) {
                        writing += "\n\n";
                        writing += REQUESTS;
                    }
                    format!("{INSTRUCTIONS} {writing}\n\n{}", document::INSTRUCTIONS)
                },
            }),
            "ping" => json!({}),
            "tools/list" => json!({
                "tools": self.definitions().into_iter().filter(|tool| self.lists(tool["name"].as_str().unwrap_or("")))
                    .collect::<Vec<_>>()
            }),
            "tools/call" => {
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let arguments = params.get("arguments").and_then(Value::as_object).unwrap_or(&empty);
                match self.call_tool(name, arguments) {
                    Ok(content) => json!({"content": content}),
                    Err(ToolError(message)) => {
                        json!({"content": [{"type": "text", "text": message}], "isError": true})
                    }
                }
            }
            _ => {
                return Some(
                    json!({"jsonrpc": "2.0", "id": id,
                           "error": {"code": -32601, "message": format!("Method not found: {method}")}})
                    .to_string(),
                )
            }
        };
        Some(json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string())
    }

    /// Why the tools this session names cannot be served; none when they can.
    pub fn obstacle(&self) -> Option<String> {
        let here: HashSet<String> =
            self.definitions().iter().filter_map(|tool| tool["name"].as_str().map(str::to_string)).collect();
        let mut missing: Vec<String> = self.allowed_tools.iter().flatten().cloned().collect();
        missing.retain(|tool| !here.contains(tool));
        missing.sort();
        if !missing.is_empty() {
            return Some(format!("this server does not have {}", missing.join(", ")));
        }
        if self.helper.is_none() {
            if let Some(tool) = self.allowed_tools.iter().flatten().find(|tool| HELPED_TOOLS.contains(&tool.as_str())) {
                return Some(format!("{tool} needs the Swift wimm-cli, which is not installed"));
            }
        }
        // Marks and the run's log live there, and this server never makes the folder.
        self.has_no_state().then(|| "this library has no AgentState folder".into())
    }

    fn allows(&self, tool: &str) -> bool {
        match &self.allowed_tools {
            Some(allowed) => allowed.contains(tool),
            None => !WRITING_TOOLS.contains(&tool),
        }
    }

    /// Outside a secretary's run there are no edits to review, and the tool is not offered.
    fn lists(&self, tool: &str) -> bool {
        self.allows(tool)
            && (tool != REVIEW_TOOL || self.review.is_some() || self.allowed_tools.is_some())
            && (!HELPED_TOOLS.contains(&tool) || self.helper.is_some())
    }

    /// The parts of the answer.
    fn call_tool(&mut self, name: &str, arguments: &Map<String, Value>) -> Result<Vec<Value>, ToolError> {
        if !self.definitions().iter().any(|tool| tool["name"] == name) || !self.allows(name) {
            return Err(ToolError(format!("Unknown tool: {name}")));
        }
        // Every other tool reads or writes note text, so it fails closed.
        if (self.is_private)() && !PRIVATE_MODE_TOOLS.contains(&name) {
            return Err(ToolError(PRIVATE_MODE_REFUSAL.to_string()));
        }
        if name == PICTURE_TOOL {
            return self.picture(arguments);
        }
        self.text_tool(name, arguments).map(|text| vec![json!({"type": "text", "text": text})])
    }

    fn text_tool(&mut self, name: &str, arguments: &Map<String, Value>) -> Result<String, ToolError> {
        if let Some(probe) = &mut self.probe {
            return probe.call(name, arguments);
        }
        if DocumentTools::handles(name) {
            let path = match (self.document)() {
                Some(path) => Some(path),
                None => self.open_document()?,
            };
            return self.documents.call(path.as_deref(), name, arguments).map_err(ToolError);
        }
        match name {
            "create_note" => {
                let (Some(title), Some(body)) = (
                    arguments.get("title").and_then(Value::as_str),
                    arguments.get("markdown").and_then(Value::as_str),
                ) else {
                    return Err(ToolError("title and markdown are required strings".into()));
                };
                let store = self.library.store().clone();
                let saved = crate::outbox::create(&store, title, body, "agent-discussion", (self.now)())
                    .map_err(|error| ToolError(format!("{error:#}")))?;
                Ok(format!(
                    "{} Markdown note.\nid: {}\nfile: {}",
                    if saved.queued { "Queued" } else { "Created" }, saved.id, saved.path.display()
                ))
            }
            "search_notes" => {
                let query = arguments.get("query").and_then(Value::as_str).unwrap_or("").trim().to_string();
                if query.is_empty() {
                    return Err(ToolError("query is required".into()));
                }
                let window = window(arguments, None)?;
                let limit = self.page(arguments, 10, 50);
                let offset = integer(arguments.get("offset")).unwrap_or(0).max(0) as usize;
                let notes = self.notes()?;
                let page = recall::search(notes, &query, &window, offset, limit);
                Ok(recall::render_search(&page, &query, offset))
            }
            "recent_notes" => {
                let cutoff = integer(arguments.get("days"))
                    .filter(|days| *days > 0)
                    .and_then(|days| recall::days_before((self.now)(), days));
                let window = window(arguments, cutoff)?;
                let include_empty = boolean(arguments.get("include_empty")).unwrap_or(true);
                let limit = self.page(arguments, 20, 100);
                let offset = integer(arguments.get("offset")).unwrap_or(0).max(0) as usize;
                let notes = self.notes()?;
                let page = recall::recent(notes, &window, include_empty, offset, limit);
                Ok(recall::render_recent(&page, offset))
            }
            "get_note" => {
                let reference = arguments.get("id").and_then(Value::as_str).unwrap_or("");
                let full = boolean(arguments.get("full")).unwrap_or(false);
                let store = self.library.store().clone();
                let notes = self.notes()?;
                let note = recall::resolve(notes, reference).map_err(ToolError)?;
                let (text, receipt) =
                    crate::evidence::read_with_receipt(note, full, marks::note_lines(&store, note));
                if let Some(receipt) = receipt {
                    self.record(&receipt, "")?;
                }
                Ok(text)
            }
            "changed_notes" => {
                let word = |name: &str| arguments.get(name).and_then(Value::as_str).unwrap_or("").trim();
                let after = match word("cursor") {
                    "" => None,
                    raw => Some(Cursor::parse(raw).ok_or_else(|| {
                        ToolError(format!("cursor is not one this server returned: \"{raw}\"."))
                    })?),
                };
                let last_pass = word("since").to_lowercase() == "last_pass";
                let skip_unchanged_marked = boolean(arguments.get("skip_unchanged_marked")).unwrap_or(false);
                let needs_marks = last_pass || skip_unchanged_marked || !word("marked_changes").is_empty();
                let marks = if self.has_no_state() && !needs_marks { Marks::default() } else { self.marks()? };
                let since = if last_pass {
                    let none = if self.allows("set_pass_boundary") {
                        "No pass boundary is stored yet; set one with set_pass_boundary."
                    } else {
                        "No pass boundary is stored yet; the secretary has not finished a pass."
                    };
                    Some(marks.pass.as_ref().ok_or_else(|| ToolError(none.into()))?.as_of)
                } else {
                    date(arguments, "since")?
                };
                let query = changes::Query {
                    since: since.or(after.as_ref().and_then(Cursor::since)),
                    after,
                    newest_first: word("order") == "newest_first",
                    limit: self.page(arguments, 50, 200),
                    skip_unchanged_marked,
                    marked_changes: word("marked_changes")
                        .split(',')
                        .filter_map(|kind| ChangeKind::parse(&kind.trim().to_lowercase()))
                        .collect(),
                };
                let new_words = [ChangeKind::Transcript, ChangeKind::Edited];
                let policy = arguments.get("since").and_then(Value::as_str) == Some("last_pass")
                    && query.skip_unchanged_marked
                    && query.newest_first
                    && new_words.iter().all(|kind| query.marked_changes.contains(kind))
                    && query.marked_changes.iter().all(|kind| new_words.contains(kind));
                let as_of = (self.now)();
                let queue = Queue::read(self.library.store());
                let page = changes::render(self.notes()?, &query, &marks, &queue, as_of);
                let (returned, remaining) = (page.returned, page.remaining);
                self.record(&QueueReceipt { initial: query.after.is_none(), policy, returned, remaining }, ".queue")?;
                Ok(page.text)
            }
            "marked_notes" => {
                let store = self.library.store().clone();
                let marks = self.marks()?;
                let filter = marks::Filter {
                    status: arguments.get("status").and_then(Value::as_str).and_then(marks::Status::parse),
                    source: arguments.get("source").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()),
                    changed: boolean(arguments.get("changed_since_mark")).unwrap_or(false),
                };
                let limit = self.page(arguments, 50, 500);
                let offset = integer(arguments.get("offset")).unwrap_or(0).max(0) as usize;
                Ok(marks::render(&marks, &store, self.notes()?, &filter, offset, limit))
            }
            "retranscription_queue" => {
                if self.has_no_state() {
                    return Err(ToolError("This library has no retranscription requests: they stay on the Mac.".into()));
                }
                let queue = Queue::read(self.library.store()).map_err(ToolError)?;
                let state = arguments.get("state").and_then(Value::as_str).and_then(retranscription::State::parse);
                Ok(retranscription::render(&queue, state, page_size(arguments.get("limit"), 50, 500)))
            }
            REVIEW_TOOL => {
                let Some(context) = &self.review else {
                    return Err(ToolError("Document review is only available in a configured secretary run.".into()));
                };
                let page = arguments.get("page").and_then(Value::as_i64);
                let page = page.ok_or_else(|| ToolError("page is required (integer, starting at 0)".into()))?;
                review::review(context, page).map_err(ToolError)
            }
            "mark_notes" => {
                let (store, now) = (self.library.store().clone(), (self.now)());
                marking::mark_notes(&store, self.notes()?, arguments, now).map_err(ToolError)
            }
            REQUEST_TOOL => {
                let (store, now) = (self.library.store().clone(), (self.now)());
                let analyze = boolean(arguments.get("analyze")).unwrap_or(false);
                self.library.refresh().map_err(unread)?;
                let helper = self.helper.as_ref().ok_or_else(no_helper)?;
                let notes = self.library.notes();
                let choice = retranscription::Choice {
                    analyze,
                    is_private: (self.is_private)(),
                    chosen: || helper.hear_model(&store),
                };
                let mut asked = retranscription::request(&store, notes, arguments, now, choice).map_err(ToolError)?;
                if asked.queued > 0 {
                    if let Err(error) = helper.start_worker(&store) {
                        asked.answer += &format!("\n\nThe worker could not be started ({error}): the requests wait for the next one.");
                    }
                }
                Ok(asked.answer)
            }
            "set_pass_boundary" => {
                let as_of = date(arguments, "as_of")?;
                marking::set_pass_boundary(self.library.store(), as_of, arguments, (self.now)()).map_err(ToolError)
            }
            _ => Err(ToolError(format!("Unknown tool: {name}"))),
        }
    }

    /// The document open in Studio, asked on each call: the user may open another one. A mirror
    /// carries its own document and is not this Mac's library.
    fn open_document(&self) -> Result<Option<PathBuf>, ToolError> {
        let store = self.library.store();
        match &self.helper {
            Some(helper) if !store.base_dir().join(".wimm-outbox").exists() => helper
                .document(store)
                .map_err(|error| ToolError(format!("No personal document is configured in WIMM_DOCUMENT. {error}"))),
            _ => Ok(None),
        }
    }

    /// One original picture or PDF page of a note, and what it was drawn from.
    fn picture(&mut self, arguments: &Map<String, Value>) -> Result<Vec<Value>, ToolError> {
        let refuse = |reason: &str| Err(ToolError(reason.into()));
        let page = match arguments.get("page") {
            None | Some(Value::Null) => 1,
            page => match integer(page) {
                Some(page) if page > 0 => page,
                _ => return refuse("page must be an integer, starting at 1"),
            },
        };
        let crop = match arguments.get("crop") {
            None | Some(Value::Null) => None,
            Some(crop) => {
                let sides = ["x", "y", "width", "height"].map(|side| crop.get(side).and_then(Value::as_f64));
                let [Some(x), Some(y), Some(width), Some(height)] = sides else {
                    return refuse("crop requires x, y, width and height as numbers");
                };
                let is_inside = x >= 0.0 && y >= 0.0 && width > 0.0 && height > 0.0;
                if !is_inside || x + width > 1.000001 || y + height > 1.000001 {
                    return refuse("crop must lie within 0 and 1, measured from the bottom left corner");
                }
                Some([x, y, width, height])
            }
        };
        let index = integer(arguments.get("image_index")).unwrap_or(0);
        let reference = arguments.get("id").and_then(Value::as_str).unwrap_or("");
        let store = self.library.store().clone();
        let files = pictures::of(recall::resolve(self.notes()?, reference).map_err(ToolError)?);
        if files.is_empty() {
            return refuse("This note has no original picture or PDF here.");
        }
        let Some(file) = usize::try_from(index).ok().and_then(|index| files.get(index.checked_sub(1)?)) else {
            return Err(ToolError(format!("image_index must be a number from 1 to {}", files.len())));
        };
        let helper = self.helper.as_ref().ok_or_else(no_helper)?;
        let drawn = helper.picture(&store, file, page, crop).map_err(ToolError)?;
        let receipt: Value = serde_json::from_str(&drawn.receipt)
            .map_err(|_| ToolError("The Swift wimm-cli gave no receipt for the picture.".into()))?;
        self.record(&receipt, ".visual")?;
        Ok(vec![
            json!({"type": "text", "text": drawn.receipt}),
            json!({"type": "image", "mimeType": "image/jpeg", "data": drawn.data}),
        ])
    }

    fn page(&self, arguments: &Map<String, Value>, default: usize, max: usize) -> usize {
        let limit = self.page_limit.unwrap_or(max);
        page_size(arguments.get("limit"), default.min(limit), max.min(limit))
    }

    /// Adds to the run's log.
    fn record(&self, receipt: &impl Serialize, extension: &str) -> Result<(), ToolError> {
        let Some(log) = &self.read_log else { return Ok(()) };
        let mut log = log.clone().into_os_string();
        log.push(extension);
        receipts::append(Path::new(&log), receipt).map_err(|error| ToolError(receipts::unrecorded(error)))
    }

    /// A mirror. One that only reads has no outbox to tell it by, but no `AgentState` either.
    fn has_no_state(&self) -> bool {
        let store = self.library.store();
        crate::outbox::directory(store).is_ok_and(|outbox| outbox.is_some())
            || store.base_dir().join("AgentState").try_exists().is_ok_and(|exists| !exists)
    }

    fn marks(&self) -> Result<Marks, ToolError> {
        if self.has_no_state() {
            return Err(ToolError("This library has no secretary's marks: they stay on the Mac.".into()));
        }
        Marks::read(self.library.store()).map_err(ToolError)
    }

    /// The library as it is on disk now; only changed notes are rebuilt.
    fn notes(&mut self) -> Result<&[std::sync::Arc<crate::library::Note>], ToolError> {
        self.library.refresh().map_err(unread)
    }
}

fn unread(error: anyhow::Error) -> ToolError {
    ToolError(format!("Could not read the library: {error:#}"))
}

fn no_helper() -> ToolError {
    ToolError("This needs the Swift wimm-cli, which is not installed here.".into())
}

fn idle_release(raw: Option<&str>) -> Option<Duration> {
    let seconds = raw.and_then(|raw| raw.trim().parse().ok()).unwrap_or(600.0);
    Duration::try_from_secs_f64(seconds).ok().filter(|idle| !idle.is_zero())
}

fn page_limit(raw: &str) -> Option<usize> {
    raw.trim().parse().ok().filter(|limit| *limit > 0)
}

fn tools(page_limit: Option<usize>) -> Vec<Value> {
    let limit = |default: usize, max: usize| match page_limit.filter(|limit| *limit < max) {
        Some(limit) => json!({
            "type": "integer",
            "maximum": limit,
            "description": format!("Max results (default {}, max {limit} in this session — page with the cursor/offset)", default.min(limit)),
        }),
        None => json!({"type": "integer", "description": format!("Max results (default {default}, max {max})")}),
    };
    vec![
        json!({
            "name": "search_notes",
            "description": "Full-text search over all notes (transcripts, titles, summaries, text read off images). Every word of the query must occur in a note (word endings are ignored, so \"подписка\" finds \"подписку\"); Russian and English both work. Try a synonym when nothing matches. Returns best matches with a snippet and a facts line (duration, speech, chars, device, updated).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Words to look for"},
                    "since": {"type": "string", "description": format!("Only notes recorded on/after this time ({DATE_HELP})")},
                    "until": {"type": "string", "description": format!("Only notes recorded before this time ({DATE_HELP})")},
                    "updated_since": {"type": "string", "description": format!("Only notes whose file or metadata changed on/after this time ({DATE_HELP})")},
                    "limit": limit(10, 50),
                    "offset": {"type": "integer", "description": "Skip this many best matches (for the next page)"},
                },
                "required": ["query"],
            },
        }),
        json!({
            "name": "recent_notes",
            "description": "Newest notes first by capture date, optionally within a time window. Use for 'what did I record today / yesterday / this week'. Each note has a facts line: duration, speech (speech / no_speech / failed), chars of text, device, updated.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "days": {"type": "integer", "description": "Only the last N days (1 = since this time yesterday)"},
                    "since": {"type": "string", "description": format!("Only notes recorded on/after this time ({DATE_HELP})")},
                    "until": {"type": "string", "description": format!("Only notes recorded before this time ({DATE_HELP})")},
                    "updated_since": {"type": "string", "description": format!("Only notes whose file or metadata changed on/after this time ({DATE_HELP})")},
                    "include_empty": {"type": "boolean", "description": "false hides silent, failed and textless recordings (default true)"},
                    "limit": limit(20, 100),
                    "offset": {"type": "integer", "description": "Skip this many newest notes (for the next page)"},
                },
            },
        }),
        json!({
            "name": "get_note",
            // What this server can do for a secretary's run, which asks before it starts.
            "x-wimm-read-receipts": 1,
            "x-wimm-text-coverage": 1,
            "x-wimm-image-evidence": 1,
            "x-wimm-document-layout": 1,
            "description": "Read one note: provenance, every labeled text variant (typed or transcribed, heard while recording, earlier transcripts, text read off an image, refined), speakers, transcription diagnostics and image evidence. The variants disagree and none is chosen for you. Image descriptions and refined text are model-written, not user statements. By default the texts share 20,000 characters and near-identical ones collapse; full: true returns every distinct text whole.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {"type": "string", "description": NOTE_REF_HELP},
                    "full": {"type": "boolean", "description": "Return every text variant without truncation (default false)"},
                },
                "required": ["id"],
            },
        }),
        json!({
            "name": PICTURE_TOOL,
            "description": "Supply one original picture or PDF page of a note, optionally a crop: a picture or PDF note has one (image_index 1), a recording has its screenshots in the order of their names. crop uses normalized bottom-left coordinates on the oriented page. This sends image content to the agent; refused in private mode. The receipt attests supplied pixels, not factual accuracy. No file paths accepted.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {"type": "string", "description": NOTE_REF_HELP},
                    "image_index": {"type": "integer", "minimum": 1, "description": "Which picture of the note, from 1"},
                    "page": {"type": "integer", "minimum": 1, "description": "1-based PDF page; pictures only accept 1"},
                    "crop": {
                        "type": "object",
                        "properties": {
                            "x": {"type": "number"}, "y": {"type": "number"},
                            "width": {"type": "number"}, "height": {"type": "number"},
                        },
                        "required": ["x", "y", "width", "height"],
                        "additionalProperties": false,
                    },
                },
                "required": ["id", "image_index"],
                "additionalProperties": false,
            },
        }),
        json!({
            "name": "changed_notes",
            "x-wimm-queue-receipts": 1,
            "description": "Notes whose text, transcript, analysis or metadata changed at or after a moment — old notes included — oldest change first. Page with the returned next_cursor until remaining is 0; keep the last cursor (or as_of) as the start of your next pass. Change times come from file and sidecar modification times, so a sync or status write also counts as a change; each note says what changed (changes: transcript / analysis / edited / sync / metadata — read from the timestamps Wimm stores, a hint rather than a diff) and, when the secretary marked it, whether its text or analysis changed since the mark.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "since": {"type": "string", "description": format!("Changed on/after this moment ({DATE_HELP}), or \"last_pass\" for the end of the secretary's last pass. A cursor remembers it, so later pages need only the cursor. Omit on the first page to list the whole library")},
                    "cursor": {"type": "string", "description": "next_cursor of the previous page"},
                    "skip_unchanged_marked": {"type": "boolean", "description": "true hides marked notes whose text and analysis are unchanged since the mark — a sync or metadata write alone does not bring them back (default false)"},
                    "marked_changes": {"type": "string", "description": "Comma list of change kinds (transcript, analysis, edited, sync, metadata). A marked note is listed only if one of these changed since `since`; unmarked notes are always listed. E.g. \"transcript,edited\" skips marked notes that were only re-analyzed or synced"},
                    "order": {"type": "string", "enum": ["oldest_first", "newest_first"], "description": "oldest_first (default) or newest_first. Pass the same order with every cursor"},
                    "limit": limit(50, 200),
                },
            },
        }),
        json!({
            "name": "marked_notes",
            "description": "Notes the secretary marked, newest mark first, with status, source, and whether the text or analysis changed since the mark.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "status": {"type": "string", "enum": ["applied", "pending", "noise", "failed"], "description": "Only this status"},
                    "source": {"type": "string", "description": "Only this source reference"},
                    "changed_since_mark": {"type": "boolean", "description": "true: only notes whose text or analysis changed after the mark"},
                    "limit": limit(50, 500),
                    "offset": {"type": "integer", "description": "Skip this many (for the next page)"},
                },
            },
        }),
        json!({
            "name": "retranscription_queue",
            "description": "Retranscription requests and their outcome, newest first: queued, running, done (speech with old → new word counts / no_speech) or failed.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "state": {"type": "string", "enum": ["queued", "running", "done", "failed"], "description": "Only requests in this state"},
                    "limit": {"type": "integer", "description": "Max results (default 50, max 500)"},
                },
            },
        }),
        json!({
            "name": REVIEW_TOOL,
            "description": "Read the final document edits, with old text and new text plus context. Only available in a configured secretary run. Read every page after the last edit; Wimm records supplied coverage, not semantic correctness. Page numbers start at 0.",
            "inputSchema": {
                "type": "object",
                "properties": {"page": {"type": "integer", "minimum": 0}},
                "required": ["page"],
            },
        }),
        json!({
            "name": REQUEST_TOOL,
            "description": "Queue a fresh transcription of audio notes (empty, failed, looped or no-speech transcripts). Runs in the background on the Mac, one note at a time, and survives this session ending. The new transcript replaces the current one, which stays readable in get_note as an earlier transcript; a no-speech verdict never replaces existing text. When done the note shows up in changed_notes with changes: transcript, and get_note / retranscription_queue show the outcome. Costs a cloud call per note unless model is parakeet:ultra (on-device); in private mode only parakeet:ultra is accepted.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ids": {"type": "array", "items": {"type": "string"}, "description": format!("Notes to retranscribe (max 200): {NOTE_REF_HELP}")},
                    "model": {"type": "string", "description": "Transcription model, e.g. gemini-3-flash-preview or parakeet:ultra (default: the model chosen in Wimm Settings)"},
                    "analyze": {"type": "boolean", "description": "Re-run the note analysis (title, summary, refined text) after a transcript with speech. Default false: it is a paid cloud model call per note, so ask only when the user wants it"},
                    "reason": {"type": "string", "description": "Why — kept with the request"},
                },
                "required": ["ids"],
            },
        }),
        json!({
            "name": "mark_notes",
            "description": "Record your processing status on notes: applied (built into your knowledge base), pending, noise, failed — or clear to remove the mark. Stored in Wimm outside the notes, so a mark never changes a note or brings it into changed_notes. Each mark keeps a fingerprint of the note's text and analysis as they are now, so later listings can tell you whether the note changed since.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "marks": {
                        "type": "array",
                        "description": format!("Up to {} marks", marking::MAX_MARKS),
                        "items": {
                            "type": "object",
                            "properties": {
                                "id": {"type": "string", "description": NOTE_REF_HELP},
                                "status": {"type": "string", "enum": ["applied", "pending", "noise", "failed", "clear"]},
                                "source": {"type": "string", "description": "Your reference, e.g. S1157 (max 64 chars)"},
                                "comment": {"type": "string", "description": "Short note (max 500 chars)"},
                            },
                            "required": ["id", "status"],
                        },
                    },
                },
                "required": ["marks"],
            },
        }),
        json!({
            "name": "set_pass_boundary",
            "description": "Remember where your pass ended: the as_of (or the last next_cursor) of the changed_notes walk you finished. changed_notes since: \"last_pass\" then starts there; changed_notes and marked_notes show it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "as_of": {"type": "string", "description": format!("The moment the pass covers up to ({DATE_HELP}); usually as_of from changed_notes")},
                    "cursor": {"type": "string", "description": "Alternatively the last next_cursor: its change time becomes the boundary"},
                    "comment": {"type": "string", "description": "Short note (max 500 chars)"},
                },
            },
        }),
        json!({
            "name": "create_note",
            "description": "Save a new Markdown note from the discussion when the user asks to save it in Wimm. Creates a .md file in the ordinary note library; preserves the Markdown verbatim. Does not edit existing notes or call a model. Returns the note id and file path. Each call creates a new note; do not retry blindly after an uncertain result. Unavailable in private mode.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "Note title (non-empty, up to 1,000 UTF-8 bytes)"},
                    "markdown": {"type": "string", "description": "Complete Markdown body (non-empty, up to 1,000,000 UTF-8 bytes)"},
                },
                "required": ["title", "markdown"],
                "additionalProperties": false,
            },
        }),
    ]
}

// MARK: - Arguments

fn date(arguments: &Map<String, Value>, name: &str) -> Result<Option<DateTime<Local>>, ToolError> {
    match arguments.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(raw)) if raw.trim().is_empty() => Ok(None),
        Some(Value::String(raw)) => {
            recall::parse_date(raw).map(Some).map_err(|error| ToolError(format!("{name}: {error}")))
        }
        Some(_) => Err(ToolError(format!("{name} must be a string ({DATE_HELP})"))),
    }
}

fn window(arguments: &Map<String, Value>, cutoff: Option<DateTime<Local>>) -> Result<Window, ToolError> {
    let since = match (date(arguments, "since")?, cutoff) {
        (Some(since), Some(cutoff)) => Some(since.max(cutoff)),
        (since, cutoff) => since.or(cutoff),
    };
    Ok(Window { since, until: date(arguments, "until")?, updated_since: date(arguments, "updated_since")? })
}

/// Clients send numbers as numbers or as strings.
fn integer(value: Option<&Value>) -> Option<i64> {
    match value? {
        Value::Number(number) => number.as_i64().or_else(|| number.as_f64().map(|f| f as i64)),
        Value::String(text) => text.trim().parse().ok(),
        _ => None,
    }
}

fn boolean(value: Option<&Value>) -> Option<bool> {
    match value? {
        Value::Bool(flag) => Some(*flag),
        Value::Number(number) => match number.as_f64()? {
            1.0 => Some(true),
            0.0 => Some(false),
            _ => None,
        },
        Value::String(text) => match text.trim().to_lowercase().as_str() {
            "true" | "1" | "yes" => Some(true),
            "false" | "0" | "no" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

fn page_size(value: Option<&Value>, default: usize, max: usize) -> usize {
    integer(value).filter(|n| *n > 0).map(|n| (n as usize).min(max)).unwrap_or(default)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn server() -> (tempfile::TempDir, McpServer) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let rec = store.recordings_dir();
        fs::write(rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.txt"), "Оплатил подписку на журнал").unwrap();
        fs::write(rec.join("Wimm_2026-11-02_10-00-00_BBBBBBBB.txt"), "Купить молоко и хлеб").unwrap();
        let server = McpServer::new(store).with_private_mode(|| false).with_allowed_tools(None).with_helper(None);
        (dir, server)
    }

    fn call(server: &mut McpServer, name: &str, arguments: Value) -> (String, bool) {
        let request = json!({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                             "params": {"name": name, "arguments": arguments}});
        let reply: Value = serde_json::from_str(&server.handle_line(&request.to_string()).unwrap()).unwrap();
        assert_eq!(reply["id"], 7);
        let result = &reply["result"];
        (
            result["content"][0]["text"].as_str().unwrap().to_string(),
            result["isError"].as_bool().unwrap_or(false),
        )
    }

    #[test]
    fn protocol_basics() {
        let (_dir, mut server) = server();
        let init: Value = serde_json::from_str(
            &server
                .handle_line(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
        assert_eq!(init["result"]["serverInfo"]["name"], SERVER_NAME);

        assert!(server.handle_line(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).is_none());
        assert!(server.handle_line("   ").is_none());

        let list: Value =
            serde_json::from_str(&server.handle_line(r#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#).unwrap())
                .unwrap();
        let names: Vec<&str> =
            list["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(
            names,
            [
                "search_notes", "recent_notes", "get_note", "changed_notes", "marked_notes",
                "retranscription_queue", "create_note", "document_outline", "document_section", "document_find", "document_blocks", "document_open_items"
            ]
        );
        assert_eq!(list["id"], "a");

        let unknown: Value =
            serde_json::from_str(&server.handle_line(r#"{"jsonrpc":"2.0","id":2,"method":"nope"}"#).unwrap()).unwrap();
        assert_eq!(unknown["error"]["code"], -32601);
        let garbage: Value = serde_json::from_str(&server.handle_line("{oops").unwrap()).unwrap();
        assert_eq!(garbage["error"]["code"], -32700);
    }

    #[test]
    fn search_recent_and_get() {
        let (_dir, mut server) = server();
        let (found, error) = call(&mut server, "search_notes", json!({"query": "подписка"}));
        assert!(!error && found.starts_with("1 note(s) match"), "{found}");
        assert!(found.contains("подписку на журнал"));

        let (none, _) = call(&mut server, "search_notes", json!({"query": "самолёт"}));
        assert_eq!(none, "No notes match \"самолёт\".");

        let (recent, _) = call(&mut server, "recent_notes", json!({"limit": "1"}));
        assert!(recent.starts_with("2 note(s) in that window (1–1 of 2)"), "{recent}");
        assert!(recent.contains("Купить молоко"));

        let id = recent.split(['[', ']']).nth(1).unwrap().to_string();
        let (note, error) = call(&mut server, "get_note", json!({"id": &id[..8]}));
        assert!(!error && note.ends_with("--- primary document ---\nКупить молоко и хлеб"), "{note}");

        let (every, error) = call(&mut server, "recent_notes", json!({"days": 1_000_000_000i64}));
        assert!(!error && every.starts_with("2 note(s)"), "{every}");

        let (bad_date, error) = call(&mut server, "recent_notes", json!({"since": "вчера"}));
        assert!(error && bad_date.starts_with("since:"), "{bad_date}");
        let (missing, error) = call(&mut server, "get_note", json!({"id": "FFFFFFFF"}));
        assert!(error && missing.contains("No note matches"));
    }

    #[test]
    fn get_note_cuts_long_text_unless_full() {
        let (dir, mut server) = server();
        let path = Store::at(dir.path()).recordings_dir().join("Wimm_2026-11-03_10-00-00_CCCCCCCC.txt");
        fs::write(path, "я".repeat(recall::MAX_NOTE_CHARS + 10)).unwrap();
        for (full, is_cut) in [(json!(null), true), (json!(false), true), (json!(true), false), (json!(1), false)] {
            let arguments = json!({"id": "Wimm_2026-11-03_10-00-00_CCCCCCCC.txt", "full": full});
            let (text, error) = call(&mut server, "get_note", arguments);
            assert!(!error && text.contains("[truncated, 20010 characters total]") == is_cut, "{full}");
        }
    }

    #[test]
    fn a_mirror_names_the_place_of_the_marks() {
        let (dir, mut server) = server();
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        for (tool, arguments) in [
            ("marked_notes", json!({})),
            ("changed_notes", json!({"since": "last_pass"})),
            ("changed_notes", json!({"skip_unchanged_marked": true})),
            ("changed_notes", json!({"marked_changes": "edited", "since": "2026-01-01"})),
        ] {
            let (text, error) = call(&mut server, tool, arguments);
            assert!(error && text.contains("stay on the Mac"), "{tool}: {text}");
        }
        let (text, error) = call(&mut server, "changed_notes", json!({}));
        assert!(!error && text.starts_with("total: 2\n"), "{text}");
    }

    /// Only a server started for it writes marks; it then finds what it wrote.
    #[test]
    fn writing_tools_must_be_named() {
        let (dir, mut server) = server();
        fs::create_dir(dir.path().join("AgentState")).unwrap();
        let ask = |server: &mut McpServer, method: &str| {
            server.handle_line(&json!({"jsonrpc": "2.0", "id": 1, "method": method}).to_string()).unwrap()
        };
        let mark = json!({"marks": [{"id": "Wimm_2026-11-02_10-00-00_BBBBBBBB", "status": "applied", "source": "S1"}]});
        for (tool, arguments) in [("mark_notes", mark.clone()), ("set_pass_boundary", json!({"as_of": "2026-11-02"}))] {
            assert!(!ask(&mut server, "tools/list").contains(tool));
            assert_eq!(call(&mut server, tool, arguments), (format!("Unknown tool: {tool}"), true));
        }
        assert!(ask(&mut server, "initialize").contains(READS_ONLY));
        assert_eq!(fs::read_dir(dir.path().join("AgentState")).unwrap().count(), 0);

        let named = ["mark_notes", "set_pass_boundary", "marked_notes", "changed_notes"].map(String::from);
        let mut server = server.with_allowed_tools(Some(HashSet::from(named)));
        assert!(ask(&mut server, "tools/list").contains("mark_notes"));
        assert!(!ask(&mut server, "initialize").contains(READS_ONLY));
        let (text, _) = call(&mut server, "changed_notes", json!({"since": "last_pass"}));
        assert!(text.contains("set one with set_pass_boundary"), "{text}");
        call(&mut server, "mark_notes", mark.clone());
        call(&mut server, "set_pass_boundary", json!({"as_of": "2026-11-02"}));
        let (text, error) = call(&mut server, "marked_notes", json!({}));
        assert!(!error && text.contains("mark: applied · source S1") && text.contains("last_pass: 2026-11-02"), "{text}");

        let before = fs::read(dir.path().join("AgentState").join("marks.json")).unwrap();
        let mut private = server.with_private_mode(|| true);
        for tool in ["mark_notes", "set_pass_boundary"] {
            assert!(call(&mut private, tool, mark.clone()).0.contains("private mode"));
        }
        assert_eq!(fs::read(dir.path().join("AgentState").join("marks.json")).unwrap(), before);
    }

    #[cfg(unix)]
    #[test]
    fn a_picture_is_drawn_by_the_helper() {
        let (dir, server) = server();
        let recordings = server.library.store().recordings_dir();
        fs::write(recordings.join("Wimm_2026-11-03_10-00-00_CCCCCCCC.png"), "x").unwrap();
        let ask = |changes: Value| {
            let mut all = json!({"id": "Wimm_2026-11-03_10-00-00_CCCCCCCC", "image_index": 1});
            all.as_object_mut().unwrap().extend(changes.as_object().unwrap().clone());
            all
        };
        let mut server = server;
        assert!(!listed(&mut server).iter().any(|tool| tool["name"] == PICTURE_TOOL));
        assert!(call(&mut server, PICTURE_TOOL, ask(json!({}))).0.contains("not installed"));

        let log = dir.path().join("run.jsonl");
        let helper = crate::helper::tests::script(dir.path(), r#"echo '{"receipt":"{\"page\":1}","data":"SlBH"}'"#);
        let mut server = server.with_helper(Some(helper)).with_read_log(Some(log));
        assert!(listed(&mut server).iter().any(|tool| tool["name"] == PICTURE_TOOL));
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                             "params": {"name": PICTURE_TOOL, "arguments": ask(json!({"page": "1"}))}});
        let reply: Value = serde_json::from_str(&server.handle_line(&request.to_string()).unwrap()).unwrap();
        assert_eq!(
            reply["result"]["content"],
            json!([{"type": "text", "text": "{\"page\":1}"}, {"type": "image", "mimeType": "image/jpeg", "data": "SlBH"}])
        );
        let receipts = || fs::read_to_string(dir.path().join("run.jsonl.visual")).unwrap();
        assert_eq!(receipts(), "{\"page\":1}\n");

        let half = |x: f64, width: f64| json!({"crop": {"x": x, "y": 0, "width": width, "height": 1}});
        assert!(!call(&mut server, PICTURE_TOOL, ask(half(0.5, 0.5))).1);
        for (changes, reason) in [
            (json!({"image_index": 2}), "from 1 to 1"), (json!({"image_index": -1}), "from 1 to 1"),
            (json!({"page": 0}), "page must"), (json!({"crop": "all"}), "crop requires"),
            (half(0.6, 0.5), "crop must"), (half(0.5, 0.0), "crop must"),
            (json!({"id": "Wimm_2026-11-02_10-00-00_BBBBBBBB"}), "no original picture"), (json!({"id": "nope"}), "nope"),
        ] {
            let (text, error) = call(&mut server, PICTURE_TOOL, ask(changes));
            assert!(error && text.contains(reason), "{reason}: {text}");
        }
        assert_eq!(receipts().lines().count(), 2, "only what was supplied");
    }

    #[cfg(unix)]
    #[test]
    fn the_document_open_in_studio_is_found_on_each_call() {
        let (dir, mut server) = server();
        server.document = Box::new(|| None);
        let helper = crate::helper::tests::script(dir.path(), r#"cat "$WIMM_BASE_DIR/answer""#);
        let mut server = server.with_helper(Some(helper));
        for (name, title) in [("one.md", "Маяк"), ("two.md", "Причал")] {
            let file = dir.path().join(name);
            fs::write(&file, format!("# {title}\n\nТекст.\n")).unwrap();
            fs::write(dir.path().join("answer"), json!({"path": file}).to_string()).unwrap();
            let (text, error) = call(&mut server, "document_outline", json!({}));
            assert!(!error && text.contains(title), "{text}");
        }
        fs::write(dir.path().join("answer"), "{}").unwrap();
        let (text, error) = call(&mut server, "document_outline", json!({}));
        assert!(error && text.contains("No personal document"), "{text}");
        fs::remove_file(dir.path().join("answer")).unwrap();
        assert!(call(&mut server, "document_outline", json!({})).0.contains("did not answer"));
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        assert!(!call(&mut server, "document_outline", json!({})).0.contains("did not answer"));
    }

    #[cfg(unix)]
    #[test]
    fn a_request_must_be_named_and_starts_the_worker() {
        let (dir, server) = server();
        let state = dir.path().join("AgentState");
        fs::create_dir(&state).unwrap();
        let recording = "Wimm_2026-11-03_10-00-00_CCCCCCCC";
        fs::write(server.library.store().recordings_dir().join(format!("{recording}.m4a")), "x").unwrap();
        let helper = || crate::helper::tests::script(dir.path(), r#"[ "$2" = hear-model ] && echo '{"model":"chosen"}' || echo "$*""#);
        let named = || Some(HashSet::from([REQUEST_TOOL.to_string()]));
        let mut server = server.with_helper(Some(helper()));
        assert!(call(&mut server, REQUEST_TOOL, json!({"ids": [recording]})).0.starts_with("Unknown tool"));

        let mut server = server.with_allowed_tools(named()).with_private_mode(|| true);
        let (text, error) = call(&mut server, REQUEST_TOOL, json!({"ids": [recording]}));
        assert!(error && text.contains("chosen would send the audio to the cloud"), "{text}");
        assert!(!state.join("retranscription-queue.json").exists());
        let mut server = server.with_private_mode(|| false).with_helper(None);
        assert!(server.obstacle().unwrap().contains("needs the Swift wimm-cli"));
        assert!(call(&mut server, REQUEST_TOOL, json!({"ids": [recording]})).1);
        assert_eq!(fs::read_dir(&state).unwrap().count(), 0);

        let mut server = server.with_helper(Some(helper()));
        assert_eq!(server.obstacle(), None);
        let (text, error) = call(&mut server, REQUEST_TOOL, json!({"ids": [recording], "analyze": true}));
        assert!(!error && text.starts_with("1 of 1 queued with chosen, analysis after speech; 1 open"), "{text}");
        let log = state.join("retranscription-worker.log");
        for _ in 0..200 {
            if fs::read_to_string(&log).is_ok_and(|log| log == "transcript drain-queue\n") {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        panic!("no worker: {:?}", fs::read_to_string(&log));
    }

    /// A folder in place of the file: there, but not readable as one.
    #[test]
    fn marks_that_cannot_be_opened_are_never_no_marks() {
        let (dir, mut server) = server();
        fs::create_dir_all(dir.path().join("AgentState").join("marks.json")).unwrap();
        for tool in ["changed_notes", "marked_notes"] {
            let (text, error) = call(&mut server, tool, json!({}));
            assert!(error && text.starts_with("AgentState/marks.json cannot be read ("), "{tool}: {text}");
        }
        let (text, error) = call(&mut server, "get_note", json!({"id": "Wimm_2026-11-02_10-00-00_BBBBBBBB"}));
        assert!(!error && text.contains("\nmark: unknown (") && text.ends_with("Купить молоко и хлеб"), "{text}");
    }

    #[test]
    fn a_queue_that_cannot_be_opened_is_never_an_empty_one() {
        let (dir, mut server) = server();
        fs::create_dir_all(dir.path().join("AgentState").join("retranscription-queue.json")).unwrap();
        let (text, error) = call(&mut server, "retranscription_queue", json!({}));
        assert!(error && text.starts_with("AgentState/retranscription-queue.json cannot be read ("), "{text}");
        let (text, error) = call(&mut server, "changed_notes", json!({}));
        assert!(!error && text.contains("\nretranscriptions: unknown (") && text.contains("Купить молоко"), "{text}");
        let (text, error) = call(&mut server, "get_note", json!({"id": "Wimm_2026-11-02_10-00-00_BBBBBBBB"}));
        assert!(!error && text.contains("\nretranscription: unknown (") && text.ends_with("Купить молоко и хлеб"), "{text}");
    }

    #[test]
    fn an_idle_server_drops_the_notes_and_finds_them_again() {
        let (_dir, mut server) = server();
        let ask = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "recent_notes", "arguments": {}}});
        for (idle, kept) in [(Some(Duration::from_millis(50)), 0), (None, 2)] {
            let (send, lines) = mpsc::sync_channel(0);
            let request = ask.to_string();
            let client = std::thread::spawn(move || {
                for _ in 0..2 {
                    send.send(Ok(request.clone())).unwrap();
                    std::thread::sleep(Duration::from_millis(500));
                }
            });
            let mut out = Vec::new();
            server.serve(&lines, &mut out, idle).unwrap();
            client.join().unwrap();
            let out = String::from_utf8(out).unwrap();
            assert_eq!(out.lines().filter(|answer| answer.contains("Купить молоко")).count(), 2, "{out}");
            assert_eq!(server.library.notes().len(), kept, "{idle:?}");
        }
        assert_eq!(idle_release(None), Some(Duration::from_secs(600)));
        assert_eq!((idle_release(Some("0")), idle_release(Some("x"))), (None, Some(Duration::from_secs(600))));
        assert_eq!(idle_release(Some("1.5")), Some(Duration::from_millis(1500)));
    }

    #[test]
    fn a_page_limit_is_a_positive_number() {
        for (raw, limit) in [("20", Some(20)), (" 20 ", Some(20)), ("0", None), ("-1", None), ("", None), ("many", None)] {
            assert_eq!(page_limit(raw), limit, "{raw:?}");
        }
    }

    #[test]
    fn what_the_log_cannot_record_is_not_shown() {
        let (dir, server) = server();
        let note = "Wimm_2026-11-02_10-00-00_BBBBBBBB";
        fs::write(dir.path().join("Recordings").join(format!("{note}.meta.json")), "{}").unwrap();
        let log = dir.path().join("AgentState").join("SecretaryReads").join("run.jsonl");
        let mut server = server.with_read_log(Some(log.clone()));
        let calls = [("get_note", json!({"id": note})), ("changed_notes", json!({}))];
        for (tool, arguments) in calls.clone() {
            assert!(call(&mut server, tool, arguments).1, "{tool} without AgentState");
        }
        assert!(!dir.path().join("AgentState").exists());
        fs::create_dir(dir.path().join("AgentState")).unwrap();
        for (tool, arguments) in calls.clone() {
            let (text, error) = call(&mut server, tool, arguments);
            assert!(!error && text.contains("Купить молоко"), "{tool}: {text}");
        }
        let queue = log.with_file_name("run.jsonl.queue");
        for file in [&log, &queue] {
            assert_eq!(fs::read_to_string(file).unwrap().lines().count(), 1);
            fs::remove_file(file).unwrap();
            fs::create_dir(file).unwrap();
        }
        for (tool, arguments) in calls {
            let (text, error) = call(&mut server, tool, arguments);
            assert!(error && text.starts_with("The run's log could not record") && !text.contains("молоко"), "{tool}: {text}");
        }
    }

    fn listed(server: &mut McpServer) -> Vec<Value> {
        let reply = server.handle_line(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#).unwrap();
        serde_json::from_str::<Value>(&reply).unwrap()["result"]["tools"].as_array().unwrap().clone()
    }

    /// The list of Swift's `SecretaryCLICheck`: without one of these a run does not start.
    #[test]
    fn a_secretary_run_finds_what_it_asks_for() {
        let needed = [
            ("search_notes", vec!["query", "limit"]),
            ("get_note", vec!["id", "full"]),
            ("recent_notes", vec!["since", "limit"]),
            ("secretary_review_document", vec!["page"]),
            ("changed_notes", vec!["since", "cursor", "skip_unchanged_marked", "marked_changes", "order", "limit"]),
            ("marked_notes", vec!["changed_since_mark", "limit"]),
        ];
        let named = needed.iter().map(|(tool, _)| tool.to_string()).collect();
        let (_dir, server) = server();
        let mut server = server.with_allowed_tools(Some(named)).with_page_limit(Some(20));
        let tools = listed(&mut server);
        assert_eq!(tools.len(), needed.len());
        for (name, arguments) in needed {
            let tool = tools.iter().find(|tool| tool["name"] == name).unwrap();
            let properties = &tool["inputSchema"]["properties"];
            for argument in arguments {
                assert!(properties[argument].is_object(), "{name}.{argument}");
                assert!(argument != "limit" || properties[argument]["maximum"] == 20, "{name}.limit");
            }
            let marks: &[&str] = match name {
                "get_note" => &["read-receipts", "text-coverage", "image-evidence", "document-layout"],
                "changed_notes" => &["queue-receipts"],
                _ => &[],
            };
            for mark in marks {
                assert_eq!(tool[format!("x-wimm-{mark}")], 1, "{name}: {mark}");
            }
        }
    }

    #[test]
    fn edits_are_reviewed_only_in_a_run_and_not_in_private_mode() {
        let (dir, mut server) = server();
        let is_listed = |server: &mut McpServer| listed(server).iter().any(|tool| tool["name"] == REVIEW_TOOL);
        assert!(!is_listed(&mut server));
        let (text, error) = call(&mut server, REVIEW_TOOL, json!({"page": 0}));
        assert!(error && text.contains("only available in a configured secretary run"), "{text}");

        let path = |name: &str| dir.path().join(name);
        fs::write(path("me.md"), "Новое").unwrap();
        fs::write(path("before.md"), "Старое").unwrap();
        let url = |name: &str| format!("file://{}", path(name).display());
        let context = json!({"document": url("me.md"), "backup": url("before.md"), "log": url("run.review")});
        let context = review::Context::parse(&context.to_string());
        assert!(context.is_some());
        let mut server = server.with_review(context).with_private_mode(|| true);
        assert!(call(&mut server, REVIEW_TOOL, json!({"page": 0})).1);
        assert!(!path("run.review").exists());

        let mut server = server.with_private_mode(|| false);
        assert!(is_listed(&mut server));
        for page in [json!({}), json!({"page": "0"}), json!({"page": true}), json!({"page": 1}), json!({"page": 0.5})] {
            assert!(call(&mut server, REVIEW_TOOL, page.clone()).1, "{page}");
        }
        assert!(!path("run.review").exists());
        let (text, error) = call(&mut server, REVIEW_TOOL, json!({"page": 0}));
        assert!(!error && text.contains("BEFORE L1 * Старое\nAFTER L1 * Новое"), "{text}");
        assert_eq!(fs::read_to_string(path("run.review")).unwrap().lines().count(), 1);
    }

    #[test]
    fn a_private_library_leaves_no_receipts() {
        let (dir, server) = server();
        let log = dir.path().join("run.jsonl");
        let mut server = server.with_private_mode(|| true).with_read_log(Some(log.clone()));
        for tool in ["get_note", "changed_notes"] {
            assert!(call(&mut server, tool, json!({"id": "Wimm_2026-11-02_10-00-00_BBBBBBBB"})).1);
        }
        assert!(!log.exists() && !log.with_file_name("run.jsonl.queue").exists());
    }

    /// A note saved while the library is read must not fall between two passes, nor one saved in
    /// the rest of that second: it is cut, not rounded.
    #[test]
    fn as_of_is_taken_before_the_library_is_read() {
        let (dir, mut server) = server();
        let late = Store::at(dir.path()).recordings_dir().join("Wimm_2026-11-03_10-00-00_CCCCCCCC.txt");
        let asked = recall::parse_date("2026-11-03T10:00:00Z").unwrap();
        let clock = asked + chrono::TimeDelta::microseconds(999_900);
        server.now = Box::new(move || {
            fs::write(&late, "Записано в этот миг").unwrap();
            clock
        });
        let (text, _) = call(&mut server, "changed_notes", json!({}));
        let as_of = text.lines().find_map(|line| line.strip_prefix("as_of: ")).unwrap();
        assert_eq!(recall::parse_date(as_of).unwrap(), asked);
        assert!(text.starts_with("total: 3\n"), "{text}");
    }

    #[test]
    fn a_library_without_agent_state_says_where_the_marks_are() {
        let (_dir, mut server) = server();
        for (tool, arguments) in [
            ("marked_notes", json!({})),
            ("retranscription_queue", json!({})),
            ("changed_notes", json!({"skip_unchanged_marked": true})),
        ] {
            let (text, error) = call(&mut server, tool, arguments);
            assert!(error && text.contains("stay on the Mac"), "{tool}: {text}");
        }
        let (text, error) = call(&mut server, "changed_notes", json!({}));
        assert!(!error && text.starts_with("total: 2\n"), "{text}");
    }

    /// As in Swift: 50 changed notes on a page, 200 at most; 50 marked ones, 500 at most.
    #[test]
    fn pages_have_their_sizes() {
        let (dir, mut server) = server();
        for number in 0..200 {
            let name = format!("Wimm_2026-11-03_10-00-00_{number:08}.txt");
            fs::write(Store::at(dir.path()).recordings_dir().join(name), "текст").unwrap();
        }
        let mark = json!({"status": "noise", "markedAt": "2026-11-03T10:00:00Z", "noteId": "N", "text": "", "analysis": ""});
        let marks: serde_json::Map<_, _> = (0..501).map(|number| (format!("gone{number}.m4a"), mark.clone())).collect();
        fs::create_dir_all(dir.path().join("AgentState")).unwrap();
        let file = json!({"schema": "AgentState@v1", "marks": marks}).to_string();
        fs::write(dir.path().join("AgentState").join("marks.json"), file).unwrap();
        for (tool, limit, size) in [
            ("changed_notes", json!(null), 50),
            ("changed_notes", json!(0), 50),
            ("changed_notes", json!("2"), 2),
            ("changed_notes", json!(1000), 200),
            ("marked_notes", json!(null), 50),
            ("marked_notes", json!(-1), 50),
            ("marked_notes", json!(1000), 500),
        ] {
            let (text, _) = call(&mut server, tool, json!({"limit": limit}));
            assert_eq!(text.matches("\n\n[").count(), size, "{tool} {limit}");
        }
    }

    /// Notes that changed at the same moment go by id, or a page would skip some of them.
    #[test]
    fn notes_changed_at_one_moment_are_all_paged() {
        let (dir, mut server) = server();
        let moment = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_793_000_000);
        for day in 1..=9 {
            let path = Store::at(dir.path()).recordings_dir().join(format!("Wimm_2026-10-0{day}_10-00-00_CCCCCCCC.txt"));
            fs::write(&path, "текст").unwrap();
            fs::File::options().write(true).open(&path).unwrap().set_modified(moment).unwrap();
        }
        let (mut ids, mut arguments) = (std::collections::BTreeSet::new(), json!({"limit": 2}));
        for _ in 0..6 {
            let (text, _) = call(&mut server, "changed_notes", arguments);
            ids.extend(text.lines().filter_map(|line| line.strip_prefix('[')?.split(']').next()).map(String::from));
            let cursor = text.lines().find_map(|line| line.strip_prefix("next_cursor: ")).unwrap();
            arguments = json!({"limit": 2, "cursor": cursor});
        }
        assert_eq!(ids.len(), 11);
    }

    #[test]
    fn create_note_is_found_afterwards() {
        let (_dir, mut server) = server();
        let (created, error) =
            call(&mut server, "create_note", json!({"title": "Итог", "markdown": "Решили ехать в Гамбург"}));
        assert!(!error && created.starts_with("Created Markdown note.\nid: "), "{created}");
        let (found, _) = call(&mut server, "search_notes", json!({"query": "Гамбург"}));
        assert!(found.contains("· text · Итог"), "{found}");
        let (refused, error) = call(&mut server, "create_note", json!({"title": "x"}));
        assert!(error && refused.contains("required"));
    }

    #[test]
    fn document_tools_read_the_configured_document() {
        let (dir, server) = server();
        let path = dir.path().join("me.md");
        fs::write(&path, "# Жизнь\n\n## Работа\n\nДоговор подписан.\n").unwrap();
        let mut server = server.with_document(move || Some(path.clone()));
        let (outline, error) = call(&mut server, "document_outline", json!({}));
        assert!(!error && outline.contains("\"title\":\"## Работа\""), "{outline}");
        let (found, error) = call(&mut server, "document_find", json!({"queries": ["договор"]}));
        assert!(!error && found.contains("Договор подписан"), "{found}");

        let mut none = server.with_document(|| None);
        let (text, error) = call(&mut none, "document_outline", json!({}));
        assert!(error && text.contains("No personal document"), "{text}");
    }

    #[test]
    fn private_mode_and_tool_filter_fail_closed() {
        let (_dir, server) = server();
        let mut private = server.with_private_mode(|| true);
        for (tool, arguments) in [
            ("search_notes", json!({"query": "молоко"})),
            ("recent_notes", json!({})),
            ("get_note", json!({"id": "A"})),
            ("changed_notes", json!({})),
            ("marked_notes", json!({})),
            ("create_note", json!({"title": "t", "markdown": "m"})),
            ("document_outline", json!({})),
        ] {
            let (text, error) = call(&mut private, tool, arguments);
            assert!(error && text.contains("private mode"), "{tool}: {text}");
        }
        let recordings = private.library.store().recordings_dir();
        assert_eq!(fs::read_dir(recordings).unwrap().count(), 2, "nothing was saved in private mode");

        let mut limited = private
            .with_private_mode(|| false)
            .with_allowed_tools(Some(HashSet::from(["recent_notes".to_string()])));
        let list: Value =
            serde_json::from_str(&limited.handle_line(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#).unwrap())
                .unwrap();
        assert_eq!(list["result"]["tools"].as_array().unwrap().len(), 1);
        let (text, error) = call(&mut limited, "search_notes", json!({"query": "молоко"}));
        assert!(error && text == "Unknown tool: search_notes");
    }
}
