//! Google's `streamGenerateContent`.
use super::{prefix, whole, Call, Depth, Exchange, Failed, HttpError, Outcome, Refused, Role, Round, Usage};
use serde_json::{json, Map, Value};

/// The optional fields of one request.
#[derive(Clone, Copy)]
pub(super) struct Asked {
    pub(super) thinking: Depth,
    search: bool,
}

impl Default for Asked {
    fn default() -> Asked {
        Asked { thinking: Depth::MinimalLevel, search: false }
    }
}

impl Asked {
    pub(super) fn new(exchange: &Exchange, refused: &Refused) -> Asked {
        let least = || refused.thinking.get(&exchange.model).copied().unwrap_or(Depth::MinimalLevel);
        Asked {
            thinking: exchange.depth.unwrap_or_else(least),
            search: exchange.search && !refused.search.contains(&exchange.model),
        }
    }
}

pub(super) fn message(role: Role, text: String) -> Value {
    json!({"role":if role == Role::User { "user" } else { "model" }, "parts":[{"text":text}]})
}

/// Gemini 3 takes `thinkingLevel`, 2.5 takes `thinkingBudget`, and each rejects the
/// other's field; an alias like `gemini-flash-latest` does not say which.
fn thinking(depth: Depth) -> Option<Value> {
    match depth {
        Depth::MinimalLevel => Some(json!({"thinkingLevel":"minimal"})),
        Depth::ZeroBudget => Some(json!({"thinkingBudget":0})),
        Depth::LowLevel => Some(json!({"thinkingLevel":"low"})),
        Depth::MediumLevel => Some(json!({"thinkingLevel":"medium"})),
        _ => None,
    }
}

/// The next form after a refused one.
fn fallback(depth: Depth) -> Option<Depth> {
    match depth {
        Depth::MinimalLevel => Some(Depth::ZeroBudget),
        Depth::ModelDefault => None,
        _ => Some(Depth::ModelDefault),
    }
}

pub(super) fn body(exchange: &Exchange, asked: Asked) -> Value {
    let mut generation = Map::new();
    if let Some(temperature) = exchange.temperature {
        generation.insert("temperature".into(), json!(temperature));
    }
    if let Some(thinking) = thinking(asked.thinking) {
        generation.insert("thinkingConfig".into(), thinking);
    }
    let mut body = json!({"systemInstruction":{"parts":[{"text":exchange.system}]},
                          "contents":exchange.history, "generationConfig":generation});
    let (mut tools, mut config) = (Vec::new(), Map::new());
    if asked.search {
        // Declared in every round of the exchange: the history may hold its toolCall parts.
        tools.push(json!({"googleSearch":{}}));
        config.insert("includeServerSideToolInvocations".into(), json!(true));
    }
    if !exchange.tools.is_empty() {
        let functions: Vec<Value> = exchange.tools.iter()
            .map(|tool| json!({"name":tool.name, "description":tool.description, "parameters":tool.parameters}))
            .collect();
        tools.push(json!({"functionDeclarations":functions}));
        // The history holds function calls, so the declarations stay; NONE forbids new ones.
        // Beside a server-side tool the API accepts VALIDATED, not the default AUTO.
        if exchange.is_final || asked.search {
            config.insert("functionCallingConfig".into(), json!({"mode":if exchange.is_final { "NONE" } else { "VALIDATED" }}));
        }
    }
    if !tools.is_empty() {
        body["tools"] = Value::Array(tools);
    }
    if !config.is_empty() {
        body["toolConfig"] = Value::Object(config);
    }
    body
}

pub(super) fn result(call: Call) -> Value {
    let result = call.result.expect("every call has its result");
    let mut response = json!({"name":call.name, "response":{"result":result.text}});
    if let Some(id) = call.id {
        response["id"] = json!(id);
    }
    json!({"functionResponse":response})
}

/// What to log before the same request goes again without the refused field.
pub(super) fn refused(asked: Asked, model: &str, error: &HttpError, refused: &mut Refused, depth: &mut Option<Depth>) -> Result<String, Failed> {
    if error.status == 400 {
        if let Some(next) = fallback(asked.thinking).filter(|_| error.body.to_lowercase().contains("thinking")) {
            // Only the chain of the least thinking is remembered.
            if matches!(asked.thinking, Depth::MinimalLevel | Depth::ZeroBudget) {
                refused.thinking.insert(model.to_string(), next);
            }
            *depth = Some(next);
            return Ok(format!("HTTP 400 ({} not accepted)", asked.thinking.name()));
        }
        if asked.search {
            // The combination is a preview: a model that refuses it still answers without search.
            refused.search.insert(model.to_string());
            return Ok(format!("HTTP 400 (web search not accepted): {}", prefix(&error.body, 300)));
        }
    }
    Err(Failed::status(error.status, format!("Gemini HTTP {}: {}", error.status, prefix(&error.body, 400))))
}

#[derive(Default)]
pub(super) struct Reader {
    pub(super) asked: Asked,
    /// Every part with its `thoughtSignature`, as sent.
    parts: Vec<Value>,
    usage: Usage,
}

/// A field that may be absent or null, else must fit.
fn fits(object: &Value, key: &str, check: impl Fn(&Value) -> bool) -> bool {
    object.get(key).is_none_or(|value| value.is_null() || check(value))
}

fn each(value: &Value, check: impl Fn(&Value) -> bool) -> bool {
    value.as_array().is_some_and(|list| list.iter().all(check))
}

/// A chunk of another shape is left out whole, as it always was.
fn is_chunk(chunk: &Value) -> bool {
    let is_count = |value: &Value| whole(Some(value)).is_some();
    let is_part = |part: &Value| part.is_object() && fits(part, "text", Value::is_string);
    let is_content = |content: &Value| content.is_object() && fits(content, "parts", |parts| each(parts, is_part));
    let is_candidate = |candidate: &Value| candidate.is_object() && fits(candidate, "content", is_content);
    let is_modality = |entry: &Value| entry.is_object() && fits(entry, "modality", Value::is_string) && fits(entry, "tokenCount", is_count);
    let is_usage = |usage: &Value| {
        let counts = ["promptTokenCount", "candidatesTokenCount", "totalTokenCount", "cachedContentTokenCount", "thoughtsTokenCount"];
        usage.is_object() && counts.iter().all(|key| fits(usage, key, is_count))
            && fits(usage, "promptTokensDetails", |details| each(details, is_modality))
    };
    chunk.is_object() && fits(chunk, "candidates", |list| each(list, is_candidate)) && fits(chunk, "usageMetadata", is_usage)
}

impl Reader {
    pub(super) fn new(asked: Asked) -> Reader {
        Reader { asked, ..Reader::default() }
    }

    /// Text to pass on, "" for none.
    pub(super) fn chunk(&mut self, mut chunk: Value) -> String {
        if !is_chunk(&chunk) {
            return String::new();
        }
        self.meter(&chunk["usageMetadata"]);
        let Some(Value::Array(parts)) = chunk.pointer_mut("/candidates/0/content/parts").map(Value::take) else {
            return String::new();
        };
        let text = parts.iter().filter(|part| part["thought"] != json!(true)).filter_map(|part| part["text"].as_str()).collect();
        self.parts.extend(parts);
        text
    }

    /// The last chunk with counters wins. Hidden reasoning is billed as output but not
    /// part of `candidatesTokenCount`; audio is priced apart from text.
    fn meter(&mut self, usage: &Value) {
        let count = |key: &str| whole(usage.get(key));
        let audio = usage["promptTokensDetails"].as_array().into_iter().flatten()
            .filter(|entry| entry["modality"].as_str().is_some_and(|name| name.eq_ignore_ascii_case("audio")))
            .filter_map(|entry| whole(entry.get("tokenCount")))
            .sum::<i64>();
        let read = Usage {
            input: count("promptTokenCount"),
            output: count("candidatesTokenCount"),
            total: count("totalTokenCount"),
            cached: count("cachedContentTokenCount"),
            audio: (audio > 0).then_some(audio),
            thoughts: count("thoughtsTokenCount"),
        };
        if [read.input, read.output, read.total, read.cached, read.audio, read.thoughts].iter().any(Option::is_some) {
            self.usage = read;
        }
    }

    pub(super) fn finish(self) -> Round {
        let calls: Vec<Call> = self.parts.iter().filter_map(|part| part.get("functionCall")?.as_object()).map(|call| Call {
            name: call.get("name").and_then(Value::as_str).unwrap_or_default().to_string(),
            id: call.get("id").and_then(Value::as_str).map(str::to_string),
            arguments: Some(call.get("args").filter(|args| args.is_object()).cloned().unwrap_or_else(|| json!({}))),
            result: None,
        }).collect();
        let queries: Vec<String> = self.parts.iter()
            .filter_map(|part| part.get("toolCall"))
            .filter(|call| call["toolType"].as_str().is_some_and(|kind| kind.starts_with("GOOGLE_SEARCH")))
            .filter_map(|call| call["args"]["queries"].as_array()?.iter().map(|query| query.as_str().map(str::to_string)).collect::<Option<Vec<_>>>())
            .flatten()
            .collect();
        let mut attributes = Map::new();
        let asked = self.parts.iter().filter(|part| part.get("functionCall").is_some()).count();
        attributes.insert("tool_calls".into(), json!(asked.to_string()));
        attributes.insert("thinking".into(), json!(self.asked.thinking.name()));
        // Billed per query on top of tokens; not a token counter.
        if !queries.is_empty() {
            attributes.insert("web_search_queries".into(), json!(queries.len().to_string()));
        }
        self.usage.log(&mut attributes);
        let outcome = if calls.is_empty() { Outcome::Done } else { Outcome::Calls(calls) };
        Round { turn: self.parts, attributes, queries, outcome }
    }
}
