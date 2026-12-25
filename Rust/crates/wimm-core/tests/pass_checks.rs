//! What the recorded answers of Swift do not reach: refusals behind other refusals, counts that are zero in every
//! recording, and the layout of a real workspace, whose `recordings` is a link into a library elsewhere.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset};
use serde_json::{json, Map, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};
use wimm_core::conversation::{self, Asker, Attempt, Execution, Tone};
use wimm_core::prepare::Refusal;
use wimm_core::{reconcile, section_round, waiting, Store};

mod support;
use support::{file, files, text};

const DOCUMENT: &str = "# Документ\n\n## Работа\n\n### Маяк\n\n**Состояние на 1 декабря 2026:** ждём запуска [S1] [U3].\n\n\
    Старый факт: запуск 12 октября [S1]. **[D3]**\n\nВторой абзац про порт [S1].\n\n## Семья\n\nСемейный маяк [S2].\n\n\
    [S1]: ../recordings/n1.meta.json\n[S2]: ../recordings/n2.meta.json\n[U3]: ../secretary/u3.md\n";
/// «Маяк» in it. The blocks after it are the status line, the old fact and the port.
const HEADING: &str = "b2";
const OLD: u64 = 1_798_000_000;

struct Desk {
    dir: tempfile::TempDir,
    store: Store,
    now: DateTime<FixedOffset>,
}

struct Passed {
    /// What the model got: the process of each attempt.
    asked: Vec<Value>,
    events: Vec<(String, String)>,
    answer: Result<Value, String>,
    folder: PathBuf,
}

impl Passed {
    fn record(&self) -> &Value {
        &self.answer.as_ref().unwrap()["record"]
    }

    fn outcome(&self) -> &str {
        text(&self.record()["outcome"])
    }

    /// What became of a note.
    fn left(&self, source: &str) -> String {
        let report: Value = serde_json::from_str(&fs::read_to_string(self.folder.join("packet-edit-report.json")).unwrap()).unwrap();
        let row = report["sources"].as_array().unwrap().iter().find(|row| row["id"] == source).unwrap().clone();
        text(&row["outcome"]).into()
    }
}

impl Desk {
    /// A library with the notes `n1` to `n3`, of which the first two have rows.
    fn new() -> Desk {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path().join("library"));
        let now = DateTime::from_timestamp(OLD as i64 + 100_000, 0).unwrap().with_timezone(&FixedOffset::east_opt(3600).unwrap());
        let desk = Desk { dir, store, now };
        for folder in ["library/Recordings", "library/Trash", "library/AgentState", "docs", "secretary/runs"] {
            fs::create_dir_all(desk.path(folder)).unwrap();
        }
        std::os::unix::fs::symlink("library/Recordings", desk.path("recordings")).unwrap();
        desk.put("docs/me.md", DOCUMENT);
        desk.rows(&[row(1), row(2)]);
        desk.put("secretary/review_queue.md", "# Очередь\n\n## Открытые вопросы\n\n- Q1. Порт открыт?\n");
        desk.put("secretary/change_log.md", "# Журнал\n");
        desk.put("secretary/u3.md", "Сказано.\n");
        desk.put("secretary/protocol/packet-edits.md", "# Правила\n");
        desk.note(1, "Маяк: запуск перенесли на 20 октября.");
        desk.note(2, "Семья: маяк видно с берега.");
        desk.note(3, "Ещё одна: счёт за склад 40 евро.");
        desk
    }

    fn path(&self, path: &str) -> PathBuf {
        self.dir.path().join(path)
    }

    fn put(&self, path: &str, text: &str) {
        let path = self.path(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn read(&self, path: &str) -> String {
        fs::read_to_string(self.path(path)).unwrap()
    }

    /// Later notes are newer.
    fn note(&self, number: u64, text: &str) {
        self.put(&format!("library/Recordings/n{number}.txt"), text);
        self.put(&format!("library/Recordings/n{number}.meta.json"), &json!({"recordingId":format!("n{number}")}).to_string());
        for name in ["txt", "meta.json"] {
            let file = fs::File::options().write(true).open(self.path(&format!("library/Recordings/n{number}.{name}"))).unwrap();
            file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(OLD + number)).unwrap();
        }
    }

    fn rows(&self, rows: &[Value]) {
        let mut counts = Map::new();
        for row in rows {
            let count = counts.entry(text(&row["status"])).or_insert(json!(0));
            *count = json!(count.as_u64().unwrap() + 1);
        }
        self.put("docs/me.sources.json", &json!({"sources":rows, "source_count":rows.len(), "counts":counts, "batches":[]}).to_string());
    }

    fn marks(&self) -> Value {
        fs::read_to_string(self.path("library/AgentState/marks.json")).map_or(Value::Null, |text| serde_json::from_str(&text).unwrap())
    }

    /// Everything but the runs and the locks.
    fn everything(&self) -> std::collections::BTreeMap<String, Vec<u8>> {
        files(self.dir.path(), |name| !name.starts_with("secretary/runs/") && !name.ends_with(".lock"))
    }

    fn asked(&self, model: Value, source_kb: usize, send: bool) -> conversation::Pass {
        let mut all = json!({"executor":"claude-code", "program":"/invented/agent", "model":"claude-x", "effort":null, "budget":2.0, "prices":null});
        all.as_object_mut().unwrap().extend(model.as_object().unwrap().clone());
        serde_json::from_value(json!({"document":self.path("docs/me.md"), "source_kb":source_kb, "seconds":60, "send":send, "model":all})).unwrap()
    }

    /// Every answer: its text, and the files that somebody writes meanwhile.
    fn pass(&self, tag: &str, answers: &[(Value, &[(&str, &str)])]) -> Passed {
        self.pass_with(tag, json!({}), 64, answers)
    }

    fn pass_with(&self, tag: &str, model: Value, source_kb: usize, answers: &[(Value, &[(&str, &str)])]) -> Passed {
        let mut asker = Invented { desk: self, answers, passed: Passed { asked: Vec::new(), events: Vec::new(), answer: Err(String::new()), folder: PathBuf::new() } };
        let answer = conversation::pass(&self.store, &self.asked(model, source_kb, true), self.now, tag, &mut asker);
        let mut passed = asker.passed;
        passed.answer = answer.map_err(|refusal| match refusal {
            Refusal::Because(reason) => reason,
            other => format!("{other:?}"),
        });
        assert!(!self.path("secretary/runs/.lock").exists());
        passed
    }
}

struct Invented<'a> {
    desk: &'a Desk,
    answers: &'a [(Value, &'a [(&'a str, &'a str)])],
    passed: Passed,
}

impl Asker for Invented<'_> {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        std::thread::sleep(Duration::from_millis(5));
        self.passed.asked.push(json!(attempt.wire)["process"].clone());
        // Claude Code tells what the whole session has cost.
        let is_resumed = self.passed.asked.last().unwrap()["arguments"].as_array().unwrap().contains(&json!("--resume"));
        let (answer, writes) = &self.answers[self.passed.asked.len() - 1];
        writes.iter().for_each(|(path, text)| self.desk.put(path, text));
        let answer = answer.as_str().map_or_else(|| answer.to_string(), str::to_string);
        serde_json::from_value(json!({
            "exitStatus":0, "isError":false, "finalText":answer, "costUSD":if is_resumed { 0.5 } else { 0.25 }, "tokensIn":10, "tokensOut":7, "turns":1,
            "sessionID":"11111111-2222-4333-8444-555555555555", "model":"claude-fixture", "executor":"claude-code",
        })).unwrap()
    }

    fn is_private(&self) -> bool {
        false
    }

    fn is_cancelled(&self) -> bool {
        false
    }

    fn tell(&mut self, kind: Tone, text: String) {
        self.passed.events.push((json!(kind).as_str().unwrap().into(), text));
    }

    fn began(&mut self, _: &str, folder: &Path) {
        self.passed.folder = folder.into();
    }
}

fn row(number: u64) -> Value {
    json!({"source_id":format!("S{number}"), "path":format!("../recordings/n{number}.meta.json"), "note_file":format!("n{number}.txt"), "status":"pending", "reason":"unread",
        "recorded_at_local":format!("2026-12-{:02}T10:00:00+01:00", number + 10)})
}

fn insert(text: &str, sources: &[&str]) -> Value {
    json!({"operation":"insert_under_heading", "section":HEADING, "text":text, "sources":sources})
}

fn done(sources: &[&str]) -> Value {
    sources.iter().map(|source| json!({"source":source, "reason":"уже есть"})).collect()
}

// MARK: - A pass

#[test]
fn a_refused_request_is_told_and_costs_nothing() {
    let desk = Desk::new();
    let prices = desk.path("prices.json");
    fs::write(&prices, r#"{"version":"test","models":{"claude-haiku-5-5":{"input":1,"output":5}}}"#).unwrap();
    let passed = desk.pass_with("aaaa", json!({"model":"claude-haiku-5-5", "budget":0.05, "prices":prices}), 64, &[]);
    assert_eq!((passed.outcome(), passed.asked.len()), ("failed", 0));
    let reason = text(&passed.record()["error"]);
    assert!(reason.contains("not sent"), "{reason}");
    let errors: Vec<_> = passed.events.iter().filter(|event| event.0 == "error").collect();
    assert_eq!(errors, [&("error".to_string(), format!("packet blocked: {reason}"))]);
}

#[test]
fn the_size_that_the_user_chose_reaches_the_packet() {
    let desk = Desk::new();
    let long = "Длинная строка про порт. ".repeat(3_500) + "Последняя строка.";
    assert!(long.len() > 128_000 && long.len() < 200_000);
    desk.note(4, &long);
    let preview = |source_kb| {
        let mut asker = Invented { desk: &desk, answers: &[], passed: Passed { asked: vec![], events: vec![], answer: Err(String::new()), folder: PathBuf::new() } };
        let preview = conversation::pass(&desk.store, &desk.asked(json!({}), source_kb, false), desk.now, "aaaa", &mut asker).ok().unwrap()["preview"].take();
        (preview["sources"].as_array().unwrap().len(), preview["input_bytes"].as_u64().unwrap() > 128_000)
    };
    assert_eq!((preview(512), preview(64)), ((4, true), (3, false)));
    assert_eq!(fs::read_dir(desk.path("secretary/runs")).unwrap().count(), 0);
    let passed = desk.pass_with("bbbb", json!({}), 512, &[(json!({"done_no_additions":done(&["S1", "S2", "S3", "S4"])}), &[])]);
    assert!(text(&passed.asked[0]["stdin"]).contains("Последняя строка."));
}

#[test]
fn two_rounds_name_where_the_time_went() {
    let passed = Desk::new().pass("aaaa", &[(json!({"read_sections":["b2"]}), &[]), (json!({"done_no_additions":done(&["S1", "S2", "S3"])}), &[])]);
    let times = passed.record()["timings_ms"].as_object().unwrap();
    let time = |name: &str| times[name].as_f64().unwrap_or_else(|| panic!("{times:?}"));
    assert!(time("model_round_1") >= 5.0 && time("model_round_2") >= 5.0, "{times:?}");
    assert!(time("total") >= time("model_round_1") + time("model_round_2"), "{times:?}");
    let known = ["packet_prepare", "model_round_1", "model_round_2", "model_completion", "model_status", "packet_apply", "total"];
    assert!(times.keys().all(|name| known.contains(&name.as_str())), "{times:?}");
}

#[test]
fn a_queue_that_cannot_be_counted_is_no_success() {
    let desk = Desk::new();
    let passed = desk.pass("aaaa", &[(json!({}), &[("library/AgentState/marks.json", "{")]), (json!({}), &[])]);
    assert_eq!(passed.outcome(), "failed", "{}", passed.record());
    let findings = passed.record()["findings"].to_string();
    assert!(findings.contains("Cannot determine remaining queue coverage"), "{findings}");
    assert_eq!(passed.record().get("remaining_notes"), None);
    assert_eq!(desk.read("library/AgentState/marks.json"), "{");
}

#[test]
fn open_comments_come_first() {
    let desk = Desk::new();
    let comment = json!({"id":"c1", "kind":"comment", "doc":"docs/me.md", "author":"owner", "at":"2026-12-24T10:00:00Z", "text":"Какие именно?"});
    desk.put("secretary/threads.jsonl", &format!("{comment}\n"));
    let before = desk.everything();
    let refused = desk.pass("aaaa", &[]).answer.unwrap_err();
    assert!(refused.contains("comment"), "{refused}");
    (1..4).for_each(|number| fs::remove_file(desk.path(&format!("library/Recordings/n{number}.txt"))).unwrap());
    assert_eq!(desk.pass("bbbb", &[]).answer.unwrap_err(), refused, "also when no note waits");
    assert_eq!(desk.read("docs/me.md").as_bytes(), before["docs/me.md"]);
    assert_eq!(fs::read_dir(desk.path("secretary/runs")).unwrap().count(), 0);
}

#[test]
fn an_answer_that_a_changed_note_undoes_writes_nothing() {
    let desk = Desk::new();
    let foreign = json!({"operation":"insert_after", "block":"b5", "text":"Чужое [S7].", "sources":["S2"]});
    let fact = insert("Запуск 20 октября [S1].", &["S1"]);
    let before = desk.everything();
    let changed: &[(&str, &str)] = &[("library/Recordings/n1.txt", "Другой текст."), ("library/Recordings/n3.txt", "И здесь другой.")];
    let kept: (Value, &[(&str, &str)]) = (json!("не JSON"), &[]);
    let last = (json!("не JSON"), changed);
    // The last answer is the one about the status line; the second case is first asked about the undecided note.
    for (tag, edits, outcome, rest) in [("aaaa", json!([fact, foreign]), "failed", vec![last.clone()]), ("bbbb", json!([fact]), "incomplete", vec![kept, last])] {
        desk.note(1, "Маяк: запуск перенесли на 20 октября.");
        desk.note(3, "Ещё одна: счёт за склад 40 евро.");
        let first = json!({"summary":"Перенесён.", "edits":edits, "done_no_additions":done(&["S3"])});
        let count = 1 + rest.len();
        let passed = desk.pass(tag, &[vec![(first, &[] as &[(&str, &str)])], rest].concat());
        assert_eq!((passed.outcome(), passed.asked.len()), (outcome, count), "{}", passed.record());
        // What is told is what became of the answer, not what it was before.
        assert_eq!(passed.record()["error"].is_string(), outcome == "failed");
        assert!(!passed.record()["result"]["summary"].to_string().contains("Правок: 1"), "{}", passed.record());
        for (path, bytes) in desk.everything().iter().filter(|(path, _)| path.starts_with("docs/") || path.starts_with("secretary/")) {
            assert_eq!(before.get(path), Some(bytes), "{path}");
        }
        assert_eq!(desk.marks(), Value::Null);
    }
}

#[test]
fn a_completion_that_would_undo_a_decided_note_is_dropped() {
    let desk = Desk::new();
    let first = json!({"summary":"Перенесён.", "edits":[insert("Запуск 20 октября [S1].", &["S1"])]});
    let undoes = json!({"edits":[{"operation":"insert_after", "block":"b5", "text":"Маяк снова [S2] [S1].", "sources":["S2"]}]});
    let passed = desk.pass("aaaa", &[(first, &[]), (undoes, &[]), (json!({"status_updates":[]}), &[])]);
    let document = desk.read("docs/me.md");
    assert!(document.contains("Запуск 20 октября [S1].") && !document.contains("Маяк снова"), "{document}");
    assert_eq!((passed.left("S1"), passed.left("S2")), ("used".into(), "unmentioned".into()));
    let journal = fs::read_to_string(passed.folder.join("packet-validation.jsonl")).unwrap();
    assert!(journal.contains("completion_skipped") && journal.contains("the merged reply was refused"), "{journal}");
    assert_eq!(passed.record()["cost_usd"], json!(0.25 * passed.asked.len() as f64));
}

#[test]
fn a_marker_that_an_edit_would_cut_through_is_kept() {
    let cut = |closed: Value| {
        let desk = Desk::new();
        let edit = json!({"operation":"replace_text", "block":"b4", "match":"[S1]. **[", "text":"[S1]. **", "sources":["S1"]});
        let reply = json!({"edits":[edit], "closed_items":closed, "done_no_additions":done(&["S2", "S3"])});
        let answers: [(Value, &[(&str, &str)]); 3] = [(reply, &[]), (json!({}), &[]), (json!({}), &[])];
        let passed = desk.pass("aaaa", &answers);
        let report = fs::read_to_string(passed.folder.join("packet-edit-report.json")).unwrap();
        (report.contains("drops item D3"), desk.read("docs/me.md").contains("**[D3]**"))
    };
    assert_eq!(cut(json!([])), (true, true));
    assert_eq!(cut(json!([{"item":"D3", "source":"S1"}])), (false, false));
}

#[test]
fn a_status_line_keeps_the_only_reference_to_a_source() {
    let status = |document: &str| {
        let desk = Desk::new();
        desk.put("docs/me.md", document);
        let first = json!({"edits":[insert("Запуск 20 октября [S1].", &["S1"])], "done_no_additions":done(&["S2", "S3"])});
        let second = json!({"status_updates":[{"block":"b3", "text":"Запуск назначен на 20 октября [S1]."}]});
        let passed = desk.pass("aaaa", &[(first, &[]), (second, &[])]);
        let report = fs::read_to_string(passed.folder.join("packet-edit-report.json")).unwrap();
        let document = desk.read("docs/me.md");
        assert!(document.contains("Запуск 20 октября [S1]."));
        (report.contains("drops U3, which the topic cites nowhere else"), document.contains("ждём запуска [S1] [U3]."))
    };
    assert_eq!(status(DOCUMENT), (true, true));
    assert_eq!(status(&DOCUMENT.replace("про порт [S1]", "про порт [S1] [U3]")), (false, false));
}

#[test]
fn notes_kept_out_of_the_packet_are_counted_apart() {
    let desk = Desk::new();
    let reason = |number: u64| if number == 3 { "unfinished" } else { "unmentioned" };
    let nothing = json!({"unfinished":[{"source":"S3", "obstacle":"слишком длинно"}]});
    let mut passed = Vec::new();
    for tag in ["aaaa", "bbbb"] {
        let again = desk.pass_with(tag, json!({}), 64, &[(nothing.clone(), &[]), (json!({}), &[])]);
        passed.push(again);
    }
    assert_eq!((passed[0].left("S1"), passed[0].left("S3")), (reason(1).into(), reason(3).into()));
    desk.note(5, "Свежая заметка.");
    let last = desk.pass("cccc", &[(json!({"done_no_additions":done(&["S4", "S5"])}), &[]), (json!({}), &[])]);
    let queues = json!({"waiting_for_text":0, "waiting_for_viewing":0, "skipped":2, "unfinished":1});
    assert_eq!(last.record()["host_queues"], queues);
    let saved: Value = serde_json::from_str(&fs::read_to_string(last.folder.join("packet-host-queues.json")).unwrap()).unwrap();
    assert_eq!(saved, queues);
    assert!(last.events.iter().any(|event| event.1 == "kept out of the packet: 0 waiting for text, 0 waiting for viewing, 2 skipped"), "{:?}", last.events);
}

#[test]
fn a_held_note_does_not_hold_the_boundary() {
    for is_held in [true, false] {
        let desk = Desk::new();
        let mut held = row(2);
        held["user_exclusion"] = json!({"active":is_held, "authority":"user", "scope":"source", "resume":"explicit_user_release", "reason":"не сейчас"});
        desk.rows(&[row(1), held]);
        let mark = json!({"status":"pending", "source":"S2", "markedAt":"2026-12-01T10:00:00Z", "noteId":"n2", "text":"old", "analysis":"old"});
        desk.put("library/AgentState/marks.json", &json!({"schema":"AgentState@v1", "marks":{"n2.txt":mark}}).to_string());
        assert_eq!(waiting::scan(&desk.store, &desk.path("docs/me.md"), true).ok().unwrap().unwrap().pending, if is_held { 2 } else { 3 });
        let passed = desk.pass("aaaa", &[(json!({"done_no_additions":done(&["S1", "S3"])}), &[]), (json!({}), &[])]);
        assert_eq!(passed.record()["remaining_notes"], if is_held { 0 } else { 1 }, "{}", passed.record());
        assert_eq!(passed.outcome(), if is_held { "succeeded" } else { "incomplete" });
        let reached = DateTime::parse_from_rfc3339(text(&desk.marks()["pass"]["asOf"])).unwrap();
        assert_eq!(reached.timestamp(), if is_held { desk.now.timestamp() } else { OLD as i64 + 2 });
    }
    let desk = Desk::new();
    let held = |number| {
        let mut row = row(number);
        row["user_exclusion"] = json!({"active":true, "authority":"user", "scope":"source", "resume":"explicit_user_release", "reason":"не сейчас"});
        row
    };
    desk.rows(&[held(1), held(2), held(3)]);
    assert_eq!(desk.pass("aaaa", &[]).answer.unwrap_err(), "Nothing");
}

#[test]
fn only_a_session_gives_codex_the_schema() {
    let desk = Desk::new();
    let passed = desk.pass_with("aaaa", json!({"executor":"codex"}), 64, &[(json!({"done_no_additions":done(&["S1", "S2", "S3"])}), &[])]);
    let arguments = passed.asked[0]["arguments"].as_array().unwrap();
    assert!(arguments.contains(&json!("--ephemeral")) && !arguments.contains(&json!("--output-schema")), "{arguments:?}");
    assert!(files(&passed.folder, |name| name.ends_with("output-schema.json")).is_empty());
}

// MARK: - Repairs

/// What a repair would do and, with `apply`, does.
fn repaired(desk: &Desk, apply: bool) -> Value {
    let asked = json!({"document":desk.path("docs/me.md"), "apply":apply, "relink":[], "utc_offset":0});
    json!(reconcile::reconcile(&desk.store, &serde_json::from_value(asked).unwrap(), desk.now, "0000").unwrap())
}

#[test]
fn a_note_in_the_trash_of_this_library_is_gone_and_no_other() {
    let moved = |to: &str, sidecar: &str, row: Value| {
        let desk = Desk::new();
        fs::remove_file(desk.path("library/Recordings/n1.txt")).unwrap();
        fs::remove_file(desk.path("library/Recordings/n1.meta.json")).unwrap();
        desk.put(&format!("{to}/n1.meta.json"), sidecar);
        fs::create_dir_all(desk.path("other")).unwrap();
        desk.rows(&[row, self::row(2)]);
        let before = desk.read("docs/me.sources.json");
        let report = repaired(&desk, false);
        assert_eq!(repaired(&desk, true)["removedSources"], report["removedSources"]);
        assert_eq!(desk.read("docs/me.sources.json") != before, report["removedSources"] != json!([]));
        report["removedSources"].clone()
    };
    let with = |key: &str, value: &str| {
        let mut row = row(1);
        row[key] = json!(value);
        row
    };
    let named = r#"{"recordingId":"n1"}"#;
    // `recordings` is a link, and the note's file is not there to follow it.
    assert_eq!(moved("library/Trash", named, row(1)), json!(["S1"]));
    assert_eq!(moved("library/Trash", named, with("path", "../other/n1.meta.json")), json!([]), "a row of another library");
    let nameless = r#"{"title":"t"}"#;
    let digest = |text: &str| { use sha2::Digest; sha2::Sha256::digest(text).iter().map(|byte| format!("{byte:02x}")).collect::<String>() };
    assert_eq!(moved("library/Trash", nameless, with("sha256", &digest(nameless))), json!(["S1"]));
    assert_eq!(moved("library/Trash", nameless, with("sha256", &digest("другое"))), json!([]));
}

#[test]
fn a_duplicate_agrees_with_the_mark_of_a_note_that_was_used() {
    for (status, is_right) in [("applied", true), ("noise", false)] {
        let desk = Desk::new();
        let mut duplicate = row(1);
        (duplicate["status"], duplicate["merged_with"]) = (json!("duplicate"), json!(["S2"]));
        desk.rows(&[duplicate, row(2)]);
        let mark = json!({"status":status, "source":"S1", "markedAt":"2026-12-01T10:00:00Z", "noteId":"n1", "text":"x", "analysis":"x"});
        desk.put("library/AgentState/marks.json", &json!({"schema":"AgentState@v1", "marks":{"n1.txt":mark}}).to_string());
        let findings = repaired(&desk, false)["findings"].to_string();
        assert_eq!(!findings.contains("S1: Wimm mark does not match registry status."), is_right, "{findings}");
    }
}

// MARK: - A second round

/// An edit beside a block needs that block alone, one under a heading all of its section.
#[test]
fn a_supplied_block_needs_no_section() {
    let recorded = file("swift_reply.json");
    let case = recorded["cases"].as_array().unwrap().iter().find(|case| case["name"] == "read for a reply: a supplied block").unwrap();
    let dir = tempfile::tempdir().unwrap();
    for (name, index) in recorded["workspaces"][case["workspace"].as_u64().unwrap() as usize].as_object().unwrap() {
        let path = dir.path().join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text(&recorded["texts"][index.as_u64().unwrap() as usize])).unwrap();
    }
    let mut packet = recorded["packets"][case["packet"].as_u64().unwrap() as usize].clone();
    let mut input: Value = serde_json::from_str(text(&recorded["texts"][packet["input"].as_u64().unwrap() as usize])).unwrap();
    input["document_blocks"].as_array_mut().unwrap().retain(|block| block["id"] != "b3" && block["id"] != "b6");
    assert!(input["document_blocks"].as_array().unwrap().iter().any(|block| block["id"] == "b5"));
    (packet["input"], packet["new_sources"]) = (json!(input.to_string()), json!(packet["new_sources"].to_string()));
    packet["document"] = json!(dir.path().join("docs/me.md"));
    let needed = |edits: Value| {
        let reply = json!({"edits":edits}).to_string();
        let asked = json!({"packet":packet, "want":{"reply":reply}});
        section_round::read(serde_json::from_value(asked).unwrap()).unwrap().map_or(json!([]), |read| json!(read)["sections"].clone())
    };
    let after = |block: &str| json!({"operation":"insert_after", "block":block, "text":"Т [S1].", "sources":["S1"]});
    let under = |section: &str| json!({"operation":"insert_under_heading", "section":section, "text":"Т [S1].", "sources":["S1"]});
    assert_eq!(needed(json!([after("b5")])), json!([]));
    assert_eq!(needed(json!([{"operation":"replace_text", "block":"b5", "match":"а", "text":"б", "sources":["S1"]}])), json!([]));
    assert_eq!(needed(json!([under("b3")])), json!(["b3"]));
    assert_eq!(needed(json!([after("b6"), under("b3")])), json!(["b3"]));
}
