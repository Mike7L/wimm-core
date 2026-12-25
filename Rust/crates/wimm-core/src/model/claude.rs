//! Anthropic's Messages API.
use super::{prefix, swift_trim, whole, Call, Depth, Exchange, Failed, HttpError, Outcome, Refused, Role, Round, Usage};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};

/// Room for the answer and for thinking, which counts toward the cap even when its text is not returned.
const MAX_TOKENS: u64 = 16_000;
/// Web searches one request may make; each is billed on top of tokens.
const MAX_SEARCHES: u64 = 3;

/// The optional fields of one request.
#[derive(Default, Clone, Copy)]
pub(super) struct Asked {
    depth: bool,
    cache: bool,
    search: bool,
}

impl Asked {
    pub(super) fn new(exchange: &Exchange, refused: &Refused) -> Asked {
        let model = &exchange.model;
        Asked {
            depth: !refused.depth.contains(model),
            cache: !refused.cache.contains(model),
            search: exchange.search && !refused.search.contains(model),
        }
    }
}

pub(super) fn message(role: Role, text: String) -> Value {
    json!({"role":if role == Role::User { "user" } else { "assistant" }, "content":text})
}

/// The request fields for a depth. Claude Sonnet 5.5 rejects `disabled` and turns
/// thinking off with `between_tools`; Haiku 5.5 takes `disabled`; the others cannot
/// switch it off, so low effort is the least they do.
fn depth(depth: Option<Depth>, model: &str) -> (Option<&'static str>, Option<&'static str>) {
    let model = model.to_lowercase();
    match depth.unwrap_or(Depth::Least) {
        Depth::Low => (None, Some("low")),
        Depth::Medium => (None, Some("medium")),
        Depth::ModelDefault => (None, None),
        _ if model.starts_with("claude-sonnet-5-5") => (Some("between_tools"), Some("low")),
        _ if model.starts_with("claude-haiku-5-5") => (Some("disabled"), Some("low")),
        _ => (None, Some("low")),
    }
}

pub(super) fn body(exchange: &Exchange, asked: Asked) -> Value {
    let mut body = json!({"model":exchange.model, "max_tokens":MAX_TOKENS, "stream":true,
                          "system":exchange.system, "messages":exchange.history});
    if asked.cache {
        // Tools and the system prompt are the same in every round and every exchange, so
        // the marker on the system block gives them one read point; the top-level field
        // moves a second one to the end of the conversation. Neither touches the history.
        let ephemeral = json!({"type":"ephemeral"});
        body["system"] = json!([{"type":"text", "text":exchange.system, "cache_control":ephemeral}]);
        body["cache_control"] = ephemeral;
    }
    if asked.depth {
        let (thinking, effort) = depth(exchange.depth, &exchange.model);
        if let Some(thinking) = thinking {
            body["thinking"] = json!({"type":thinking});
        }
        if let Some(effort) = effort {
            body["output_config"] = json!({"effort":effort});
        }
    }
    let mut tools: Vec<Value> = exchange.tools.iter()
        .map(|tool| json!({"name":tool.name, "description":tool.description, "input_schema":tool.parameters}))
        .collect();
    if asked.search {
        // The basic tool: the model calls the search directly, one query per call, and
        // the query it wrote is in the `server_tool_use` block.
        tools.push(json!({"type":"web_search_20250305", "name":"web_search", "max_uses":MAX_SEARCHES}));
    }
    if !tools.is_empty() {
        // The history holds tool calls, so the definitions stay; `none` forbids new ones.
        body["tools"] = Value::Array(tools);
        if exchange.is_final {
            body["tool_choice"] = json!({"type":"none"});
        }
    }
    body
}

/// Without the opaque payloads that only the API reads.
pub(super) fn loggable(value: &Value) -> Value {
    match value {
        Value::Object(object) => Value::Object(object.iter()
            .filter(|(key, _)| !["encrypted_content", "encrypted_index", "signature", "data"].contains(&key.as_str()))
            .map(|(key, inner)| (key.clone(), loggable(inner)))
            .collect()),
        Value::Array(list) => Value::Array(list.iter().map(loggable).collect()),
        other => other.clone(),
    }
}

pub(super) fn result(call: Call) -> Value {
    let result = call.result.expect("every call has its result");
    let mut block = json!({"type":"tool_result", "tool_use_id":call.id.unwrap_or_default(), "content":result.text});
    if result.is_error {
        block["is_error"] = json!(true);
    }
    block
}

/// What to log before the same request goes again without the refused field.
pub(super) fn refused(asked: Asked, model: &str, error: &HttpError, refused: &mut Refused) -> Result<String, Failed> {
    // `{"type":"error","error":{"type":…,"message":…}}`, else the raw body.
    let parsed = serde_json::from_str::<Value>(&error.body).ok();
    let message = parsed.as_ref().and_then(|body| body["error"]["message"].as_str()).unwrap_or_else(|| swift_trim(&error.body));
    let lowered = message.to_lowercase();
    let says = |words: [&str; 2]| words.iter().any(|word| lowered.contains(word));
    let (what, models) = if error.status == 400 && asked.depth && says(["thinking", "effort"]) {
        ("thinking or effort not accepted", &mut refused.depth)
    } else if error.status == 400 && asked.cache && lowered.contains("cache_control") {
        ("cache_control not accepted", &mut refused.cache)
    } else if error.status == 400 && asked.search && says(["web search", "web_search"]) {
        // Switched off for the organization, or a model without it.
        ("web search not accepted", &mut refused.search)
    } else {
        return Err(Failed::status(error.status, format!("Claude HTTP {}: {}", error.status, prefix(message, 400))));
    };
    models.insert(model.to_string());
    Ok(format!("HTTP 400 ({what}): {}", prefix(message, 300)))
}

/// Rebuilds the assistant turn. Every block is kept as the API sent it (thinking with
/// its signature, search results with their encrypted content), because the next
/// request must send the turn back unchanged.
#[derive(Default)]
pub(crate) struct Reader {
    pub(super) asked: Asked,
    blocks: BTreeMap<i64, Map<String, Value>>,
    /// Tool input arrives in pieces of JSON text.
    inputs: BTreeMap<i64, String>,
    /// Blocks whose input was cut off (`max_tokens`): the call is answered with an error, never run.
    invalid: HashSet<i64>,
    stop_reason: String,
    searches: i64,
    input: Option<i64>,
    cache_read: Option<i64>,
    cache_write: Option<i64>,
    output: Option<i64>,
}

fn append(block: &mut Map<String, Value>, key: &str, more: &str) {
    let mut text = block.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
    text.push_str(more);
    block.insert(key.into(), Value::String(text));
}

impl Reader {
    pub(super) fn new(asked: Asked) -> Reader {
        Reader { asked, ..Reader::default() }
    }

    /// Text to pass on, "" for none.
    pub(crate) fn event(&mut self, mut event: Value) -> Result<String, Failed> {
        let index = whole(event.get("index"));
        match event["type"].as_str().unwrap_or_default() {
            "message_start" => self.meter(&event["message"]["usage"]),
            "content_block_start" => {
                if let (Some(index), Value::Object(block)) = (index, event["content_block"].take()) {
                    if matches!(block.get("type").and_then(Value::as_str), Some("tool_use" | "server_tool_use")) {
                        self.inputs.insert(index, String::new());
                    }
                    self.blocks.insert(index, block);
                }
            }
            "content_block_delta" => {
                let delta = &mut event["delta"];
                if let Some((index, block)) = index.and_then(|index| Some((index, self.blocks.get_mut(&index)?))) {
                    let text = |key: &str| delta[key].as_str().unwrap_or_default().to_string();
                    match delta["type"].as_str().unwrap_or_default() {
                        "text_delta" => {
                            let piece = text("text");
                            append(block, "text", &piece);
                            return Ok(piece);
                        }
                        "input_json_delta" => self.inputs.entry(index).or_default().push_str(&text("partial_json")),
                        "thinking_delta" => append(block, "thinking", &text("thinking")),
                        "signature_delta" => append(block, "signature", &text("signature")),
                        "citations_delta" => {
                            if let Some(citation) = delta.get_mut("citation") {
                                let list = block.entry("citations").or_insert_with(|| json!([]));
                                if !list.is_array() {
                                    *list = json!([]);
                                }
                                list.as_array_mut().expect("a list").push(citation.take());
                            }
                        }
                        _ => {}
                    }
                }
            }
            "content_block_stop" => {
                if let Some((index, raw)) = index.and_then(|index| Some((index, self.inputs.remove(&index)?))) {
                    let input = match serde_json::from_str(&raw) {
                        Ok(Value::Object(input)) => input,
                        _ => {
                            if !swift_trim(&raw).is_empty() {
                                self.invalid.insert(index);
                            }
                            Map::new()
                        }
                    };
                    if let Some(block) = self.blocks.get_mut(&index) {
                        block.insert("input".into(), Value::Object(input));
                    }
                }
            }
            "message_delta" => {
                if let Some(reason) = event["delta"]["stop_reason"].as_str() {
                    self.stop_reason = reason.to_string();
                }
                self.meter(&event["usage"]);
                if let Some(made) = whole(event["usage"]["server_tool_use"].get("web_search_requests")) {
                    self.searches = made;
                }
            }
            "error" => {
                let error = &event["error"];
                let kind = error["type"].as_str().unwrap_or("error");
                let code = if kind == "overloaded_error" { 529 } else { 500 };
                return Err(Failed::status(code, format!("Claude: {}", error["message"].as_str().unwrap_or(kind))));
            }
            _ => {}
        }
        Ok(String::new())
    }

    fn meter(&mut self, usage: &Value) {
        for (name, count) in [
            ("input_tokens", &mut self.input), ("cache_read_input_tokens", &mut self.cache_read),
            ("cache_creation_input_tokens", &mut self.cache_write), ("output_tokens", &mut self.output),
        ] {
            *count = whole(usage.get(name)).or(*count);
        }
    }

    /// Empty until the answer is over.
    pub(crate) fn stop_reason(&self) -> &str {
        &self.stop_reason
    }

    /// Anthropic counts cached input beside `input_tokens`; the log keeps it inside the
    /// prompt count, as for the other providers. Thinking is part of `output_tokens`.
    pub(crate) fn usage(&self) -> Usage {
        if self.input.is_none() && self.output.is_none() {
            return Usage::default();
        }
        let input = self.input.map(|n| n + self.cache_read.unwrap_or(0) + self.cache_write.unwrap_or(0));
        let total = input.zip(self.output).map(|(input, output)| input + output);
        Usage { input, output: self.output, total, cached: self.cache_read, ..Usage::default() }
    }

    pub(super) fn finish(self, depth: Option<Depth>) -> Round {
        let usage = self.usage();
        let (mut turn, mut calls, mut queries) = (Vec::new(), Vec::new(), Vec::new());
        for (index, block) in self.blocks {
            let field = |key: &str| block.get(key).and_then(Value::as_str);
            match field("type") {
                // The API rejects an empty one.
                Some("text") if field("text").unwrap_or_default().is_empty() => continue,
                Some("tool_use") => {
                    let input = block.get("input").filter(|input| input.is_object()).cloned().unwrap_or_else(|| json!({}));
                    calls.push(Call {
                        name: field("name").unwrap_or_default().to_string(),
                        id: field("id").map(str::to_string),
                        arguments: (!self.invalid.contains(&index)).then_some(input),
                        result: None,
                    });
                }
                Some("server_tool_use") if field("name") == Some("web_search") => {
                    queries.extend(block.get("input").and_then(|input| input["query"].as_str()).map(str::to_string));
                }
                _ => {}
            }
            turn.push(Value::Object(block));
        }
        let mut attributes = Map::new();
        attributes.insert("tool_calls".into(), json!(calls.len().to_string()));
        attributes.insert("effort".into(), json!(if self.asked.depth { depth.unwrap_or(Depth::Least).name() } else { "plain" }));
        attributes.insert("stop_reason".into(), json!(self.stop_reason));
        // Billed per search on top of tokens; not a token counter.
        if self.searches > 0 {
            attributes.insert("web_search_queries".into(), json!(self.searches.to_string()));
        }
        usage.log(&mut attributes);
        let outcome = match self.stop_reason.as_str() {
            "refusal" => Outcome::Failed(Failed::chat(3, "Модель отказалась отвечать на этот вопрос.")),
            // A long search on the server.
            "pause_turn" => Outcome::Resume,
            "tool_use" if !calls.is_empty() => Outcome::Calls(calls),
            _ => Outcome::Done,
        };
        Round { turn, attributes, queries, outcome }
    }
}
