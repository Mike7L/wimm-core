//! The secretary's conversations with a model outside Wimm: which request goes out, what the answer means and
//! what it cost, whether another request follows, and what is written then. The caller owns the connection or the
//! process, the key, the clock and the stop button.
//!
//! `start` begins a conversation and gives its first attempt, a request over HTTP or a program to run. Its answer is
//! fed line by line, then one `end` says how it ended, which gives the next attempt or `done`. A conversation is a
//! plain function that asks and waits (`session`, `pass`, `comments`), so it runs in a thread of its own.
//!
//! Money: that an attempt has no answer is on disk before the attempt goes out, each line is on disk before it is
//! read, and every attempt's cost is added once or makes the total unknown. After an unknown cost nothing more is
//! asked of an executor that is paid by the token. Nothing is repeated by itself.
//!
//! What Swift did, recorded before this replaced it, is in `tests/swift_passes.json`, `tests/swift_session.json` and
//! `tests/swift_conversation_parts.json`, `tests/swift_comments.json`.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::document::sorted;
use crate::phone_copy;
use crate::prepare::Refusal;
use crate::sidecar::write_atomically;
use crate::Store;

#[cfg(target_os = "macos")]
mod comments;
#[cfg(target_os = "macos")]
mod coverage;
#[cfg(target_os = "macos")]
mod others;
#[cfg(target_os = "macos")]
mod packet_text;
#[cfg(target_os = "macos")]
mod pass;
mod pricing;
mod reader;
mod session;
#[cfg(test)]
mod tests;

#[cfg(target_os = "macos")]
pub use comments::{comments, Comments};
#[cfg(target_os = "macos")]
pub use pass::{pass, Pass};
use pricing::Prices;
pub use reader::End;
use reader::Reader;
pub use session::{session, Session};

/// How an answer must look, for every kind of pass.
pub(crate) const CONTRACT: &str = include_str!("conversation/edits_contract.txt");
/// The same, for the strict mode of Codex. It knows the form of an answer, not its sense.
const CODEX_SCHEMA: &str = include_str!("conversation/codex_schema.json");
const PRIVATE: &str = "Private mode is on: secretary runs are off.";
/// Less than any request costs.
const LEAST: f64 = 0.01;

// MARK: - Who is asked

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Executor {
    ClaudeCode,
    ClaudeApi,
    Codex,
}

impl Executor {
    pub fn name(self) -> &'static str {
        match self {
            Executor::ClaudeCode => "claude-code",
            Executor::ClaudeApi => "claude-api",
            Executor::Codex => "codex",
        }
    }

    /// Codex answers on the ChatGPT plan and says how many tokens it took, not what they cost.
    fn is_metered(self) -> bool {
        self != Executor::Codex
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Model {
    pub executor: Executor,
    /// The executor's file, when it is a program.
    pub program: Option<PathBuf>,
    pub model: Option<String>,
    pub effort: Option<String>,
    /// Dollars, for the whole conversation.
    pub budget: f64,
    /// Another price list than the library's: a phone has the Mac's.
    pub prices: Option<PathBuf>,
}

impl Model {
    fn check(&self) -> Result<(), String> {
        let is_claude = self.executor != Executor::Codex;
        if is_claude && self.effort.as_deref().is_some_and(|effort| effort.is_empty() || !effort.bytes().all(|byte| byte.is_ascii_lowercase())) {
            return Err("Unsupported Claude effort.".into());
        }
        if self.executor == Executor::ClaudeApi {
            let is_id = |model: &String| model.starts_with("claude-") && model.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-._".contains(&byte));
            let is_effort = |effort: &str| ["low", "medium", "high"].contains(&effort);
            if !self.model.as_ref().is_some_and(is_id) || !self.effort.as_deref().is_none_or(is_effort) || self.budget <= 0.0 {
                return Err("The Claude API takes a full claude-… model id, effort low, medium or high and a positive budget.".into());
            }
        }
        Ok(())
    }

    fn program(&self) -> Result<PathBuf, String> {
        self.program.clone().ok_or_else(|| format!("{} was not found.", self.executor.name()))
    }

    fn prices(&self, store: &Store) -> Prices {
        Prices::read(&self.prices.clone().unwrap_or_else(|| store.base_dir().join("config/model_prices.json")))
    }
}

// MARK: - One request

/// A request without tools: the host gives all the data and applies the answer.
struct Question<'a> {
    /// For everything about it.
    folder: &'a Path,
    /// The file that says how it went.
    record: &'a str,
    system: &'a str,
    prompt: &'a str,
    /// Goes on with a session of Claude Code.
    earlier: Option<&'a Thread>,
    /// Codex answers by a schema.
    schema: Option<&'a str>,
    /// A program may take this long.
    seconds: u64,
}

/// A session of Claude Code: the folder it began in, by which it is found, and what it has cost.
#[derive(Clone)]
struct Thread {
    id: String,
    folder: PathBuf,
    #[cfg_attr(not(target_os = "macos"), expect(dead_code))]
    total: f64,
}

/// What goes out, once.
pub struct Attempt {
    pub wire: Wire,
    pub folder: PathBuf,
    reader: Reader,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Wire {
    Process {
        program: PathBuf,
        cwd: PathBuf,
        arguments: Vec<String>,
        stdin: String,
        /// Then it is stopped.
        seconds: u64,
    },
    Http {
        provider: &'static str,
        model: String,
        body: String,
        /// The longest silence.
        seconds: u64,
        /// What the event log says of the request: the packet itself stays in the run's files.
        log: String,
    },
}

/// How an attempt ended.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Execution {
    pub exit_status: i32,
    pub is_error: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub final_text: Option<String>,
    /// `None`: nobody knows.
    #[serde(rename = "costUSD", skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tokens_in: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tokens_out: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turns: Option<i64>,
    #[serde(rename = "sessionID", skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executor: Option<Executor>,
}

impl Execution {
    fn failed(executor: Executor, model: Option<&str>, error: String) -> Execution {
        Execution { exit_status: -1, is_error: true, error: Some(error), model: model.map(str::to_string), executor: Some(executor), ..Execution::default() }
    }

    /// Nothing went out, so nothing was paid.
    fn not_sent(executor: Executor, model: Option<&str>, error: String) -> Execution {
        Execution { cost_usd: Some(0.0), ..Execution::failed(executor, model, error) }
    }

    fn problem(&self) -> Option<String> {
        (self.is_error || self.exit_status != 0).then(|| self.error.clone().unwrap_or_else(|| format!("exit {}", self.exit_status)))
    }

    fn answer(&self) -> Option<String> {
        self.final_text.clone().filter(|_| self.problem().is_none())
    }

    fn save(&self, file: &Path) -> Result<(), String> {
        write(file, &sorted(&json!(self)))
    }
}

fn write(file: &Path, text: &str) -> Result<(), String> {
    write_atomically(file, text.as_bytes(), None).map_err(|error| format!("{} could not be written ({error}).", file.display()))
}

#[cfg(target_os = "macos")]
fn folder(path: PathBuf) -> Result<PathBuf, String> {
    std::fs::create_dir_all(&path).map_err(|error| format!("{} could not be made ({error}).", path.display()))?;
    Ok(path)
}

impl Model {
    /// Everything about the attempt is on disk when this returns, and that its answer never came.
    fn attempt(&self, question: &Question, prices: &Prices) -> Result<Attempt, String> {
        let (model, at) = (self.model.as_deref(), |name: &str| question.folder.join(name));
        let unanswered = "No answer was recorded: the work stopped while the model was asked. What it cost is unknown.";
        Execution::failed(self.executor, model, unanswered.into()).save(&at(question.record))?;
        let text = |path: PathBuf| path.to_string_lossy().into_owned();
        let process = |cwd: &Path, arguments: Vec<String>| -> Result<Wire, String> {
            Ok(Wire::Process { program: self.program()?, cwd: cwd.into(), arguments, stdin: question.prompt.into(), seconds: question.seconds })
        };
        let list = |arguments: &[&str]| arguments.iter().map(|argument| argument.to_string()).collect::<Vec<_>>();
        let wire = match self.executor {
            Executor::ClaudeCode => {
                write(&at("system.md"), question.system)?;
                write(&at("mcp.json"), r#"{"mcpServers":{}}"#)?;
                let (mcp, system) = (text(at("mcp.json")), text(at("system.md")));
                // No `--max-budget-usd`: it is looked at after a turn, so in a run of one turn it stops nothing and
                // only calls the paid answer an error. The estimate before each request keeps the budget.
                let mut arguments = list(&[
                    "-p", "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk", "--safe-mode",
                    "--setting-sources", "", "--disable-slash-commands", "--tools", "", "--strict-mcp-config", "--mcp-config", &mcp,
                    "--system-prompt-file", &system, "--max-turns", "1",
                ]);
                for (name, value) in [("--resume", question.earlier.map(|earlier| earlier.id.as_str())), ("--model", model), ("--effort", self.effort.as_deref())] {
                    arguments.extend(value.into_iter().flat_map(|value| [name.to_string(), value.to_string()]));
                }
                process(question.earlier.map_or(question.folder, |earlier| &earlier.folder), arguments)?
            }
            Executor::Codex => {
                write(&at("system.md"), question.system)?;
                let mut arguments = list(&[
                    "exec", "--json", "--ignore-user-config", "--skip-git-repo-check", "-s", "read-only",
                    "-C", &text(question.folder.into()), "-o", &text(at(reader::LAST_MESSAGE)),
                ]);
                if let Some(schema) = question.schema {
                    write(&at("output-schema.json"), schema.trim_end())?;
                    arguments.extend(["--output-schema".into(), text(at("output-schema.json"))]);
                }
                arguments.push("--ephemeral".into());
                arguments.extend(model.filter(|model| !model.is_empty()).into_iter().flat_map(|model| ["-m".to_string(), model.to_string()]));
                let effort = self.effort.as_deref().filter(|effort| !effort.is_empty()).map(|effort| format!("model_reasoning_effort={}", toml(effort)));
                let instructions = format!("model_instructions_file={}", toml(&text(at("system.md"))));
                // Nothing but the answer: no shell, no tools, no skills, no memory, no web.
                let settings = [
                    "forced_login_method=\"chatgpt\"", "project_doc_max_bytes=0", "approval_policy=\"never\"", "features.shell_tool=false",
                    "features.apps=false", "features.plugins=false", "features.multi_agent=false", "agents.enabled=false", "features.skill_search=false",
                    "features.skip_host_skill_discovery=true", "features.view_image=false", "skills.include_instructions=false",
                    "skills.bundled.enabled=false", "features.sleep_tool=false", "memories.use_memories=false", "web_search=\"disabled\"",
                ];
                let settings = effort.into_iter().chain([instructions]).chain(settings.map(str::to_string));
                arguments.extend(settings.flat_map(|setting| ["-c".to_string(), setting]));
                arguments.push("-".into());
                process(question.folder, arguments)?
            }
            Executor::ClaudeApi => {
                let mut body = json!({
                    "model":model, "max_tokens":pricing::ANSWER_TOKENS, "stream":true, "system":question.system,
                    "messages":[{"role":"user", "content":question.prompt}],
                });
                if let Some(effort) = &self.effort {
                    body["output_config"] = json!({"effort":effort});
                }
                let body = sorted(&body);
                write(&at("request.json"), &body)?;
                let log = format!("tool-free packet, {} bytes", question.prompt.len());
                Wire::Http { provider: "anthropic", model: model.unwrap_or_default().into(), body, seconds: question.seconds, log }
            }
        };
        Ok(Attempt { wire, folder: question.folder.into(), reader: Reader::new(self, question.folder, prices.clone())? })
    }
}

fn toml(text: &str) -> String {
    format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""))
}

/// What the attempts of a conversation took together. Something unknown in one of them makes it unknown.
struct Total {
    asked: usize,
    cost: Option<f64>,
    tokens_in: Option<i64>,
    tokens_out: Option<i64>,
    turns: Option<i64>,
}

impl Total {
    fn new() -> Total {
        Total { asked: 0, cost: Some(0.0), tokens_in: Some(0), tokens_out: Some(0), turns: Some(0) }
    }

    fn add(&mut self, more: &Execution) {
        // It never went out.
        if more.problem().is_some() && more.cost_usd == Some(0.0) {
            return;
        }
        let sum = |one: Option<i64>, other: Option<i64>| Some(one? + other?);
        self.asked += 1;
        self.cost = self.cost.zip(more.cost_usd).map(|(one, other)| one + other);
        self.tokens_in = sum(self.tokens_in, more.tokens_in);
        self.tokens_out = sum(self.tokens_out, more.tokens_out);
        self.turns = sum(self.turns, more.turns);
    }

    /// The last answer with what all of them took.
    fn with(&self, last: &Execution) -> Execution {
        let known = |count: Option<i64>| count.filter(|_| self.asked > 0);
        Execution {
            cost_usd: self.cost, tokens_in: known(self.tokens_in), tokens_out: known(self.tokens_out), turns: known(self.turns), ..last.clone()
        }
    }

    /// Dollars that may still be spent, or why nothing more is asked.
    fn left(&self, model: &Model) -> Result<f64, String> {
        if !model.executor.is_metered() {
            return Ok(f64::INFINITY);
        }
        let Some(spent) = self.cost else { return Err("Packet cost is unknown; refusing an additional paid request.".into()) };
        let left = model.budget - spent;
        if left < LEAST { Err("The budget is spent.".into()) } else { Ok(left) }
    }
}

// MARK: - The other side

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Tone {
    Info,
    Text,
    Tool,
    Error,
}

/// A line for whoever watches.
#[derive(Debug, Clone, Serialize)]
pub struct Event {
    pub kind: Tone,
    pub text: String,
}

/// Whoever carries out the attempts.
pub trait Asker {
    /// Waits for the answer.
    fn ask(&mut self, attempt: Attempt) -> Execution;
    /// As of the last answer. Then no other attempt may go out.
    fn is_private(&self) -> bool;
    fn is_cancelled(&self) -> bool;
    fn tell(&mut self, kind: Tone, text: String);
    /// The run has a folder now.
    fn began(&mut self, run: &str, folder: &Path);
}

/// Why nothing more may go out.
fn stopped(asker: &dyn Asker) -> Option<&'static str> {
    if asker.is_cancelled() { Some("Cancelled") } else if asker.is_private() { Some(PRIVATE) } else { None }
}

#[derive(Default)]
struct News {
    events: Vec<Event>,
    run: Option<Value>,
}

enum Message {
    Attempt(Box<Attempt>),
    Done(Result<Value, Refusal>),
}

struct Answer {
    execution: Execution,
    is_private: bool,
    is_cancelled: bool,
}

/// The asker of a conversation that Swift carries out.
struct Channel {
    executor: Executor,
    out: Sender<Message>,
    back: Receiver<Answer>,
    news: Arc<Mutex<News>>,
    is_private: bool,
    is_cancelled: bool,
}

impl Asker for Channel {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        let closed = || Execution::not_sent(self.executor, None, "The conversation was closed.".into());
        if self.is_cancelled || self.out.send(Message::Attempt(Box::new(attempt))).is_err() {
            self.is_cancelled = true;
            return closed();
        }
        match self.back.recv() {
            Ok(answer) => {
                self.is_private |= answer.is_private;
                self.is_cancelled |= answer.is_cancelled;
                answer.execution
            }
            // Closed after the attempt went out: nobody knows what it cost.
            Err(_) => {
                self.is_cancelled = true;
                Execution { cost_usd: None, ..closed() }
            }
        }
    }

    fn is_private(&self) -> bool {
        self.is_private
    }

    fn is_cancelled(&self) -> bool {
        self.is_cancelled
    }

    fn tell(&mut self, kind: Tone, text: String) {
        lock(&self.news).events.push(Event { kind, text });
    }

    fn began(&mut self, run: &str, folder: &Path) {
        lock(&self.news).run = Some(json!({"id":run, "folder":folder}));
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A conversation as the caller sees it.
struct Open {
    /// Of the attempt that is out.
    reader: Option<Reader>,
    messages: Receiver<Message>,
    answers: Sender<Answer>,
    news: Arc<Mutex<News>>,
    thread: thread::JoinHandle<()>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum About {
    /// One answer to a file session's packet.
    Session(Session),
    /// A pass on the iPhone's copy of the workspace.
    Copy(phone_copy::Pass),
    #[cfg(target_os = "macos")]
    Pass(Pass),
    #[cfg(target_os = "macos")]
    Comments(Comments),
}

/// Exactly one of `line` and `end`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Feed {
    ask: u64,
    /// Only a stated `false` lets another attempt out. What has arrived is paid for and read in any case.
    private: Option<bool>,
    #[serde(default)]
    cancelled: bool,
    line: Option<String>,
    end: Option<End>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    /// The request does not fit the state of its conversation.
    Invalid,
    Unknown,
    /// The conversation broke off.
    Broken,
    LibraryMissing,
    LibraryUnreadable,
}

#[derive(Default)]
struct Table {
    last: u64,
    open: HashMap<u64, Arc<Mutex<Option<Open>>>>,
}

#[derive(Default)]
pub struct Conversations(Mutex<Table>);

impl Conversations {
    /// Ask about private mode first: what comes back is to be sent.
    pub fn start(&self, store: &Store, about: About, now: chrono::DateTime<chrono::FixedOffset>, tag: String) -> Result<Value, Fault> {
        let (out, messages) = channel();
        let (answers, back) = channel();
        let news = Arc::new(Mutex::new(News::default()));
        let executor = match &about {
            About::Session(asked) => asked.model.executor,
            About::Copy(asked) => asked.model.executor,
            #[cfg(target_os = "macos")]
            About::Pass(asked) => asked.model.executor,
            #[cfg(target_os = "macos")]
            About::Comments(asked) => asked.model.executor,
        };
        let mut asker = Channel { executor, out: out.clone(), back, news: news.clone(), is_private: false, is_cancelled: false };
        let store = store.clone();
        let talk = move || {
            let done = match about {
                About::Session(asked) => session(&store, &asked, now, &mut asker).map_err(Refusal::Because),
                About::Copy(asked) => phone_copy::pass(&store, asked, now, &tag, &mut asker),
                #[cfg(target_os = "macos")]
                About::Pass(asked) => pass(&store, &asked, now, &tag, &mut asker),
                #[cfg(target_os = "macos")]
                About::Comments(asked) => comments(&store, &asked, now, &tag, &mut asker),
            };
            let _ = out.send(Message::Done(done));
        };
        let thread = thread::Builder::new().name("secretary".into()).stack_size(8 << 20).spawn(talk).map_err(|_| Fault::Broken)?;
        let mut open = Some(Open { reader: None, messages, answers, news, thread });
        let mut answer = next(&mut open)?;
        if open.is_some() {
            let mut table = lock(&self.0);
            table.last += 1;
            answer.insert("ask".into(), json!(table.last));
            let number = table.last;
            table.open.insert(number, Arc::new(Mutex::new(open)));
        }
        Ok(answer.into())
    }

    pub fn feed(&self, fed: Feed) -> Result<Value, Fault> {
        let talk = lock(&self.0).open.get(&fed.ask).cloned().ok_or(Fault::Unknown)?;
        let mut talk = lock(&talk);
        let open = talk.as_mut().ok_or(Fault::Unknown)?;
        match (fed.line, fed.end) {
            (Some(line), None) => {
                let mut events = Vec::new();
                open.reader.as_mut().ok_or(Fault::Invalid)?.line(&line, &mut events);
                Ok(json!({"events":events}))
            }
            (None, Some(end)) => {
                let (execution, log) = open.reader.take().ok_or(Fault::Invalid)?.finish(end);
                let answer = Answer { execution, is_private: fed.private != Some(false), is_cancelled: fed.cancelled };
                open.answers.send(answer).map_err(|_| Fault::Broken)?;
                let answer = next(&mut talk);
                if talk.is_none() {
                    lock(&self.0).open.remove(&fed.ask);
                }
                let mut answer = answer?;
                answer.extend(log.map(|log| ("log".to_string(), log)));
                Ok(answer.into())
            }
            _ => Err(Fault::Invalid),
        }
    }

    /// Returns when the conversation has written down how far it came. One that is over is not there any more.
    pub fn close(&self, ask: u64) {
        let talk = lock(&self.0).open.remove(&ask);
        if let Some(Open { answers, messages, thread, .. }) = talk.and_then(|talk| lock(&talk).take()) {
            drop((answers, messages));
            let _ = thread.join();
        }
    }
}

/// Waits for what the conversation says next. After its last word nothing is left of it.
fn next(open: &mut Option<Open>) -> Result<Map<String, Value>, Fault> {
    let talk = open.as_mut().ok_or(Fault::Unknown)?;
    let message = talk.messages.recv();
    let news = std::mem::take(&mut *lock(&talk.news));
    let mut answer = Map::from_iter([("events".to_string(), json!(news.events))]);
    answer.extend(news.run.map(|run| ("run".to_string(), run)));
    if let Ok(Message::Attempt(attempt)) = message {
        answer.insert("attempt".into(), json!({"folder":attempt.folder, "wire":attempt.wire}));
        talk.reader = Some(attempt.reader);
        return Ok(answer);
    }
    let thread = open.take().map(|talk| talk.thread);
    let done = match message {
        Ok(Message::Done(done)) => done,
        _ => return Err(Fault::Broken),
    };
    // So the workspace is free again when the caller hears of it.
    let _ = thread.map(thread::JoinHandle::join);
    let (name, value) = match done {
        Ok(done) => ("done", done),
        Err(Refusal::Because(reason)) => ("refused", json!(reason)),
        Err(Refusal::Nothing) => ("nothing", json!(true)),
        Err(Refusal::LibraryMissing) => return Err(Fault::LibraryMissing),
        Err(Refusal::LibraryUnreadable) => return Err(Fault::LibraryUnreadable),
    };
    answer.insert(name.into(), value);
    Ok(answer)
}

/// Upper estimate for a button: a packet with what waits, the document around it and the rules.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Estimated {
    executor: Executor,
    model: String,
    pending_bytes: usize,
    source_kb: usize,
    prices: Option<PathBuf>,
}

pub fn estimate(store: &Store, asked: &Estimated) -> Option<f64> {
    let model = Model { executor: asked.executor, program: None, model: None, effort: None, budget: 0.0, prices: asked.prices.clone() };
    let bytes = asked.pending_bytes.min(asked.source_kb * 1000) + 50_000 + 32_000;
    model.prices(store).estimate(bytes, asked.executor, Some(&asked.model)).map(|estimate| estimate.usd)
}
