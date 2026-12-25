//! The parts whose results Swift recorded in `tests/swift_conversation_parts.json`, and the traffic with the caller.
use super::*;
use crate::model::Usage;
use chrono::Utc;

fn recorded(part: &str) -> Value {
    let text = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/swift_conversation_parts.json")).unwrap();
    serde_json::from_str::<Value>(&text).unwrap()[part].take()
}

fn rows(part: &Value) -> impl Iterator<Item = &Value> {
    part.as_array().unwrap().iter()
}

#[test]
fn packets_as_text_match_swift() {
    for row in rows(&recorded("texts")) {
        let input = row["input"].as_str().unwrap();
        let text = if row["kind"] == "packet" { packet_text::render(input) } else { packet_text::render_continuation(input) };
        // Swift knew no part and no marker of the user's in a text with CR LF.
        let expected = if input.contains(r"\r\n") { json!(packet_text::render(&input.replace(r"\r\n", r"\n")).ok()) } else { row["output"].clone() };
        // A voice card is a text; Swift wrote anything else as its debugger would.
        let text = text.ok().map(|text| text.replace(r#"{"name":"x"}"#, "{\n    name = x;\n}"));
        assert_eq!(json!(text), expected, "{input}");
    }
    assert_eq!(json!(packet_text::system("X")), recorded("format"));
}

/// Only the header of a source is shortened, never what the user wrote.
#[test]
fn a_note_keeps_its_lines_that_look_like_a_header() {
    let body = ["date: завтра", "kind: regards", "mark: my words", "file: a.txt", "sha256: 00", "**[D12]** перезвонить"].join("\n");
    let text = format!("file: n1.txt\ndate: 2026-12-02T10:00:00+01:00\nkind: text\nmark: pending\n\n--- primary document ---\n{body}\n");
    let packet = json!({"sources":[{"source":"S1", "full_text":text}]}).to_string();
    let sent = packet_text::render(&packet).unwrap();
    assert!(sent.contains(&body), "{sent}");
    assert_eq!((sent.matches("date:").count(), sent.matches("mark:").count()), (1, 1), "{sent}");
}

#[test]
fn prices_match_swift() {
    let recorded = recorded("prices");
    let prices: Prices = serde_json::from_str(recorded["list"].as_str().unwrap()).unwrap();
    for row in rows(&recorded["estimates"]) {
        let executor = serde_json::from_value(row["executor"].clone()).unwrap();
        let (bytes, model) = (row["bytes"].as_u64().unwrap() as usize, row["model"].as_str());
        assert_eq!(json!(prices.estimate(bytes, executor, model).map(|estimate| estimate.usd)), row["usd"], "{row}");
        assert_eq!(json!(prices.refusal(bytes, executor, model, row["left"].as_f64().unwrap())), row["refusal"], "{row}");
    }
    for row in rows(&recorded["costs"]) {
        let mut usage = Usage::default();
        (usage.input, usage.cached, usage.output) = (row["input"].as_i64(), row["cached"].as_i64(), row["output"].as_i64());
        assert_eq!(json!(prices.cost(&usage, row["model"].as_str().unwrap())), row["usd"], "{row}");
    }
}

#[test]
fn the_output_of_programs_is_read_as_in_swift() {
    let dir = tempfile::tempdir().unwrap();
    for row in rows(&recorded("streams")) {
        let model = Model {
            executor: serde_json::from_value(row["executor"].clone()).unwrap(), program: None, model: Some("gpt-x".into()), effort: None, budget: 1.0, prices: None,
        };
        let mut reader = Reader::new(&model, dir.path(), Prices::default()).unwrap();
        let mut events = Vec::new();
        rows(&row["lines"]).for_each(|line| reader.line(line.as_str().unwrap(), &mut events));
        let end = serde_json::from_value(json!({"exit":{"status":row["status"], "signaled":row["signaled"], "stderr":row["stderr"], "timed_out":false}})).unwrap();
        let mut execution = json!(reader.finish(end).0);
        execution.as_object_mut().unwrap().remove("executor");
        if execution["costUSD"] == 0.0 {
            execution["costUSD"] = json!(0);
        }
        let events: Vec<Value> = events.iter().map(|event| json!([event.kind, event.text])).collect();
        assert_eq!((json!(events), &execution), (row["events"].clone(), &row["execution"]), "{row}");
    }
}

#[test]
fn the_texts_and_the_schema_are_swifts() {
    let schema = recorded("codex_schema");
    let parsed = |text: &str| serde_json::from_str::<Value>(text).unwrap();
    assert_eq!(parsed(CODEX_SCHEMA), parsed(schema.as_str().unwrap()));
}

/// A session with one note that waits for a model.
struct Desk {
    dir: tempfile::TempDir,
    run: String,
    talks: Conversations,
}

impl Desk {
    fn new() -> Desk {
        let dir = tempfile::tempdir().unwrap();
        let put = |path: &str, text: &str| {
            let path = dir.path().join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        put("docs/me.md", "# Документ\n\n## Работа\n\nТекст.\n");
        put("docs/me.sources.json", r#"{"sources":[],"source_count":0,"counts":{},"batches":[]}"#);
        put("secretary/review_queue.md", "# Очередь\n");
        put("secretary/protocol/packet-edits.md", "Правила.");
        put("recordings/a.txt", "Маяк покрасили.\nOPENAI_API_KEY=sk-proj-abc123456789012345678901");
        put("recordings/a.meta.json", r#"{"recordingId":"a"}"#);
        std::fs::create_dir_all(dir.path().join("secretary/runs")).unwrap();
        let asked = json!({"document":dir.path().join("docs/me.md"), "cli":"/cli", "source_kb":64, "context_kb":96, "packet_only":false, "samples":[],
            "unread_pending":false, "excluded":[], "retry_unfinished":false, "max_sources":null, "admit_images":false});
        let prepared = crate::session::prepare(&Store::at(dir.path()), &serde_json::from_value(asked).unwrap(), Utc::now().fixed_offset(), "abcd");
        let run = json!(prepared.ok().unwrap()).to_string();
        let run = run[run.find("-abcd").unwrap() - 15..][..20].to_string();
        Desk { dir, run, talks: Conversations::default() }
    }

    fn start(&self, executor: &str) -> Value {
        let about = json!({"session":{"run":self.run, "send":true, "commit":false,
            "model":{"executor":executor, "program":"/invented", "model":"claude-x", "effort":null, "budget":1.0, "prices":null}}});
        self.talks.start(&Store::at(self.dir.path()), serde_json::from_value(about).unwrap(), Utc::now().fixed_offset(), "bcde".into()).unwrap()
    }

    fn feed(&self, fed: Value) -> Result<Value, Fault> {
        self.talks.feed(serde_json::from_value(fed).unwrap())
    }
}

#[test]
fn a_conversation_goes_out_comes_back_and_is_over() {
    let desk = Desk::new();
    let started = desk.start("claude-api");
    let (ask, wire) = (&started["ask"], &started["attempt"]["wire"]["http"]);
    assert_eq!((&wire["provider"], &wire["model"]), (&json!("anthropic"), &json!("claude-x")));
    let folder = PathBuf::from(started["attempt"]["folder"].as_str().unwrap());
    assert!(std::fs::read_to_string(folder.join("execution.json")).unwrap().contains("No answer was recorded"));
    assert_eq!(desk.feed(json!({"ask":ask, "line":"data: {}", "end":"closed"})), Err(Fault::Invalid));
    assert_eq!(desk.feed(json!({"ask":99, "line":""})), Err(Fault::Unknown));
    for event in [
        json!({"type":"message_start", "message":{"usage":{"input_tokens":5, "output_tokens":1}}}),
        json!({"type":"content_block_start", "index":0, "content_block":{"type":"text", "text":""}}),
        json!({"type":"content_block_delta", "index":0, "delta":{"type":"text_delta", "text":"{\"done_no_additions\":[{\"source\":\"S1\",\"reason\":\"нет\"}]}"}}),
        json!({"type":"content_block_stop", "index":0}),
        json!({"type":"message_delta", "delta":{"stop_reason":"end_turn"}, "usage":{"output_tokens":7}}),
        json!({"type":"message_stop"}),
    ] {
        assert_eq!(desk.feed(json!({"ask":ask, "line":format!("data: {event}")})).unwrap(), json!({"events":[]}));
    }
    let done = desk.feed(json!({"ask":ask, "private":false, "end":"closed"})).unwrap();
    assert!(done["done"]["report"].is_string(), "{done}");
    assert_eq!((&done["log"]["attributes"]["stop_reason"], &done["log"]["error"]), (&json!("end_turn"), &Value::Null));
    assert_eq!(desk.feed(json!({"ask":ask, "line":""})), Err(Fault::Unknown));
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(folder.join("execution.json")).unwrap()).unwrap();
    assert_eq!((&saved["tokensIn"], &saved["tokensOut"], saved.get("costUSD")), (&json!(5), &json!(7), None), "no price list, so no price");
    assert_eq!(std::fs::read_to_string(folder.join("provider-response.sse")).unwrap().lines().count(), 6);
}

#[test]
fn a_session_sends_no_key_of_a_note_and_gives_codex_the_schema() {
    for executor in ["codex", "claude-code", "claude-api"] {
        let desk = Desk::new();
        let started = desk.start(executor);
        let (wire, folder) = (&started["attempt"]["wire"], PathBuf::from(started["attempt"]["folder"].as_str().unwrap()));
        let sent = wire["process"]["stdin"].as_str().or(wire["http"]["body"].as_str()).unwrap();
        assert!(sent.contains("OPENAI_API_KEY=[скрыто]") && !started.to_string().contains("sk-proj-abc"), "{executor}");
        let schema = folder.join("output-schema.json");
        assert_eq!(schema.exists(), executor == "codex");
        if executor == "codex" {
            let arguments: Vec<&str> = rows(&wire["process"]["arguments"]).map(|one| one.as_str().unwrap()).collect();
            let has = |name: &str, value: &str| arguments.windows(2).any(|pair| pair == [name, value]);
            assert!(has("--output-schema", schema.to_str().unwrap()) && has("-s", "read-only") && arguments.contains(&"--ephemeral"), "{arguments:?}");
            assert!(arguments.contains(&"features.shell_tool=false") && arguments.last() == Some(&"-"), "{arguments:?}");
            let parsed = |text: &str| serde_json::from_str::<Value>(text).unwrap();
            assert_eq!(parsed(&std::fs::read_to_string(schema).unwrap()), parsed(CODEX_SCHEMA));
        }
        desk.talks.close(started["ask"].as_u64().unwrap());
    }
}

#[test]
fn a_conversation_that_is_closed_leaves_the_workspace_free_and_its_cost_unknown() {
    let desk = Desk::new();
    let started = desk.start("codex");
    let lock = desk.dir.path().join("secretary/runs/.lock");
    assert!(lock.exists());
    desk.talks.close(started["ask"].as_u64().unwrap());
    assert!(!lock.exists());
    let folder = PathBuf::from(started["attempt"]["folder"].as_str().unwrap());
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(folder.join("execution.json")).unwrap()).unwrap();
    assert_eq!((saved.get("costUSD"), &saved["isError"]), (None, &json!(true)), "{saved}");
    desk.talks.close(77);
}

#[test]
fn an_answer_that_came_in_private_mode_is_read_and_nothing_follows() {
    let desk = Desk::new();
    let started = desk.start("codex");
    let ask = &started["ask"];
    let line = json!({"type":"item.completed", "item":{"type":"agent_message", "text":"{\"read_sections\":[\"b1\"]}"}}).to_string();
    assert_eq!(desk.feed(json!({"ask":ask, "line":line})).unwrap()["events"][0]["kind"], "text");
    let end = json!({"exit":{"status":0, "signaled":false, "stderr":"", "timed_out":false}});
    let over = desk.feed(json!({"ask":ask, "end":end})).unwrap();
    assert!(over.get("attempt").is_none(), "{over}");
    let folder = PathBuf::from(started["attempt"]["folder"].as_str().unwrap());
    assert!(std::fs::read_to_string(folder.join("response.json")).unwrap().contains("read_sections"));
}

#[test]
fn what_never_went_out_costs_nothing_and_something_unknown_makes_the_total_unknown() {
    let paid = |cost: Option<f64>| Execution { cost_usd: cost, tokens_in: Some(2), tokens_out: Some(1), turns: Some(1), ..Execution::default() };
    let model = Model { executor: Executor::ClaudeCode, program: None, model: None, effort: None, budget: 1.0, prices: None };
    let mut total = Total::new();
    total.add(&Execution::not_sent(Executor::ClaudeCode, None, "нет".into()));
    assert_eq!((total.asked, total.left(&model)), (0, Ok(1.0)));
    assert_eq!(total.with(&Execution::default()).tokens_in, None);
    total.add(&paid(Some(0.25)));
    total.add(&paid(Some(0.5)));
    let all = total.with(&paid(Some(0.5)));
    assert_eq!((all.cost_usd, all.tokens_in, all.turns, total.left(&model)), (Some(0.75), Some(4), Some(2), Ok(0.25)));
    total.add(&paid(Some(0.245)));
    assert!(total.left(&model).unwrap_err().contains("spent"));
    total.add(&paid(None));
    assert_eq!(total.with(&paid(Some(0.5))).cost_usd, None);
    assert!(total.left(&model).unwrap_err().contains("unknown"));
    assert_eq!(total.left(&Model { executor: Executor::Codex, ..model }), Ok(f64::INFINITY));
}
