//! Whole exchanges as the app runs them, through the operations. The replies have the form of `tests/model_streams.json`:
//! `{status, body: [lines]}`, invented, and each script is played in the words of both providers.

use serde_json::{json, Map, Value};

use super::*;
use crate::alena::prompt::prompt;

const NOTE: &str = "Маяк мигает, Алёна, сколько стоит паром?";
const CURRENT: &str = "Wimm_2026-11-06_19-00-00_CCCCCCCC.txt";
const PROVIDERS: [&str; 2] = ["claude", "gemini"];
/// 2026-11-06T18:00:12Z.
const AS_OF: i64 = 1_794_160_812_000;

/// What a model sends in one reply.
enum Part {
    Say(&'static str),
    Call(&'static str, Value),
    Search(&'static str),
}
use Part::{Call, Say, Search};

fn reply(provider: &str, parts: &[Part]) -> Value {
    let mut events = Vec::new();
    if provider == "claude" {
        let is_call = parts.iter().any(|part| matches!(part, Call(..)));
        for (index, part) in parts.iter().enumerate() {
            let (block, delta) = match part {
                Say(text) => (json!({"type":"text", "text":""}), json!({"type":"text_delta", "text":text})),
                Call(name, input) => (json!({"type":"tool_use", "id":format!("t{index}"), "name":name, "input":{}}),
                                      json!({"type":"input_json_delta", "partial_json":input.to_string()})),
                Search(query) => (json!({"type":"server_tool_use", "id":format!("s{index}"), "name":"web_search", "input":{}}),
                                  json!({"type":"input_json_delta", "partial_json":json!({"query":query}).to_string()})),
            };
            events.push(json!({"type":"content_block_start", "index":index, "content_block":block}));
            events.push(json!({"type":"content_block_delta", "index":index, "delta":delta}));
            events.push(json!({"type":"content_block_stop", "index":index}));
        }
        let reason = if is_call { "tool_use" } else { "end_turn" };
        events.push(json!({"type":"message_delta", "delta":{"stop_reason":reason}, "usage":{"output_tokens":9}}));
    } else {
        for part in parts {
            let part = match part {
                Say(text) => json!({"text":text}),
                Call(name, args) => json!({"functionCall":{"name":name, "args":args}}),
                Search(query) => json!({"toolCall":{"toolType":"GOOGLE_SEARCH_WEB", "args":{"queries":[query]}, "id":"s"}}),
            };
            events.push(json!({"candidates":[{"content":{"role":"model", "parts":[part]}, "index":0}]}));
        }
        events.push(json!({"candidates":[{"content":{"role":"model", "parts":[{"text":""}]}, "index":0, "finishReason":"STOP"}]}));
    }
    json!({"status":200, "body":events.iter().map(|event| format!("data: {event}")).collect::<Vec<_>>()})
}

struct App {
    dir: tempfile::TempDir,
    store: Store,
    library: Mutex<StudioLibrary>,
    models: Models,
    alena: Alena,
}

impl App {
    fn new() -> App {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        std::fs::write(store.recordings_dir().join("Wimm_2026-11-05_12-00-00_AAAAAAAA.txt"), "Паром до острова Белого уходит в девять").unwrap();
        std::fs::write(store.recordings_dir().join(CURRENT), NOTE).unwrap();
        App { library: Mutex::new(StudioLibrary::new(store.clone())), dir, store, models: Models::default(), alena: Alena::default() }
    }

    fn around(&self) -> Around<'_> {
        Around { store: &self.store, library: &self.library, models: &self.models }
    }

    fn call(&self, op: &str, request: Value) -> Result<Value, Fault> {
        let mut request: Map<String, Value> = request.as_object().unwrap().clone();
        let has_private = !["alena_hear", "alena_offer", "alena_close", "alena_talk_close", "alena_replies", "notes_evict"].contains(&op);
        if has_private {
            request.entry("private").or_insert(json!(false));
        }
        self.alena.answer(&self.around(), op, request)
    }

    fn ok(&self, op: &str, request: Value) -> Value {
        self.call(op, request).unwrap_or_else(|fault| panic!("{op}: {fault:?}"))
    }

    fn feed(&self, exchange: &Value, more: Value) -> Result<Value, Fault> {
        let request = with(json!({"exchange":exchange, "private":false}), more);
        Ok(self.alena.feed(&self.models, serde_json::from_value(request).unwrap(), Utc::now())?)
    }

    fn open(&self, more: Value) -> Value {
        let request = json!({"surface":"studio", "document":{"text":"# Дом\n\nЛодка в порту. **[D1]**"}, "exclude":CURRENT, "source_date":AS_OF - 12_000,
                             "as_of":AS_OF, "zone":"Europe/Berlin", "actions":Action::ALL.map(Action::name), "search":true});
        self.ok("alena_open", with(request, more))["reader"].clone()
    }

    fn phone(&self) -> Value {
        self.open(json!({"surface":"phone", "actions":[], "exclude":null, "source_date":null}))
    }

    fn ask(&self, provider: &str, reader: &Value, more: Value) -> Value {
        self.ok("alena_ask", with(question(provider, reader), more))
    }

    /// Feeds one reply. The answer to its end, with all that is to be said as `said`.
    fn play(&self, exchange: &Value, reply: Value) -> Value {
        let mut said = Vec::new();
        let mut hear = |answer: &Value| said.extend(answer["say"].as_array().cloned().unwrap_or_default());
        for line in reply["body"].as_array().unwrap() {
            let answer = self.feed(exchange, json!({"line":line})).unwrap();
            assert!(answer.get("calls").is_none() && answer.get("done").is_none());
            hear(&answer);
        }
        let mut end = self.feed(exchange, json!({"end":true})).unwrap();
        hear(&end);
        end["said"] = json!(said);
        end
    }

    fn saved(&self) -> usize {
        std::fs::read_dir(self.dir.path().join("Conversation/vik")).map_or(0, |files| files.count())
    }
}

fn with(mut request: Value, more: Value) -> Value {
    request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    request
}

fn question(provider: &str, reader: &Value) -> Value {
    let model = if provider == "claude" { "claude-opus-5-6" } else { "gemini-3.1-flash-lite" };
    json!({"reader":reader, "query":"сколько стоит паром?", "input":"note", "note":NOTE, "provider":provider, "model":model, "log_text":false})
}

fn body(send: &Value) -> Value {
    serde_json::from_str(send["send"]["body"].as_str().unwrap_or_else(|| panic!("nothing to send: {send}"))).unwrap()
}

/// The system prompt, the names of the tools that run here and in the app, and the texts of the last message.
fn parts(provider: &str, send: &Value) -> (String, Vec<String>, Vec<String>) {
    let body = body(send);
    let texts = |value: &Value| {
        let mut texts = Vec::new();
        strings(value, &mut texts);
        texts
    };
    let named = |list: &Value| list.as_array().into_iter().flatten().filter_map(|tool| tool["name"].as_str()).map(str::to_string).collect::<Vec<_>>();
    if provider == "claude" {
        let mut tools = named(&body["tools"]);
        tools.retain(|name| name != "web_search");
        let system = texts(&body["system"]).into_iter().find(|text| text.starts_with("# Роль")).unwrap();
        (system, tools, texts(body["messages"].as_array().unwrap().last().unwrap()))
    } else {
        let tools = body["tools"].as_array().into_iter().flatten().flat_map(|tool| named(&tool["functionDeclarations"])).collect();
        let system = texts(&body["systemInstruction"]).into_iter().chain(texts(&body["system_instruction"])).find(|text| text.starts_with("# Роль")).unwrap();
        (system, tools, texts(body["contents"].as_array().unwrap().last().unwrap()))
    }
}

fn strings(value: &Value, found: &mut Vec<String>) {
    match value {
        Value::String(text) => found.push(text.clone()),
        Value::Array(list) => list.iter().for_each(|item| strings(item, found)),
        Value::Object(fields) => fields.values().for_each(|item| strings(item, found)),
        _ => {}
    }
}

fn message(provider: &str, send: &Value) -> String {
    parts(provider, send).2.into_iter().find(|text| text.starts_with("<now>")).unwrap()
}

fn search() -> Part {
    Call("search_notes", json!({"query":"паром"}))
}

const READS: [&str; 10] = ["previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline", "document_find",
                           "document_section", "document_blocks", "open_items"];

#[test]
fn reads_and_actions_of_one_round_go_back_in_the_order_of_the_calls() {
    for provider in PROVIDERS {
        let app = App::new();
        let reader = app.open(json!({}));
        let asked = app.ask(provider, &reader, json!({}));
        let exchange = &asked["exchange"];
        let (system, tools, _) = parts(provider, &asked);
        assert_eq!(system, prompt(Surface::Studio));
        let mut declared: Vec<&str> = tools.iter().map(String::as_str).collect();
        assert_eq!(declared.split_off(READS.len()), Action::ALL.map(Action::name));
        declared.sort_unstable();
        let mut reads = READS;
        reads.sort_unstable();
        assert_eq!(declared, reads, "without a queue there are no questions of the secretary");
        let text = message(provider, &asked);
        assert!(text.contains(&format!("\n{NOTE}\n</current_note>")) && text.ends_with("<question>\nсколько стоит паром?\n</question>"), "{text}");
        assert!(text.contains("(Europe/Berlin); ISO ") && text.contains("open_items:\n{\"items\":[{\"id\":\"b1\""), "{text}");
        assert!(asked["context_bytes"].as_u64().unwrap() > 100);

        let draft = json!({"task":"почини маяк"});
        let ended = app.play(exchange, reply(provider, &[
            Search("цена парома до острова"), Say("Сейчас посмотрю. Секунду"), Call("open_code_draft", draft.clone()), search(), Call("finish_recording", json!({}))]));
        assert_eq!(ended["said"], json!(["Сейчас посмотрю."]));
        assert_eq!(ended["queries"], json!(["цена парома до острова"]));
        let calls: Vec<(&str, bool)> = ended["calls"].as_array().unwrap().iter()
            .map(|call| (call["name"].as_str().unwrap(), call["action"].as_bool().unwrap())).collect();
        assert_eq!(calls, [("open_code_draft", true), ("search_notes", false), ("finish_recording", true)]);
        assert!(ended.get("done").is_none() && ended.get("send").is_none());

        for wrong in [json!([]), json!(["one"]), json!(["one", "two", "three"])] {
            assert_eq!(app.call("alena_tools", json!({"exchange":exchange, "results":wrong})), Err(Fault::Invalid));
        }
        assert_eq!(app.feed(exchange, json!({"results":["", "", ""]})), Err(Fault::Invalid), "her reads run in `alena_tools` only");
        let next = app.ok("alena_tools", json!({"exchange":exchange, "results":["Открыла черновик.", "done: closed"]}));
        assert_eq!((next["ran"].as_array().unwrap().len(), &next["ran"][0]["name"]), (1, &json!("search_notes")));
        let returned = parts(provider, &next).2;
        let place = |part: &str| returned.iter().position(|text| text.contains(part)).unwrap_or_else(|| panic!("{part}: {returned:?}"));
        assert!(place("Открыла черновик.") < place("острова Белого") && place("острова Белого") < place("done: closed"));
        assert_eq!(app.call("alena_tools", json!({"exchange":exchange, "results":[]})), Err(Fault::Invalid), "nothing waits now");

        let save = json!({"reader":reader, "exchange":exchange, "request":"сколько стоит паром?", "answer":"Десять евро [b1].", "source":"Recordings/a.txt"});
        assert_eq!(app.call("alena_save", save.clone()), Err(Fault::Invalid), "half an answer is not saved");
        let done = app.play(exchange, reply(provider, &[Say("Десять евро [b1]. Взять"), Say(" билет?")]));
        assert_eq!((&done["done"], &done["asks"], &done["said"]), (&json!(true), &json!(true), &json!(["Секунду Десять евро.", "Взять билет?"])));

        app.alena.end(exchange.as_u64().unwrap());
        app.models.close(exchange.as_u64().unwrap());
        let saved = app.ok("alena_save", save);
        let file = std::fs::read_to_string(saved["file"].as_str().unwrap()).unwrap();
        let headings: Vec<&str> = file.lines().filter_map(|line| line.strip_prefix("### ")).map(|line| line.split(' ').next().unwrap()).collect();
        assert_eq!(headings[headings.len() - 4..], ["search_notes", "web_search", "open_code_draft", "finish_recording"], "all reads come first");
        assert!(file.contains(&format!("### open_code_draft {draft}\n\nОткрыла черновик.\n\n### finish_recording {{}}\n\ndone: closed")), "{file}");
        assert!(file.contains("### web_search\n\n- цена парома до острова\n"));
        // «острова» stands in the note that was read and not in the question.
        assert_eq!(saved["audit"], json!({"queries":1, "suspect":1, "strong":0}));
        assert_eq!(app.saved(), 1);

        app.ok("alena_close", json!({"reader":reader}));
        assert_eq!(app.call("alena_read", json!({"reader":reader, "name":"open_items", "arguments":"{}"})), Err(Fault::NotOpen));
    }
}

#[test]
fn a_round_of_reads_alone_needs_no_results_of_the_app() {
    for provider in PROVIDERS {
        let app = App::new();
        let reader = app.open(json!({"search":false}));
        let asked = app.ask(provider, &reader, json!({"input":"typed", "note":null}));
        assert!(message(provider, &asked).contains("<typed>") && !body(&asked).to_string().contains("web_search_"));
        let ended = app.play(&asked["exchange"], reply(provider, &[search(), Call("read_note", json!({"id":"нет"}))]));
        assert_eq!(ended["calls"].as_array().unwrap().iter().filter(|call| call["action"] == true).count(), 0);
        let next = app.ok("alena_tools", json!({"exchange":asked["exchange"], "results":[]}));
        let ran: Vec<(&str, bool)> = next["ran"].as_array().unwrap().iter()
            .map(|read| (read["name"].as_str().unwrap(), read["bytes"].as_u64().unwrap() > 0 && read["ms"].is_u64())).collect();
        assert_eq!(ran, [("search_notes", true), ("read_note", true)]);
        assert_eq!(body(&next)["tools"], body(&asked)["tools"], "what the provider keeps cached stays the same in every round");
        assert!(parts(provider, &next).2.iter().any(|text| text.starts_with("not_found: ")), "a refusal is an answer");
        assert_eq!(app.play(&asked["exchange"], reply(provider, &[Say("Не нашла.")]))["said"], json!(["Не нашла."]));
    }
}

#[test]
fn the_rounds_and_the_calls_have_a_limit() {
    for provider in PROVIDERS {
        let app = App::new();
        let mut next = app.ask(provider, &app.open(json!({})), json!({}));
        let exchange = next["exchange"].clone();
        for round in 1..8 {
            let ended = app.play(&exchange, reply(provider, &[search()]));
            assert!(ended["calls"].is_array(), "round {round}: {ended}");
            next = app.ok("alena_tools", json!({"exchange":exchange, "results":[]}));
        }
        let ended = app.play(&exchange, reply(provider, &[search()]));
        assert_eq!(ended["failed"]["message"], "Достигнут предел чтения контекста. Уточни вопрос.");
        assert_eq!(app.call("alena_tools", json!({"exchange":exchange, "results":[]})), Err(Fault::Invalid));

        let asked = app.ask(provider, &app.open(json!({})), json!({}));
        let many: Vec<Part> = (0..18).map(|_| search()).collect();
        let ended = app.play(&asked["exchange"], reply(provider, &many));
        assert_eq!(ended["calls"].as_array().unwrap().len(), 16);
        let next = app.ok("alena_tools", json!({"exchange":asked["exchange"], "results":[]}));
        assert_eq!(next["ran"].as_array().unwrap().len(), 16);
        let limited = parts(provider, &next).2.iter().filter(|text| text.contains("limit")).count();
        assert_eq!(limited, 2, "every call gets a result");
        let ended = app.play(&asked["exchange"], reply(provider, &[search()]));
        assert!(ended["failed"].is_object(), "after the last read she may only answer");
    }
}

#[test]
fn a_refused_search_goes_on_without_it() {
    for (provider, error) in [("claude", "Web search is not enabled for this organization"), ("gemini", "Tool combination is not supported")] {
        let app = App::new();
        let reader = app.open(json!({}));
        let asked = app.ask(provider, &reader, json!({}));
        let text = json!({"type":"error", "error":{"type":"invalid_request_error", "code":400, "message":error}}).to_string();
        let again = app.feed(&asked["exchange"], json!({"refused":{"status":400, "body":text}})).unwrap();
        assert!(again["log_error"].is_string());
        assert_eq!((message(provider, &again), parts(provider, &again).1), (message(provider, &asked), parts(provider, &asked).1));
        assert_ne!(body(&again)["tools"], body(&asked)["tools"]);
        assert_eq!(app.play(&asked["exchange"], reply(provider, &[Say("Не знаю.")]))["done"], true);
        let saved = app.ok("alena_save", json!({"reader":reader, "exchange":asked["exchange"], "request":"сколько?", "answer":"Не знаю.", "source":"a.txt"}));
        assert!(saved["file"].is_string() && saved.get("audit").is_none(), "nothing was searched");
    }
}

#[test]
fn private_mode_between_the_rounds_reads_nothing_and_sends_nothing() {
    for provider in PROVIDERS {
        let app = App::new();
        let reader = app.open(json!({}));
        for private in [json!(true), Value::Null] {
            for (op, request) in [("alena_ask", question(provider, &reader)), ("alena_preload", json!({"reader":reader, "require_notes":false})),
                                  ("alena_read", json!({"reader":reader, "name":"open_items", "arguments":"{}"})), ("alena_talk", json!({})),
                                  ("alena_leaks", json!({"all":true}))] {
                assert_eq!(app.call(op, with(request, json!({"private":private}))), Err(Fault::PrivateMode), "{op}");
            }
        }
        let asked = app.ask(provider, &reader, json!({}));
        let exchange = &asked["exchange"];
        assert!(app.play(exchange, reply(provider, &[search()]))["calls"].is_array(), "what was paid for is read to its end");
        let held = app.alena.exchange(exchange.as_u64().unwrap()).unwrap();
        let before = held.reader.transcript();
        assert_eq!(app.call("alena_tools", json!({"private":true, "exchange":exchange, "results":[]})), Err(Fault::PrivateMode));
        assert_eq!(held.reader.transcript(), before);

        let asked = app.ask(provider, &reader, json!({}));
        let refused = app.feed(&asked["exchange"], json!({"private":true, "refused":{"status":400, "body":"web_search tool effort thinking"}})).unwrap();
        assert!(refused["private"] == true && refused.get("send").is_none(), "{refused}");
    }
}

#[test]
fn a_reader_closed_during_a_read_drops_what_was_read() {
    let app = App::new();
    let reader = app.open(json!({}));
    let asked = app.ask("claude", &reader, json!({}));
    let number = asked["exchange"].as_u64().unwrap();
    app.play(&asked["exchange"], reply("claude", &[search()]));
    let exchange = app.alena.exchange(number).unwrap();
    std::thread::scope(|scope| {
        let said = lock(&exchange.said);
        let late = scope.spawn(|| app.call("alena_tools", json!({"exchange":number, "results":[]})));
        // It holds the exchange now and waits for `said`.
        while Arc::strong_count(&exchange) < 3 {
            std::thread::yield_now();
        }
        app.ok("alena_close", json!({"reader":reader}));
        drop(said);
        assert_eq!(late.join().unwrap(), Err(Fault::UnknownExchange));
    });
    assert_eq!(app.feed(&asked["exchange"], json!({"end":true})), Err(Fault::UnknownExchange), "the model's side is closed too");

    let reader = app.open(json!({}));
    let reading = app.alena.reading(reader.as_u64().unwrap()).unwrap();
    std::thread::scope(|scope| {
        let notes = lock(&app.library);
        let late = scope.spawn(|| app.call("alena_preload", json!({"reader":reader, "require_notes":true})));
        while reading.early.try_lock().is_ok() {
            std::thread::yield_now();
        }
        app.ok("alena_close", json!({"reader":reader}));
        drop(notes);
        assert_eq!(late.join().unwrap(), Err(Fault::NotOpen));
    });
}

#[test]
fn an_exchange_stopped_by_the_app_is_not_saved() {
    let app = App::new();
    let reader = app.open(json!({}));
    let asked = app.ask("claude", &reader, json!({}));
    app.play(&asked["exchange"], reply("claude", &[search()]));
    let number = asked["exchange"].as_u64().unwrap();
    app.alena.end(number);
    app.models.close(number);
    assert_eq!(app.call("alena_tools", json!({"exchange":number, "results":[]})), Err(Fault::UnknownExchange));
    let save = json!({"reader":reader, "exchange":number, "request":"?", "answer":"!", "source":"a.txt"});
    assert_eq!((app.call("alena_save", save), app.saved()), (Err(Fault::UnknownExchange), 0));
}

#[test]
fn the_phone_acts_and_saves_nothing_and_remembers_its_talk() {
    for provider in PROVIDERS {
        let app = App::new();
        let open = json!({"surface":"phone", "document":{"text":""}, "as_of":AS_OF, "zone":"UTC", "search":true, "actions":["finish_recording"]});
        assert_eq!(app.call("alena_open", open), Err(Fault::Invalid));
        let talk = app.ok("alena_talk", json!({}))["talk"].clone();
        let live = |query: &str| json!({"input":"live", "note":null, "talk":talk, "query":query});

        let reader = app.phone();
        let asked = app.ask(provider, &reader, live("Алёна, когда паром?"));
        let (system, tools, _) = parts(provider, &asked);
        assert_eq!((system, tools.len()), (prompt(Surface::Phone), READS.len()));
        let text = message(provider, &asked);
        assert!(text.contains("\n\n<live>\n") && text.ends_with("<question>\nкогда паром?\n</question>") && !text.contains("<recent_exchanges>"), "{text}");
        let ended = app.play(&asked["exchange"], reply(provider, &[Search("Паром до острова Белого"), Call("finish_recording", json!({})), search()]));
        assert_eq!(ended["calls"].as_array().unwrap().len(), 1, "an action is no tool of the phone");
        app.ok("alena_tools", json!({"exchange":asked["exchange"], "results":[]}));
        let done = app.play(&asked["exchange"], reply(provider, &[Say("**В девять** [b1]. Хорошо.")]));
        assert_eq!(done["said"], json!(["В девять.", "Хорошо."]));
        assert_eq!(done["audit"], json!({"queries":1, "suspect":1, "strong":1}), "the user said only «паром»");
        let save = json!({"reader":reader, "exchange":asked["exchange"], "request":"?", "answer":"!"});
        assert!(app.ok("alena_save", save)["refused"].is_string());
        app.ok("alena_close", json!({"reader":reader}));

        let asked = app.ask(provider, &app.phone(), with(live("а завтра?"), json!({"interrupted":"В девять"})));
        let text = message(provider, &asked);
        assert!(text.contains("он: «когда паром?» ты: «**В девять** [b1]. Хорошо.»\n</recent_exchanges>\n\n<question>\n[Пользователь остановил"), "{text}");
        assert!(text.ends_with("Он услышал только: «В девять». Остальное до него не дошло.]\n\nа завтра?\n</question>"), "{text}");
        app.play(&asked["exchange"], reply(provider, &[Say("Тоже.")]));
        for number in ["раз", "два", "три", "четыре"] {
            let asked = app.ask(provider, &app.phone(), live(number));
            app.play(&asked["exchange"], reply(provider, &[Say("Да.")]));
        }
        let text = message(provider, &app.ask(provider, &app.phone(), live("пять")));
        assert_eq!(text.matches(" он: «").count(), 5);
        assert!(!text.contains("когда паром?") && text.contains("а завтра?»"));

        app.ok("alena_talk_close", json!({"talk":talk}));
        assert_eq!(app.call("alena_ask", with(question(provider, &app.phone()), live("шесть"))), Err(Fault::NotOpen));
        assert_eq!(app.saved(), 0);
    }
}

#[test]
fn a_check_in_is_heard_whole_and_may_be_silent() {
    for provider in PROVIDERS {
        let app = App::new();
        let reader = app.open(json!({}));
        let quiet = json!({"input":"check_in", "note":null, "query":"", "quiet":360_000, "work":{"task":"разобрать лодку", "started":AS_OF - 1_200_000}});
        let asked = app.ask(provider, &reader, quiet.clone());
        assert_eq!((&asked["request"], parts(provider, &asked).1.len()), (&json!("Тишина 6 мин."), READS.len()), "nobody asked for an action");
        let text = message(provider, &asked);
        assert!(text.contains("Дело: разобрать лодку\n") && text.contains("<check_in>") && !text.contains("<question>"), "{text}");
        let ended = app.play(&asked["exchange"], reply(provider, &[Say("Тиши"), Say("на.")]));
        assert_eq!((&ended["silent"], &ended["said"]), (&json!(true), &json!([])));
        let save = |exchange: &Value| json!({"reader":reader, "exchange":exchange, "request":"", "answer":"Дно готово?"});
        assert_eq!(app.call("alena_save", save(&asked["exchange"])), Err(Fault::Invalid));

        let asked = app.ask(provider, &reader, quiet);
        for line in reply(provider, &[Say("Дно готово. Что дальше?")])["body"].as_array().unwrap() {
            assert!(app.feed(&asked["exchange"], json!({"line":line})).unwrap().get("say").is_none());
        }
        let done = app.feed(&asked["exchange"], json!({"end":true})).unwrap();
        assert_eq!((&done["say"], done.get("asks")), (&json!(["Дно готово.", "Что дальше?"]), None));
        let file = app.ok("alena_save", save(&asked["exchange"]))["file"].as_str().unwrap().to_string();
        let file = std::fs::read_to_string(file).unwrap();
        assert!(file.contains("Источник: работа вместе\n\n**Запрос:** Тишина 6 мин.\n") && file.contains("(нет: Алёна заговорила сама после тишины)"), "{file}");
    }
}

#[test]
fn an_empty_reply_is_a_failure() {
    for provider in PROVIDERS {
        let app = App::new();
        let asked = app.ask(provider, &app.open(json!({})), json!({}));
        let ended = app.play(&asked["exchange"], reply(provider, &[Say(" \n")]));
        assert_eq!((ended.get("done"), &ended["failed"]["message"], &ended["said"]), (None, &json!("Модель вернула пустой ответ"), &json!([])));
    }
}

#[test]
fn a_question_that_does_not_fit_is_refused_before_anything_is_read() {
    let app = App::new();
    let reader = app.open(json!({}));
    let ask = |more: Value| app.call("alena_ask", with(question("claude", &reader), more));
    let long = "a".repeat(LONGEST + 1);
    assert_eq!(ask(json!({"query":long, "input":"typed", "note":null})).unwrap(), json!({"refused":"Вопрос слишком длинный для одного запроса."}));
    assert!(ask(json!({"query":long, "note":long})).unwrap()["refused"].as_str().unwrap().starts_with("Заметка слишком длинная"));
    let wrong = [json!({"note":null}), json!({"input":"typed"}), json!({"input":"live", "note":null}), json!({"input":"check_in", "note":null}),
                 json!({"talk":1}), json!({"more":1}), json!({"model":null})];
    for wrong in wrong {
        assert_eq!(ask(wrong.clone()), Err(Fault::Invalid), "{wrong}");
    }
    assert!(lock(&app.alena.reading(reader.as_u64().unwrap()).unwrap().reader).is_none());
    assert_eq!(ask(json!({"reader":77})), Err(Fault::NotOpen));
}

#[test]
fn a_read_made_ahead_never_hands_on_a_failure() {
    let app = App::new();
    let recordings = app.store.recordings_dir();
    let aside = app.dir.path().join("aside");
    std::fs::rename(&recordings, &aside).unwrap();
    let reader = app.open(json!({}));
    let preload = |requires: bool| app.call("alena_preload", json!({"reader":reader, "require_notes":requires}));
    assert_eq!(preload(true), Err(Fault::LibraryMissing));
    std::fs::rename(&aside, &recordings).unwrap();
    let text = preload(true).unwrap()["text"].as_str().unwrap().to_string();
    assert!(text.starts_with("document_outline:\n") && !text.contains("cannot be read"), "{text}");
    std::fs::write(recordings.join("Wimm_2026-11-06_18-59-00_BBBBBBBB.txt"), "Новая запись").unwrap();
    assert_eq!(preload(false).unwrap()["text"], text, "read once for one question");
    assert!(message("claude", &app.ask("claude", &reader, json!({}))).contains(&text));
}

#[test]
fn a_fixed_phrase_is_saved_without_a_model() {
    let app = App::new();
    let save = |more: Value| with(json!({"reader":app.open(json!({})), "request":"запусти секретаря", "answer":"Запускаю секретаря."}), more);
    let typed = app.ok("alena_save", save(json!({})));
    assert!(std::fs::read_to_string(typed["file"].as_str().unwrap()).unwrap().contains("Источник: текст\n"));
    let spoken = app.ok("alena_save", save(json!({"note":NOTE, "source":"Recordings/a.txt"})));
    assert!(std::fs::read_to_string(spoken["file"].as_str().unwrap()).unwrap().contains(&format!("Источник: Recordings/a.txt\n\n**Запрос:** запусти секретаря\n")));
    assert_eq!(app.call("alena_save", save(json!({"note":NOTE}))), Err(Fault::Invalid), "a note has a path");
    let day = Local::now().format("%Y-%m-%d").to_string();
    let replies = app.ok("alena_replies", json!({"day":day}));
    assert_eq!(replies["replies"].as_array().unwrap().iter().filter(|reply| reply["typed"] == true).count(), 1);
    assert_eq!(replies["replies"].as_array().unwrap().len(), 2);
}

#[test]
fn what_is_heard_is_answered_by_its_question() {
    let app = App::new();
    let hear = |ask: &str, text: &str, more: Value| app.ok("alena_hear", with(json!({"surface":"phone", "ask":ask, "text":text}), more));
    assert_eq!(hear("extract", "Маяк. Алёна, когда паром?", json!({})), json!({"request":"когда паром?"}));
    assert_eq!(hear("extract", "Маяк.", json!({})), json!({"request":null}));
    assert_eq!(hear("typed", "Алёна, когда паром?", json!({})), json!({"text":"когда паром?"}));
    assert_eq!(hear("over", "Когда паром? Приём.", json!({})), json!({"is":true, "text":"Когда паром?"}));
    assert_eq!(hear("stop", "Стоп", json!({})), json!({"is":true}));
    assert_eq!(hear("barge_in", "паром уходит", json!({"reply":"Паром уходит в девять"})), json!({"is":false, "own":"паром уходит", "words":2}));
    assert_eq!(hear("heard", "Паром уходит", json!({"utf16_offset":5})), json!({"text":"Паром"}));
    assert_eq!(hear("spoken", "**Да** [b1].", json!({})), json!({"text":"Да."}));
    assert_eq!(hear("without_citations", "**Да** [b1].", json!({})), json!({"text":"**Да**."}));
    assert_eq!(hear("command", "запусти секретаря", json!({})), json!({"command":{"kind":"secretary_run", "say":"Запускаю секретаря."}}));
    assert_eq!(hear("command", "когда паром?", json!({})), json!({"command":null}));
    assert_eq!(app.call("alena_hear", json!({"surface":"phone", "ask":"heard", "text":"Да"})), Err(Fault::Invalid));
    assert_eq!(app.ok("alena_offer", json!({"pending":0, "bytes":10, "packet_bytes":5}))["offer"], true);
    assert_eq!(app.ok("notes_evict", json!({})), json!({}));
    assert_eq!(app.call("alena_sing", json!({})), Err(Fault::UnknownOp));
}

#[test]
fn notes_that_can_be_listed_again_are_read_in_the_same_exchange() {
    for provider in PROVIDERS {
        let app = App::new();
        let recordings = app.store.recordings_dir();
        let aside = app.dir.path().join("aside");
        std::fs::rename(&recordings, &aside).unwrap();
        let asked = app.ask(provider, &app.open(json!({})), json!({}));
        assert_eq!(asked["notes"], json!({"unread":"library_missing"}));
        assert!(message(provider, &asked).contains("cannot be read right now (library_missing)"));
        std::fs::rename(&aside, &recordings).unwrap();
        app.play(&asked["exchange"], reply(provider, &[search()]));
        let next = app.ok("alena_tools", json!({"exchange":asked["exchange"], "results":[]}));
        assert!(parts(provider, &next).2.iter().any(|text| text.contains("острова Белого")), "{next}");
        // Notes that were listed stay as they are.
        std::fs::rename(&recordings, &aside).unwrap();
        app.play(&asked["exchange"], reply(provider, &[search()]));
        let next = app.ok("alena_tools", json!({"exchange":asked["exchange"], "results":[]}));
        assert!(!parts(provider, &next).2.iter().any(|text| text.contains("cannot be read")), "{next}");
    }
}

#[test]
fn the_app_can_log_a_question_as_it_logs_every_request() {
    let app = App::new();
    let ask = |log_text: bool| app.ask("claude", &app.open(json!({})), json!({"log_text":log_text}));
    let logged = ask(true);
    assert_eq!(logged["log_system"], prompt(Surface::Studio));
    assert!(logged["send"]["log_user"].as_str().unwrap().contains(NOTE));
    let quiet = ask(false);
    assert!(quiet.get("log_system").is_none() && quiet["send"].get("log_user").is_none());
    assert_eq!((&quiet["notes"]["count"], &quiet["notes"]["failed"]), (&json!(1), &json!(0)));
}

#[test]
fn a_fixed_answer_is_cut_and_a_typed_command_may_begin_with_her_name() {
    let app = App::new();
    let hear = |more: Value| app.ok("alena_hear", with(json!({"surface":"studio"}), more));
    let cut = hear(json!({"ask":"sentences", "text":"Подготовила задачу [b1]. Папка: маяк. Запустить?"}));
    assert_eq!(cut, json!({"say":["Подготовила задачу.", "Папка: маяк.", "Запустить?"], "asks":true}));
    assert_eq!(hear(json!({"ask":"sentences", "text":"Готово."})), json!({"say":["Готово."], "asks":false}));
    let command = |typed: bool| hear(json!({"ask":"command", "text":"Алёна, запусти секретаря", "typed":typed}))["command"]["kind"].clone();
    assert_eq!((command(true), command(false)), (json!("secretary_run"), Value::Null));
}

#[test]
fn odd_arguments_and_dates_are_answered() {
    let app = App::new();
    let family = "👩‍👩‍👧".repeat(300);
    std::fs::write(app.store.recordings_dir().join("Wimm_2026-11-05_13-00-00_BBBBBBBB.txt"), &family).unwrap();
    let arguments = [
        "", "[]", "{", "null", r#"{"offset":-1}"#, r#"{"offset":9223372036854775807,"id":"b1","query":"паром","ids":["b1"]}"#, r#"{"offset":1e300,"id":""}"#,
        r#"{"offset":299,"id":"BBBBBBBB","query":"👩","ids":["é"]}"#, r#"{"since":"2026-11-05T10:00:00.é","query":"\u0000"}"#,
        r#"{"since":"9999-12-31","until":"0001-01-01T00:00:00+23:59"}"#, r#"{"since":"0000-01-01","until":"9999-12-31T24:59:59"}"#,
        r#"{"ids":[1],"queries":[2],"id":3,"query":4}"#,
    ];
    for document in ["", "# 🇩🇪", "\u{FEFF}\r\n\r\n", &format!("# {family}\n\n**[D1]** {family}")] {
        let reader = app.open(json!({"document":{"text":document}, "queue":{"text":document}}));
        for tool in ["previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline", "document_find",
                     "document_section", "document_blocks", "open_items", "secretary_questions", "нет"] {
            for arguments in arguments {
                let read = app.ok("alena_read", json!({"reader":reader, "name":tool, "arguments":arguments}));
                assert!(!read["text"].as_str().unwrap().is_empty(), "{tool} {arguments}");
            }
        }
    }
    for date in [i64::MIN, -8_334_601_228_800_000, 8_210_266_876_799_999, i64::MAX] {
        let open = json!({"surface":"studio", "document":{"text":""}, "as_of":date, "zone":"UTC", "search":false});
        assert_eq!(app.call("alena_open", open), Err(Fault::Invalid));
    }
}
