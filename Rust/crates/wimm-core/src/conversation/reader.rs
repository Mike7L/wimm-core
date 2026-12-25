//! The answer to one attempt, line by line as it comes: `claude -p` and `codex exec` write JSON lines, the API
//! sends an event stream. A line of an unknown shape is kept and passed over.
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::{json, Map, Value};

use super::{pricing, Event, Execution, Executor, Model, Tone};
use crate::letters::swift_trim;
use crate::model::claude;

/// Codex writes its answer there too.
pub(super) const LAST_MESSAGE: &str = "last-message.txt";

/// How an attempt ended.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum End {
    /// The stream is over.
    Closed,
    Exit { status: i32, signaled: bool, stderr: String, timed_out: bool },
    /// An HTTP error.
    Refused { status: i64, body: String },
    /// It broke off.
    Failed(String),
    /// It never went out, and why.
    NotSent(String),
}

pub(super) struct Reader {
    executor: Executor,
    execution: Execution,
    raw: File,
    last_message: PathBuf,
    stream: claude::Reader,
    text: String,
    /// The stream itself told of an error.
    broken: Option<String>,
    effort: Option<String>,
    prices: pricing::Prices,
}

impl Reader {
    pub(super) fn new(model: &Model, folder: &Path, prices: pricing::Prices) -> Result<Reader, String> {
        let raw = folder.join(if model.executor == Executor::ClaudeApi { "provider-response.sse" } else { "transcript.jsonl" });
        let last_message = folder.join(LAST_MESSAGE);
        let _ = std::fs::remove_file(&last_message);
        Ok(Reader {
            executor: model.executor,
            // Claude Code says itself which model it took.
            execution: Execution {
                exit_status: -1, executor: Some(model.executor),
                model: model.model.clone().filter(|_| model.executor != Executor::ClaudeCode), ..Execution::default()
            },
            raw: File::create(&raw).map_err(|error| format!("{} could not be made ({error}).", raw.display()))?,
            last_message,
            stream: claude::Reader::default(),
            text: String::new(),
            broken: None,
            effort: model.effort.clone(),
            prices,
        })
    }

    pub(super) fn line(&mut self, line: &str, events: &mut Vec<Event>) {
        let data = line.strip_prefix("data:");
        if self.executor == Executor::ClaudeApi && data.is_none() {
            return;
        }
        // A disk that is full must not lose the answer as well.
        let _ = self.raw.write_all(format!("{line}\n").as_bytes());
        let Ok(value) = serde_json::from_str::<Value>(data.unwrap_or(line)) else { return };
        let mut tell = |kind: Tone, text: String| events.push(Event { kind, text });
        match self.executor {
            Executor::ClaudeCode => claude_code(&value, &mut self.execution, &mut tell),
            Executor::Codex => codex(&value, &mut self.execution, &mut tell),
            Executor::ClaudeApi if self.broken.is_none() => match self.stream.event(value) {
                Ok(more) => self.text += &more,
                Err(failed) => self.broken = Some(failed.message),
            },
            Executor::ClaudeApi => {}
        }
    }

    /// What became of the attempt, and what the event log is told of it.
    pub(super) fn finish(mut self, end: End) -> (Execution, Option<Value>) {
        let name = self.executor.name();
        let failed = |execution: &mut Execution, error: String| {
            execution.is_error = true;
            execution.error = Some(error);
        };
        match end {
            End::NotSent(reason) => {
                self.execution.cost_usd = Some(0.0);
                failed(&mut self.execution, reason);
            }
            End::Failed(reason) => failed(&mut self.execution, reason),
            End::Refused { status, body } => {
                let told = serde_json::from_str::<Value>(&body).ok().and_then(|body| Some(body["error"]["message"].as_str()?.to_string()));
                let message: String = told.as_deref().unwrap_or(swift_trim(&body)).chars().take(400).collect();
                failed(&mut self.execution, format!("Claude HTTP {status}: {message}"));
            }
            End::Exit { status, signaled, stderr, timed_out } => {
                self.execution.exit_status = status;
                if timed_out {
                    failed(&mut self.execution, format!("{name} took too long and was stopped"));
                } else if signaled || status != 0 {
                    self.execution.is_error = true;
                    let stderr = swift_trim(&stderr);
                    let skipped = stderr.chars().count().saturating_sub(2000);
                    let said = if stderr.is_empty() { format!("{name} exited with {status}") } else { stderr.chars().skip(skipped).collect() };
                    self.execution.error.get_or_insert(said);
                }
                if self.executor == Executor::Codex && self.execution.final_text.is_none() {
                    let text = std::fs::read_to_string(&self.last_message).unwrap_or_default();
                    self.execution.final_text = Some(swift_trim(&text).to_string()).filter(|text| !text.is_empty());
                }
            }
            End::Closed => self.streamed(),
        }
        let log = (self.executor == Executor::ClaudeApi).then(|| {
            let mut attributes = Map::from_iter([("stop_reason".to_string(), json!(self.stream.stop_reason()))]);
            attributes.extend(self.effort.as_ref().map(|effort| ("effort".to_string(), json!(effort))));
            self.stream.usage().log(&mut attributes);
            json!({"attributes":attributes, "response":format!("{} bytes", self.text.len()), "error":self.execution.error})
        });
        (self.execution, log)
    }

    /// Only an answer that the model itself ended is whole.
    fn streamed(&mut self) {
        let (usage, reason) = (self.stream.usage(), self.stream.stop_reason());
        let problem = match reason {
            _ if self.broken.is_some() => self.broken.clone(),
            "end_turn" if !self.text.is_empty() => None,
            "end_turn" => Some("Claude returned no text".into()),
            "max_tokens" => Some(format!("Claude's reply was cut at {} output tokens", pricing::ANSWER_TOKENS)),
            "refusal" => Some("Claude declined the request".into()),
            "" => Some("Claude stopped with no stop reason".into()),
            other => Some(format!("Claude stopped with {other}")),
        };
        // The counts are whole only with the reason: before it comes, one token of the answer is counted.
        let is_counted = !reason.is_empty() && self.broken.is_none();
        self.execution = Execution {
            exit_status: i32::from(problem.is_some()),
            is_error: problem.is_some(),
            cost_usd: self.execution.model.as_deref().filter(|_| is_counted).and_then(|model| self.prices.cost(&usage, model)),
            tokens_in: usage.input,
            tokens_out: usage.output.filter(|_| is_counted),
            turns: Some(1),
            final_text: Some(std::mem::take(&mut self.text)).filter(|text| !text.is_empty()),
            error: problem.map(|problem| format!("{problem}; see provider-response.sse")),
            ..self.execution.clone()
        };
    }
}

fn number(value: &Value) -> Option<i64> {
    value.as_i64().or_else(|| value.as_f64().map(|number| number as i64))
}

/// One line, at most `limit` characters.
pub(super) fn one_line(text: &str, limit: usize) -> String {
    let is_end = |c: char| matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}' | '\u{2028}' | '\u{2029}');
    let flat = text.split(is_end).filter(|line| !line.is_empty()).collect::<Vec<_>>().join(" ");
    match flat.char_indices().nth(limit) {
        Some((end, _)) => format!("{}…", &flat[..end]),
        None => flat,
    }
}

fn parts(message: &Value) -> impl Iterator<Item = &Value> {
    message["message"]["content"].as_array().into_iter().flatten()
}

fn claude_code(line: &Value, execution: &mut Execution, tell: &mut impl FnMut(Tone, String)) {
    let text = |value: &Value| value.as_str().map(str::to_string);
    match line["type"].as_str().unwrap_or_default() {
        "system" if line["subtype"] == "init" => {
            (execution.model, execution.session_id) = (text(&line["model"]), text(&line["session_id"]));
            tell(Tone::Info, format!("model {}", execution.model.as_deref().unwrap_or("?")));
        }
        "assistant" => {
            for part in parts(line) {
                match part["type"].as_str().unwrap_or_default() {
                    "text" => {
                        let said = swift_trim(part["text"].as_str().unwrap_or_default());
                        if !said.is_empty() {
                            tell(Tone::Text, said.into());
                        }
                    }
                    "tool_use" => {
                        let name = part["name"].as_str().unwrap_or("tool");
                        let about = ["command", "file_path", "pattern", "query", "reference", "id"].iter().find_map(|key| part["input"][key].as_str());
                        tell(Tone::Tool, about.map_or(name.into(), |about| format!("{name}: {}", one_line(about, 200))));
                    }
                    _ => {}
                }
            }
        }
        "user" => {
            for part in parts(line).filter(|part| part["type"] == "tool_result" && part["is_error"] == true) {
                let list = part["content"].as_array().map(|list| list.iter().filter_map(|part| part["text"].as_str()).collect::<Vec<_>>().join(" "));
                tell(Tone::Error, one_line(&text(&part["content"]).or(list).unwrap_or("tool error".into()), 300));
            }
        }
        "result" => {
            execution.is_error = line["is_error"] == true;
            execution.final_text = text(&line["result"]);
            execution.cost_usd = line["total_cost_usd"].as_f64();
            execution.turns = number(&line["num_turns"]);
            execution.session_id = text(&line["session_id"]).or(execution.session_id.take());
            if let Some(usage) = line["usage"].as_object() {
                let count = |name: &str| usage.get(name).and_then(number).unwrap_or(0);
                execution.tokens_in = Some(count("input_tokens") + count("cache_read_input_tokens") + count("cache_creation_input_tokens"));
                execution.tokens_out = Some(count("output_tokens"));
            }
            let subtype = line["subtype"].as_str().unwrap_or_default();
            if execution.is_error || subtype != "success" {
                execution.is_error = true;
                execution.error = Some(execution.final_text.clone().unwrap_or(subtype.into()));
            }
            let denied: Vec<&str> = line["permission_denials"].as_array().into_iter().flatten().filter_map(|denial| denial["tool_name"].as_str()).collect();
            if !denied.is_empty() {
                tell(Tone::Error, format!("denied: {}", denied.join(", ")));
            }
        }
        _ => {}
    }
}

fn codex(line: &Value, execution: &mut Execution, tell: &mut impl FnMut(Tone, String)) {
    let item = &line["item"];
    let text = |name: &str| item[name].as_str().unwrap_or_default();
    let kind = line["type"].as_str().unwrap_or_default();
    match (kind, text("type")) {
        ("thread.started", _) => execution.session_id = line["thread_id"].as_str().map(str::to_string),
        ("item.started", "command_execution") => tell(Tone::Tool, format!("Bash: {}", one_line(command(text("command")), 200))),
        ("item.started", "mcp_tool_call") => {
            tell(Tone::Tool, format!("{}: {}", item["server"].as_str().unwrap_or("mcp"), item["tool"].as_str().unwrap_or("tool")));
        }
        ("item.completed", "agent_message") => {
            let said = swift_trim(text("text"));
            if !said.is_empty() {
                execution.final_text = Some(said.into());
                tell(Tone::Text, said.into());
            }
        }
        ("item.completed", "command_execution") => {
            if let Some(code) = number(&item["exit_code"]).filter(|code| *code != 0) {
                let output = one_line(text("aggregated_output"), 200);
                let output = if output.is_empty() { output } else { format!(" — {output}") };
                tell(Tone::Error, format!("exit {code}: {}{output}", one_line(command(text("command")), 120)));
            }
        }
        ("item.completed", "mcp_tool_call") => {
            if let Some(message) = item["error"]["message"].as_str() {
                tell(Tone::Error, format!("{}: {}", item["tool"].as_str().unwrap_or("mcp"), one_line(message, 200)));
            }
        }
        ("item.completed", "file_change") => {
            let paths: Vec<&str> = item["changes"].as_array().into_iter().flatten().filter_map(|change| change["path"].as_str()).collect();
            if !paths.is_empty() {
                tell(Tone::Tool, format!("edit: {}", paths.join(", ")));
            }
        }
        ("item.completed", "error") => {
            if let Some(message) = item["message"].as_str() {
                tell(Tone::Error, one_line(message, 300));
            }
        }
        ("turn.completed", _) => {
            if let Some(usage) = line["usage"].as_object() {
                let count = |name: &str| usage.get(name).and_then(number).unwrap_or(0);
                *execution.tokens_in.get_or_insert(0) += count("input_tokens");
                *execution.tokens_out.get_or_insert(0) += count("output_tokens") + count("reasoning_output_tokens");
            }
            *execution.turns.get_or_insert(0) += 1;
        }
        ("turn.failed" | "error", _) => {
            let message = line["error"]["message"].as_str().or(line["message"].as_str()).unwrap_or(kind);
            tell(Tone::Error, one_line(message, 300));
            // `error` also tells of a connection that is made anew.
            if kind == "turn.failed" {
                (execution.is_error, execution.error) = (true, Some(message.into()));
            }
        }
        _ => {}
    }
}

/// `/bin/zsh -lc 'cat a.txt'` → `cat a.txt`.
fn command(command: &str) -> &str {
    let shells = ["/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -lc ", "zsh -lc ", "bash -lc "];
    let Some(inner) = shells.iter().find_map(|shell| command.strip_prefix(shell)) else { return command };
    let quoted = ['\'', '"'].iter().find_map(|quote| inner.strip_prefix(*quote)?.strip_suffix(*quote));
    quoted.unwrap_or(inner)
}
