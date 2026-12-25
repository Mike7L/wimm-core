//! What is said to a chat model: the body of every request, the reading of the
//! streamed reply, the history with its tool calls, repeats after a refused
//! field, limits and usage. The caller owns the connection, the key, the clock,
//! cancellation, the tools and the log, and is told the next step after each feed.
//!
//! An exchange is one question with all its tool rounds:
//! `start` gives the first `send`. Then, for each `send`, either `refused` (an HTTP
//! error) or every `line` of the reply and `end`. `end` answers with the round's
//! `log` and what comes next: `calls` to run (their `results` are fed back),
//! another `send`, `done`, or `failed`.
pub(crate) mod claude;
mod gemini;

use crate::letters::swift_trim;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use unicode_segmentation::UnicodeSegmentation;

/// Requests per exchange, and tool calls across them.
const MAX_ROUNDS: usize = 8;
const MAX_CALLS: usize = 16;

const LIMIT_REACHED: &str = "error: the read limit of this exchange is reached; answer from what you have already read and say what is missing";
const INVALID_INPUT: &str = "error: the tool input was not valid JSON; call the tool again";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelError {
    /// The request does not fit its operation or the state of its exchange.
    Invalid,
    UnknownExchange,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Provider {
    Claude,
    Gemini,
}

/// How much the model may think. The names are those the event log has always had.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Depth {
    // Claude
    Least,
    Low,
    Medium,
    // Gemini
    MinimalLevel,
    ZeroBudget,
    LowLevel,
    MediumLevel,
    // Both
    ModelDefault,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Start {
    pub(crate) provider: Provider,
    pub(crate) model: String,
    pub(crate) system: String,
    pub(crate) messages: Vec<Message>,
    /// None: the least the model accepts.
    pub(crate) depth: Option<Depth>,
    /// Sent as given. Whether the model takes one is the caller's rule.
    pub(crate) temperature: Option<f64>,
    pub(crate) tools: Vec<Tool>,
    /// The provider's own web search.
    pub(crate) search: bool,
    /// The log keeps texts, so each `send` brings the one to log.
    pub(crate) log_text: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Message {
    pub(crate) role: Role,
    pub(crate) text: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Role {
    User,
    Model,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Tool {
    pub(crate) name: String,
    pub(crate) description: String,
    /// JSON Schema as text.
    pub(crate) parameters: String,
}

/// Exactly one of `line`, `refused`, `end` and `results`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Feed {
    pub(crate) exchange: u64,
    /// Only a stated `false` lets another request out. What has arrived is paid
    /// for and read in any case.
    private: Option<bool>,
    line: Option<String>,
    refused: Option<HttpError>,
    end: Option<bool>,
    pub(crate) results: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HttpError {
    status: i64,
    body: String,
}

/// What a model answered 400 to: asked without it from then on, until the core closes.
#[derive(Default)]
struct Refused {
    /// Claude's thinking and effort fields.
    depth: HashSet<String>,
    cache: HashSet<String>,
    search: HashSet<String>,
    /// The least thinking a Gemini model accepted instead of the usual one.
    thinking: HashMap<String, Depth>,
}

#[derive(Default)]
struct Open {
    last: u64,
    exchanges: HashMap<u64, Arc<Mutex<Exchange>>>,
}

/// The exchanges of one core. Calls may come from several threads; two for the
/// same exchange wait for each other.
#[derive(Default)]
pub struct Models {
    open: Mutex<Open>,
    refused: Mutex<Refused>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
impl Feed {
    /// The results of the calls of `exchange`, for a request that may go out.
    pub(crate) fn results(exchange: u64, results: Vec<String>) -> Feed {
        Feed { exchange, private: Some(false), line: None, refused: None, end: None, results: Some(results) }
    }
}

impl Models {
    /// Ask about private mode first: the answer is to be sent.
    pub fn start(&self, q: Start) -> Result<Value, ModelError> {
        let mut exchange = Exchange::new(q)?;
        let send = exchange.send(&lock(&self.refused));
        let mut open = lock(&self.open);
        open.last += 1;
        let number = open.last;
        open.exchanges.insert(number, Arc::new(Mutex::new(exchange)));
        Ok(json!({"exchange":number, "send":send}))
    }

    pub fn feed(&self, q: Feed) -> Result<Value, ModelError> {
        let exchange = lock(&self.open).exchanges.get(&q.exchange).cloned().ok_or(ModelError::UnknownExchange)?;
        let mut exchange = lock(&exchange);
        let mut out = Map::new();
        let next = match (q.line, q.refused, q.end, q.results) {
            (Some(line), None, None, None) => exchange.line(&line, &mut out)?,
            (None, Some(error), None, None) => exchange.refused(&error, &mut lock(&self.refused), &mut out)?,
            (None, None, Some(true), None) => exchange.end(&mut out)?,
            (None, None, None, Some(results)) => exchange.results(results)?,
            _ => return Err(ModelError::Invalid),
        };
        match next {
            Next::Line => {}
            Next::Calls(calls) => {
                out.insert("calls".into(), calls);
            }
            Next::Done => {
                exchange.phase = Phase::Over;
                out.insert("done".into(), json!(true));
            }
            Next::Failed(failed) => {
                exchange.phase = Phase::Over;
                out.insert("failed".into(), failed.json());
            }
            Next::Send if q.private == Some(false) => {
                out.insert("send".into(), exchange.send(&lock(&self.refused)));
            }
            Next::Send => {
                exchange.phase = Phase::Over;
                out.insert("private".into(), json!(true));
            }
        }
        Ok(Value::Object(out))
    }

    pub fn close(&self, exchange: u64) {
        let closed = lock(&self.open).exchanges.remove(&exchange);
        drop(closed);
    }
}

enum Next {
    Line,
    Send,
    Calls(Value),
    Done,
    Failed(Failed),
}

/// The end of an exchange that the user is told about.
pub(crate) struct Failed {
    /// The provider's answer, not a decision made here.
    is_status: bool,
    code: i64,
    pub(crate) message: String,
}

impl Failed {
    fn status(code: i64, message: String) -> Failed {
        Failed { is_status: true, code, message }
    }

    fn chat(code: i64, message: &str) -> Failed {
        Failed { is_status: false, code, message: message.into() }
    }

    fn limit() -> Failed {
        Failed::chat(2, "Достигнут предел чтения контекста. Уточни вопрос.")
    }

    fn json(self) -> Value {
        json!({"status":self.is_status, "code":self.code, "message":self.message})
    }
}

enum Phase {
    Reading,
    /// The turn's calls in order; those without a result are with the caller.
    Calling(Vec<Call>),
    Over,
}

/// A call the model asked for.
struct Call {
    name: String,
    id: Option<String>,
    /// None: the input was not JSON.
    arguments: Option<Value>,
    result: Option<CallResult>,
}

struct CallResult {
    text: String,
    is_error: bool,
}

enum Outcome {
    Done,
    Failed(Failed),
    /// The same turn goes back unchanged and is continued.
    Resume,
    Calls(Vec<Call>),
}

/// One whole reply.
struct Round {
    /// Blocks or parts as the model sent them: the next request returns them.
    turn: Vec<Value>,
    attributes: Map<String, Value>,
    /// What the provider searched the web for.
    queries: Vec<String>,
    outcome: Outcome,
}

enum Reader {
    Claude(claude::Reader),
    Gemini(gemini::Reader),
}

/// A tool as declared. `parameters` is parsed once.
struct Declared {
    name: String,
    description: String,
    parameters: Value,
}

struct Exchange {
    provider: Provider,
    model: String,
    system: String,
    history: Vec<Value>,
    last_user: String,
    depth: Option<Depth>,
    temperature: Option<f64>,
    tools: Vec<Declared>,
    search: bool,
    log_text: bool,
    round: usize,
    calls: usize,
    /// The last round, or one after the read budget is spent, may not call tools:
    /// the model answers from what it has read.
    is_final: bool,
    gap: Gap,
    reader: Reader,
    phase: Phase,
}

impl Exchange {
    fn new(q: Start) -> Result<Exchange, ModelError> {
        let tools = q.tools.into_iter().map(|tool| {
            let parameters = serde_json::from_str(&tool.parameters).map_err(|_| ModelError::Invalid)?;
            Ok(Declared { name: tool.name, description: tool.description, parameters })
        });
        let fits = match q.provider {
            Provider::Claude => matches!(q.depth, None | Some(Depth::Least | Depth::Low | Depth::Medium | Depth::ModelDefault)),
            Provider::Gemini => !matches!(q.depth, Some(Depth::Least | Depth::Low | Depth::Medium)),
        };
        if !fits {
            return Err(ModelError::Invalid);
        }
        let last_user = q.messages.iter().rev().find(|m| m.role == Role::User).map(|m| m.text.clone());
        let history = q.messages.into_iter().map(|m| match q.provider {
            Provider::Claude => claude::message(m.role, m.text),
            Provider::Gemini => gemini::message(m.role, m.text),
        });
        Ok(Exchange {
            provider: q.provider,
            history: history.collect(),
            last_user: last_user.unwrap_or_default(),
            model: q.model,
            system: q.system,
            depth: q.depth,
            temperature: q.temperature,
            tools: tools.collect::<Result<_, _>>()?,
            search: q.search,
            log_text: q.log_text,
            round: 0,
            calls: 0,
            is_final: false,
            gap: Gap::default(),
            reader: Reader::Claude(claude::Reader::default()),
            phase: Phase::Over,
        })
    }

    /// The next request, and a reader for its reply.
    fn send(&mut self, refused: &Refused) -> Value {
        let mut body = match self.provider {
            Provider::Claude => {
                let asked = claude::Asked::new(self, refused);
                let body = claude::body(self, asked);
                self.reader = Reader::Claude(claude::Reader::new(asked));
                body
            }
            Provider::Gemini => {
                let asked = gemini::Asked::new(self, refused);
                // One form for the whole exchange, every tool round included.
                self.depth = Some(asked.thinking);
                let body = gemini::body(self, asked);
                self.reader = Reader::Gemini(gemini::Reader::new(asked));
                body
            }
        };
        // The same prefix in every round is what the provider caches. Sorted already
        // unless another crate of the build turns on `preserve_order`.
        body.sort_all_objects();
        self.phase = Phase::Reading;
        let mut send = json!({"body":body.to_string()});
        if self.log_text {
            send["log_user"] = json!(self.logged());
        }
        send
    }

    fn logged(&self) -> String {
        if self.tools.is_empty() {
            return self.last_user.clone();
        }
        let mut history = match self.provider {
            Provider::Claude => Value::Array(self.history.iter().map(claude::loggable).collect()),
            Provider::Gemini => Value::Array(self.history.clone()),
        };
        history.sort_all_objects();
        history.to_string()
    }

    fn reading(&self) -> Result<(), ModelError> {
        matches!(self.phase, Phase::Reading).then_some(()).ok_or(ModelError::Invalid)
    }

    fn line(&mut self, line: &str, out: &mut Map<String, Value>) -> Result<Next, ModelError> {
        self.reading()?;
        // The provider's own names of its events add nothing to the data.
        let Some(event) = line.strip_prefix("data:").and_then(|data| serde_json::from_str::<Value>(data).ok()) else {
            return Ok(Next::Line);
        };
        let text = match &mut self.reader {
            Reader::Claude(reader) => reader.event(event),
            Reader::Gemini(reader) => Ok(reader.chunk(event)),
        };
        match text {
            Ok(text) if text.is_empty() => {}
            Ok(text) => {
                if self.gap.is_before(&text) {
                    out.insert("space".into(), json!(true));
                }
                out.insert("text".into(), json!(text));
            }
            Err(failed) => return Ok(Next::Failed(failed)),
        }
        Ok(Next::Line)
    }

    /// A refused field is dropped and the same round asked again; any other error ends the exchange.
    fn refused(&mut self, error: &HttpError, refused: &mut Refused, out: &mut Map<String, Value>) -> Result<Next, ModelError> {
        self.reading()?;
        let decision = match &self.reader {
            Reader::Claude(reader) => claude::refused(reader.asked, &self.model, error, refused),
            Reader::Gemini(reader) => gemini::refused(reader.asked, &self.model, error, refused, &mut self.depth),
        };
        Ok(match decision {
            Ok(log) => {
                out.insert("log_error".into(), json!(log));
                Next::Send
            }
            Err(failed) => Next::Failed(failed),
        })
    }

    fn end(&mut self, out: &mut Map<String, Value>) -> Result<Next, ModelError> {
        self.reading()?;
        let round = match &mut self.reader {
            Reader::Claude(reader) => std::mem::take(reader).finish(self.depth),
            Reader::Gemini(reader) => std::mem::take(reader).finish(),
        };
        out.insert("log".into(), Value::Object(round.attributes));
        if self.search && !round.queries.is_empty() {
            out.insert("queries".into(), json!(round.queries));
        }
        let mut calls = match round.outcome {
            Outcome::Done => return Ok(Next::Done),
            Outcome::Failed(failed) => return Ok(Next::Failed(failed)),
            Outcome::Resume => {
                self.answered(round.turn);
                return Ok(self.next());
            }
            Outcome::Calls(calls) => calls,
        };
        if self.tools.is_empty() {
            return Ok(Next::Failed(Failed::chat(1, "Модель запросила недоступный инструмент чтения.")));
        }
        if self.is_final {
            return Ok(Next::Failed(Failed::limit()));
        }
        self.answered(round.turn);
        let mut run = Vec::new();
        for call in &mut calls {
            self.calls += 1;
            // Every call gets its result, so the history stays well formed.
            let error = if self.calls > MAX_CALLS {
                LIMIT_REACHED.to_string()
            } else if let Some(arguments) = &call.arguments {
                if self.tools.iter().any(|tool| tool.name == call.name) {
                    run.push(json!({"name":call.name, "arguments":arguments.to_string()}));
                    continue;
                }
                // Never executed; the model can correct itself (a misspelled name).
                let names: Vec<&str> = self.tools.iter().map(|tool| tool.name.as_str()).collect();
                format!("error: no tool named {}; available: {}", call.name, names.join(", "))
            } else {
                INVALID_INPUT.to_string()
            };
            call.result = Some(CallResult { text: error, is_error: true });
        }
        if run.is_empty() {
            self.return_results(calls);
            return Ok(self.next());
        }
        self.phase = Phase::Calling(calls);
        Ok(Next::Calls(Value::Array(run)))
    }

    /// The texts of the calls handed out by `end`, in their order.
    fn results(&mut self, texts: Vec<String>) -> Result<Next, ModelError> {
        let Phase::Calling(calls) = &mut self.phase else { return Err(ModelError::Invalid) };
        if calls.iter().filter(|call| call.result.is_none()).count() != texts.len() {
            return Err(ModelError::Invalid);
        }
        for (call, text) in calls.iter_mut().filter(|call| call.result.is_none()).zip(texts) {
            call.result = Some(CallResult { text, is_error: false });
        }
        let calls = std::mem::take(calls);
        self.return_results(calls);
        Ok(self.next())
    }

    fn answered(&mut self, turn: Vec<Value>) {
        self.history.push(match self.provider {
            Provider::Claude => json!({"role":"assistant", "content":turn}),
            Provider::Gemini => json!({"role":"model", "parts":turn}),
        });
    }

    /// All results of one turn travel in one message.
    fn return_results(&mut self, calls: Vec<Call>) {
        self.history.push(match self.provider {
            Provider::Claude => json!({"role":"user", "content":calls.into_iter().map(claude::result).collect::<Vec<_>>()}),
            Provider::Gemini => json!({"role":"user", "parts":calls.into_iter().map(gemini::result).collect::<Vec<_>>()}),
        });
    }

    fn next(&mut self) -> Next {
        self.round += 1;
        if self.round == MAX_ROUNDS {
            return Next::Failed(Failed::limit());
        }
        self.is_final = self.round == MAX_ROUNDS - 1 || self.calls >= MAX_CALLS;
        self.gap.new_round();
        Next::Send
    }
}

/// The texts of successive rounds are read as one reply: a round's first piece gets
/// a space when the text before it ended without one («…черновик.Черновик…»).
#[derive(Default)]
struct Gap {
    /// The text so far ends with whitespace. None: there is no text.
    ends_white: Option<bool>,
    is_new_round: bool,
}

impl Gap {
    fn new_round(&mut self) {
        self.is_new_round = self.ends_white.is_some();
    }

    /// `text` is not empty.
    fn is_before(&mut self, text: &str) -> bool {
        // A character with its marks is as white as its first code point.
        let is_white = |character: Option<&str>| character.and_then(|c| c.chars().next()).is_some_and(char::is_whitespace);
        let space = self.is_new_round && self.ends_white == Some(false) && !is_white(Some(text));
        self.is_new_round = false;
        self.ends_white = Some(is_white(text.graphemes(true).next_back()));
        space
    }
}

/// The first `count` characters as a reader counts them.
fn prefix(text: &str, count: usize) -> &str {
    text.grapheme_indices(true).nth(count).map_or(text, |(end, _)| &text[..end])
}

/// A whole number, also one written as `10.0`.
fn whole(value: Option<&Value>) -> Option<i64> {
    let value = value?;
    value.as_i64().or_else(|| value.as_f64().filter(|n| n.fract() == 0.0 && n.abs() < 9e15).map(|n| n as i64))
}

#[derive(Default, Clone, Copy)]
pub(crate) struct Usage {
    pub(crate) input: Option<i64>,
    pub(crate) output: Option<i64>,
    total: Option<i64>,
    pub(crate) cached: Option<i64>,
    audio: Option<i64>,
    thoughts: Option<i64>,
}

impl Usage {
    /// The log's own names: the cost report reads them.
    pub(crate) fn log(self, attributes: &mut Map<String, Value>) {
        for (name, count) in [
            ("tokens_in", self.input), ("tokens_out", self.output), ("tokens_total", self.total),
            ("tokens_cached_in", self.cached), ("tokens_audio", self.audio), ("tokens_thoughts", self.thoughts),
        ] {
            if let Some(count) = count {
                attributes.insert(name.into(), json!(count.to_string()));
            }
        }
    }
}

impl Depth {
    fn name(self) -> &'static str {
        match self {
            Depth::Least => "least",
            Depth::Low => "low",
            Depth::Medium => "medium",
            Depth::MinimalLevel => "minimalLevel",
            Depth::ZeroBudget => "zeroBudget",
            Depth::LowLevel => "lowLevel",
            Depth::MediumLevel => "mediumLevel",
            Depth::ModelDefault => "modelDefault",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn start(models: &Models, more: Value) -> Value {
        let mut q = json!({"provider":"claude", "model":"claude-opus-5-6", "system":"s", "messages":[{"role":"user", "text":"q"}],
                           "tools":[{"name":"read", "description":"Read", "parameters":"{\"type\":\"object\"}"}], "search":false, "log_text":false});
        q.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        models.start(serde_json::from_value(q).unwrap()).unwrap()
    }

    fn feed(models: &Models, more: Value) -> Result<Value, ModelError> {
        let mut q = json!({"exchange":1, "private":false});
        q.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        models.feed(serde_json::from_value(q).unwrap())
    }

    /// Up to a `tool_use` turn whose call waits for its result.
    fn ask_for_a_call(models: &Models) -> Value {
        for event in [
            json!({"type":"content_block_start", "index":0, "content_block":{"type":"tool_use", "id":"t1", "name":"read", "input":{}}}),
            json!({"type":"content_block_stop", "index":0}),
            json!({"type":"message_delta", "delta":{"stop_reason":"tool_use"}, "usage":{"output_tokens":3}}),
        ] {
            assert_eq!(feed(models, json!({"line":format!("data: {event}")})), Ok(json!({})));
        }
        feed(models, json!({"end":true})).unwrap()
    }

    #[test]
    fn private_mode_lets_the_paid_answer_end_but_no_request_out() {
        for private in [json!(true), Value::Null] {
            let models = Models::default();
            start(&models, json!({}));
            let ended = ask_for_a_call(&models);
            assert_eq!(ended["calls"], json!([{"name":"read", "arguments":"{}"}]));
            let answer = feed(&models, json!({"results":["evidence"], "private":private})).unwrap();
            assert_eq!(answer, json!({"private":true}));
            assert_eq!(feed(&models, json!({"end":true})), Err(ModelError::Invalid), "the exchange is over");

            // The same for a repeat after a refused field, whose refusal is still logged.
            let models = Models::default();
            start(&models, json!({}));
            let answer = feed(&models, json!({"refused":{"status":400, "body":"effort"}, "private":private})).unwrap();
            assert_eq!((answer["private"].clone(), answer.get("send")), (json!(true), None));
            assert!(answer["log_error"].is_string());

            // A whole answer is read and its cost logged.
            let models = Models::default();
            start(&models, json!({}));
            let text = json!({"type":"content_block_start", "index":0, "content_block":{"type":"text", "text":""}});
            let piece = json!({"type":"content_block_delta", "index":0, "delta":{"type":"text_delta", "text":"Да."}});
            feed(&models, json!({"line":format!("data: {text}"), "private":private})).unwrap();
            assert_eq!(feed(&models, json!({"line":format!("data: {piece}"), "private":private})).unwrap(), json!({"text":"Да."}));
            let ended = feed(&models, json!({"end":true, "private":private})).unwrap();
            assert_eq!((&ended["done"], &ended["log"]["effort"]), (&json!(true), &json!("least")));
        }
    }

    #[test]
    fn a_feed_out_of_place_is_refused() {
        let models = Models::default();
        assert_eq!(feed(&models, json!({"end":true})), Err(ModelError::UnknownExchange));
        start(&models, json!({}));
        for wrong in [json!({}), json!({"end":false}), json!({"end":true, "line":""}), json!({"results":[]})] {
            assert_eq!(feed(&models, wrong), Err(ModelError::Invalid));
        }
        ask_for_a_call(&models);
        for wrong in [json!({"results":[]}), json!({"results":["a", "b"]}), json!({"line":""}), json!({"end":true})] {
            assert_eq!(feed(&models, wrong), Err(ModelError::Invalid));
        }
        assert!(feed(&models, json!({"results":["a"]})).unwrap()["send"]["body"].is_string());
        models.close(1);
        assert_eq!(feed(&models, json!({"end":true})), Err(ModelError::UnknownExchange));
    }

    #[test]
    fn a_start_that_does_not_fit_is_refused() {
        let q = |more: Value| {
            let mut q = json!({"provider":"gemini", "model":"m", "system":"", "messages":[], "tools":[], "search":false, "log_text":false});
            q.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            Models::default().start(serde_json::from_value(q).unwrap()).map(|_| ())
        };
        assert_eq!(q(json!({})), Ok(()));
        assert_eq!(q(json!({"depth":"least"})), Err(ModelError::Invalid));
        assert_eq!(q(json!({"provider":"claude", "depth":"zeroBudget"})), Err(ModelError::Invalid));
        assert_eq!(q(json!({"tools":[{"name":"a", "description":"", "parameters":"{"}]})), Err(ModelError::Invalid));
    }

    #[test]
    fn the_body_has_one_order_of_keys_and_text_to_log_only_when_asked() {
        let models = Models::default();
        let more = json!({"tools":[{"name":"read", "description":"Read", "parameters":"{\"type\":\"object\",\"properties\":{\"b\":{},\"a\":{}}}"}]});
        let send = start(&models, more)["send"].clone();
        let body = send["body"].as_str().unwrap();
        assert!(body.starts_with("{\"cache_control\"") && body.contains("{\"properties\":{\"a\":{},\"b\":{}},\"type\":\"object\"}"), "{body}");
        assert!(send.get("log_user").is_none());
        assert!(start(&models, json!({"log_text":true}))["send"]["log_user"].is_string());
    }
}
