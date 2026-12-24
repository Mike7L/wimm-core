//! Replays invented model streams (`model_streams.json`) and compares every request, piece
//! of text, tool call, search query, log record and error with the frozen answers of the
//! Swift chats that did this before (`swift_model.json`, recorded at commit e80549d). No network.
//! `RustModelParityTests` in Swift replays the same file through the app's own loop.
//!
//! Three things were then corrected in the frozen answers, in seven exchanges:
//! - after a failed repeat, the request before it was logged as failed a second time;
//! - the parser's own mark `invalid_input` went back to the API with a paused turn;
//! - a whole number past 64 bits keeps the precision of a double, not all its digits.
use serde_json::{json, Map, Value};
use wimm_core::model::Models;

fn read(name: &str) -> Value {
    serde_json::from_slice(&std::fs::read(format!("{}/tests/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap()
}

/// 1.0 and 1 are one number in JSON, and Swift writes the second.
fn plain(value: Value) -> Value {
    match value {
        Value::Number(n) => match n.as_f64() {
            Some(f) if n.is_f64() && f.fract() == 0.0 && f.abs() < 9e15 => json!(f as i64),
            _ => Value::Number(n),
        },
        Value::Array(list) => Value::Array(list.into_iter().map(plain).collect()),
        Value::Object(object) => Value::Object(object.into_iter().map(|(key, inner)| (key, plain(inner))).collect()),
        other => other,
    }
}

fn parsed(text: &Value) -> Value {
    serde_json::from_str(text.as_str().unwrap()).unwrap()
}

struct Driver<'a> {
    case: &'a Value,
    models: Models,
    requests: Vec<Value>,
    log: Vec<Value>,
}

impl Driver<'_> {
    fn start(&self) -> Value {
        let case = self.case;
        let is_claude = case["provider"] == "claude";
        let depth = case["depth"].as_str().map(|depth| match (is_claude, depth) {
            (_, "default") => "modelDefault",
            (false, "minimal") => "minimalLevel",
            (false, "zero") => "zeroBudget",
            (false, "low") => "lowLevel",
            (false, "medium") => "mediumLevel",
            (_, other) => other,
        });
        let tools = case["tools"].as_array().unwrap().iter()
            .map(|tool| json!({"name":tool["name"], "description":tool["description"], "parameters":tool["parameters"]}))
            .collect::<Vec<_>>();
        let messages = case["messages"].as_array().unwrap().iter()
            .map(|message| json!({"role":message[0], "text":message[1]})).collect::<Vec<_>>();
        // `ModelSampling` stays in Swift.
        let takes_temperature = !case["model"].as_str().unwrap().starts_with("gemini-3");
        let request = json!({"provider":case["provider"], "model":case["model"], "system":case["system"], "messages":messages,
            "depth":depth, "temperature":if takes_temperature { case["temperature"].clone() } else { Value::Null },
            "tools":tools, "search":case["search"], "log_text":true});
        self.models.start(serde_json::from_value(request).unwrap()).unwrap()
    }

    fn feed(&self, exchange: &Value, more: Value) -> Value {
        let mut request = json!({"exchange":exchange, "private":false});
        request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        self.models.feed(serde_json::from_value(request).unwrap()).unwrap()
    }

    /// One exchange as `ModelExchange` in Swift runs it.
    fn run(&mut self) -> Value {
        let started = self.start();
        let exchange = started["exchange"].clone();
        let mut send = started["send"].clone();
        let (mut pieces, mut calls, mut queries) = (Vec::new(), Vec::new(), Vec::new());
        let mut run = Map::new();
        let replies = self.case["replies"].as_array().unwrap();
        let failed = 'exchange: loop {
            let number = self.requests.len();
            self.requests.push(parsed(&send["body"]));
            let has_tools = !self.case["tools"].as_array().unwrap().is_empty();
            let user = if has_tools { parsed(&send["log_user"]) } else { send["log_user"].clone() };
            self.log.push(json!({"request":number, "user":user}));
            let reply = &replies[number.min(replies.len() - 1)];
            let body = reply["body"].as_array().unwrap().iter().map(|line| line.as_str().unwrap()).collect::<Vec<_>>().join("\n");
            let lines = body.split('\n').map(|line| line.strip_suffix('\r').unwrap_or(line)).filter(|line| !line.is_empty());
            let mut next;
            if reply["status"] == 200 {
                let mut answer = String::new();
                for line in lines {
                    let read = self.feed(&exchange, json!({"line":line}));
                    if let Some(text) = read["text"].as_str() {
                        answer.push_str(text);
                        pieces.push(format!("{}{text}", if read["space"] == true { " " } else { "" }));
                    }
                    if read["failed"].is_object() {
                        let mut record = json!({"request":number, "error":read["failed"]["message"]});
                        if !answer.is_empty() {
                            record["response"] = json!(answer);
                        }
                        self.log.push(record);
                        break 'exchange Some(read["failed"].clone());
                    }
                }
                next = self.feed(&exchange, json!({"end":true}));
                let mut record = json!({"request":number, "response":answer, "attributes":next["log"]});
                if !answer.is_empty() {
                    record["has_first_text"] = json!(true);
                }
                self.log.push(record);
            } else {
                let text = lines.map(|line| format!("{line}\n")).collect::<String>();
                next = self.feed(&exchange, json!({"refused":{"status":reply["status"], "body":text}}));
                let error = if next["log_error"].is_string() { &next["log_error"] } else { &next["failed"]["message"] };
                self.log.push(json!({"request":number, "error":error}));
            }
            if next["queries"].is_array() {
                queries.push(next["queries"].clone());
            }
            if let Some(asked) = next["calls"].as_array() {
                let tools = self.case["tools"].as_array().unwrap();
                let results = asked.iter().map(|call| {
                    calls.push(json!({"name":call["name"], "arguments":parsed(&call["arguments"])}));
                    tools.iter().find(|tool| tool["name"] == call["name"]).unwrap()["result"].clone()
                }).collect::<Vec<_>>();
                next = self.feed(&exchange, json!({"results":results}));
            }
            if next["failed"].is_object() {
                break Some(next["failed"].clone());
            }
            if next["done"] == true {
                break None;
            }
            send = next["send"].clone();
        };
        self.models.close(exchange.as_u64().unwrap());
        if let Some(failed) = failed {
            let domain = match (failed["status"] == true, self.case["provider"] == "claude") {
                (true, _) => "LLMBadStatus",
                (false, true) => "ClaudeChatStream",
                (false, false) => "GeminiChatStream",
            };
            run.insert("error".into(), json!({"domain":domain, "code":failed["code"], "message":failed["message"]}));
        }
        run.insert("pieces".into(), json!(pieces));
        run.insert("calls".into(), json!(calls));
        run.insert("queries".into(), json!(queries));
        Value::Object(run)
    }
}

#[test]
fn every_exchange_goes_as_it_went_in_swift() {
    let (cases, mut swift) = (read("model_streams.json"), read("swift_model.json"));
    for case in cases["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let mut driver = Driver { case, models: Models::default(), requests: Vec::new(), log: Vec::new() };
        let runs = (0..case["runs"].as_u64().unwrap()).map(|_| driver.run()).collect::<Vec<_>>();
        let rust = plain(json!({"runs":runs, "requests":driver.requests, "log":driver.log}));
        let expected = plain(swift["cases"][name].take());
        for part in ["requests", "runs", "log"] {
            assert_eq!(rust[part], expected[part], "{name}: {part}");
        }
    }
}
