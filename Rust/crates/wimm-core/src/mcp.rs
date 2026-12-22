//! A minimal Model Context Protocol server (JSON-RPC 2.0, one message per line
//! on stdio) over the library: find notes, list recent ones, read one in full,
//! and save discussion as a new Markdown note. Existing notes are never edited.
//!
//! stdout is the protocol: nothing this module reaches may print to it.

#[path = "task_probe.rs"]
mod task_probe;

use std::collections::HashSet;
use std::io::{self, BufRead, Write};

use chrono::{DateTime, Local};
use serde_json::{json, Map, Value};

use crate::document::{self, DocumentTools};
use crate::library::Library;
use crate::privacy;
use crate::recall::{self, Window};
use crate::store::Store;

pub const SERVER_NAME: &str = "wimm-rust";
pub const DEFAULT_PROTOCOL_VERSION: &str = "2025-06-18";
/// Comma list of tool names; the server offers and runs only those.
pub const TOOLS_ENV: &str = "WIMM_MCP_TOOLS";

const INSTRUCTIONS: &str = "Wimm is the user's personal voice/file note library. Use search_notes to find \
what the user said or wrote about something, recent_notes for \"what did I record today/this week\", and \
get_note to read one note in full. A note's date is when it was captured (recording start, or the file's \
own date for an import); \"updated\" is when its file or metadata last changed. Times are the Mac's local \
time unless they carry an offset. Answer only from note text, quote it, and cite the note id and date. \
Say so when nothing matches.\n\nWhen the user asks to save the discussion in Wimm, create_note stores a \
new Markdown note without a model call. It never updates an existing note.";

const DATE_HELP: &str = "YYYY-MM-DD, YYYY-MM-DDTHH:MM[:SS] in local time, or ISO 8601 with a zone";
const NOTE_REF_HELP: &str = "note id, an unambiguous prefix of it, or the note's file name \
(Wimm_2026-10-13_01-08-40_BD002026.m4a, its .meta.json, or the name without extension)";
const PRIVATE_MODE_REFUSAL: &str =
    "Wimm is in private mode: notes are not handed to an agent. Nothing was read or saved.";

pub struct McpServer {
    library: Library,
    probe: Option<task_probe::Probe>,
    documents: DocumentTools,
    /// The personal document the `document_*` tools read; never an argument.
    document: Box<dyn Fn() -> Option<std::path::PathBuf> + Send>,
    allowed_tools: Option<HashSet<String>>,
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
        let mut all = tools();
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

    pub fn with_allowed_tools(mut self, tools: Option<HashSet<String>>) -> McpServer {
        self.allowed_tools = tools;
        self
    }

    /// Serves until stdin closes.
    pub fn serve_stdio(&mut self) -> io::Result<()> {
        let stdin = io::stdin();
        let mut stdout = io::stdout().lock();
        for line in stdin.lock().lines() {
            if let Some(reply) = self.handle_line(&line?) {
                stdout.write_all(reply.as_bytes())?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
            }
        }
        Ok(())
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
                    format!("{INSTRUCTIONS}\n\n{}", document::INSTRUCTIONS)
                },
            }),
            "ping" => json!({}),
            "tools/list" => json!({
                "tools": self.definitions().into_iter().filter(|tool| self.allows(tool["name"].as_str().unwrap_or("")))
                    .collect::<Vec<_>>()
            }),
            "tools/call" => {
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let arguments = params.get("arguments").and_then(Value::as_object).unwrap_or(&empty);
                match self.call_tool(name, arguments) {
                    Ok(text) => json!({"content": [{"type": "text", "text": text}]}),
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

    fn allows(&self, tool: &str) -> bool {
        self.allowed_tools.as_ref().is_none_or(|allowed| allowed.contains(tool))
    }

    fn call_tool(&mut self, name: &str, arguments: &Map<String, Value>) -> Result<String, ToolError> {
        if !self.definitions().iter().any(|tool| tool["name"] == name) || !self.allows(name) {
            return Err(ToolError(format!("Unknown tool: {name}")));
        }
        // Every tool here reads or writes note text, so all of them fail closed.
        if (self.is_private)() {
            return Err(ToolError(PRIVATE_MODE_REFUSAL.to_string()));
        }
        if let Some(probe) = &mut self.probe {
            return probe.call(name, arguments);
        }
        if DocumentTools::handles(name) {
            let path = (self.document)();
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
                let limit = page_size(arguments.get("limit"), 10, 50);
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
                let limit = page_size(arguments.get("limit"), 20, 100);
                let offset = integer(arguments.get("offset")).unwrap_or(0).max(0) as usize;
                let notes = self.notes()?;
                let page = recall::recent(notes, &window, include_empty, offset, limit);
                Ok(recall::render_recent(&page, offset))
            }
            "get_note" => {
                let reference = arguments.get("id").and_then(Value::as_str).unwrap_or("");
                let full = boolean(arguments.get("full")).unwrap_or(false);
                let notes = self.notes()?;
                let note = recall::resolve(notes, reference).map_err(ToolError)?;
                Ok(crate::evidence::read_note(note, full))
            }
            _ => Err(ToolError(format!("Unknown tool: {name}"))),
        }
    }

    /// The library as it is on disk now; only changed notes are rebuilt.
    fn notes(&mut self) -> Result<&[std::sync::Arc<crate::library::Note>], ToolError> {
        self.library.refresh().map_err(|error| ToolError(format!("Could not read the library: {error:#}")))
    }
}

fn tools() -> Vec<Value> {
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
                    "limit": {"type": "integer", "description": "Max results (default 10, max 50)"},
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
                    "limit": {"type": "integer", "description": "Max results (default 20, max 100)"},
                    "offset": {"type": "integer", "description": "Skip this many newest notes (for the next page)"},
                },
            },
        }),
        json!({
            "name": "get_note",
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

fn window(arguments: &Map<String, Value>, cutoff: Option<DateTime<Local>>) -> Result<Window, ToolError> {
    let date = |name: &str| -> Result<Option<DateTime<Local>>, ToolError> {
        match arguments.get(name) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(raw)) if raw.trim().is_empty() => Ok(None),
            Some(Value::String(raw)) => {
                recall::parse_date(raw).map(Some).map_err(|error| ToolError(format!("{name}: {error}")))
            }
            Some(_) => Err(ToolError(format!("{name} must be a string ({DATE_HELP})"))),
        }
    };
    let since = match (date("since")?, cutoff) {
        (Some(since), Some(cutoff)) => Some(since.max(cutoff)),
        (since, cutoff) => since.or(cutoff),
    };
    Ok(Window { since, until: date("until")?, updated_since: date("updated_since")? })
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
        let server = McpServer::new(store).with_private_mode(|| false).with_allowed_tools(None);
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
                "search_notes", "recent_notes", "get_note", "create_note", "document_outline", "document_section",
                "document_find", "document_blocks", "document_open_items"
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
