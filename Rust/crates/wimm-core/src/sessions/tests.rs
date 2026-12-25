use std::fs::OpenOptions;
use std::process::Command;
use std::time::Duration;

use super::*;

const CHAT: &str = "0d3f1c52-5a7e-4b61-9c1d-2f6a8b9c0d1e";
const OTHER: &str = "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

struct Home {
    dir: tempfile::TempDir,
    store: Store,
    now: DateTime<Local>,
    ignored: Map<String, Value>,
}

impl Home {
    fn new() -> Home {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path().join("Library"));
        store.ensure_dirs().unwrap();
        Home { dir, store, now: Local::now(), ignored: Map::new() }
    }

    /// Quiet for two hours.
    fn log(&self, path: &str, text: &str) -> PathBuf {
        let file = self.dir.path().join(path);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(&file, text).unwrap();
        self.touch(&file, 120);
        file
    }

    fn touch(&self, file: &Path, minutes_ago: i64) {
        let date = SystemTime::from(self.now - TimeDelta::minutes(minutes_ago));
        OpenOptions::new().append(true).open(file).unwrap().set_modified(date).unwrap();
    }

    fn call(&self, op: &str, request: Value) -> Value {
        let Value::Object(mut request) = request else { panic!("no object") };
        request.insert("private".into(), json!(false));
        crate::journals_ops::answer(&self.store, op, request, self.now).unwrap()
    }

    fn due(&self) -> Value {
        self.call("sessions_due", json!({"home":self.dir.path(), "ignored":self.ignored}))
    }

    /// As Swift goes about it: every log that is due, one after another.
    fn pass(&mut self) -> Vec<Value> {
        let due = self.due();
        let logs = due["due"].as_array().unwrap().clone();
        let told = logs.into_iter().map(|log| {
            let told = self.call("sessions_import", log.clone());
            if told["is_ignored"] == true {
                self.ignored.insert(log["log"].as_str().unwrap().into(), log["modified"].clone());
            }
            told
        });
        told.collect::<Vec<_>>()
    }

    /// The text of the only note that a pass gave.
    fn one(&mut self) -> String {
        let told = self.pass();
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["outcome"], "saved", "{told:?}");
        self.note(told[0]["file"].as_str().unwrap())
    }

    fn note(&self, name: &str) -> String {
        fs::read_to_string(self.store.recordings_dir().join(name)).unwrap()
    }
}

fn claude(id: &str) -> String {
    format!(".claude/projects/-work/{id}.jsonl")
}

fn codex(id: &str) -> String {
    format!(".codex/sessions/2026/12/rollout-2026-12-11T10-00-00-{id}.jsonl")
}

fn said(role: &str, text: &str) -> String {
    json!({"type":role, "timestamp":"2026-11-05T10:00:00.250Z", "message":{"role":role, "content":text}}).to_string() + "\n"
}

fn codex_said(role: &str, text: &str) -> String {
    let content = json!([{"type":"input_text", "text":text}, {"type":"input_image", "image_url":"data:"}]);
    json!({"type":"response_item", "payload":{"type":"message", "role":role, "content":content}}).to_string() + "\n"
}

const META: &str = "{\"type\":\"session_meta\",\"payload\":{\"timestamp\":\"2026-12-11T10:00:00Z\",\"source\":\"vscode\"}}\n";

#[test]
fn a_quiet_chat_becomes_a_note_once() {
    let mut home = Home::new();
    let log = home.log(&claude(CHAT), &(said("user", "Вопрос <system-reminder>\nтайна</system-reminder> мой") + &said("assistant", "Ответ")));
    let told = home.pass();
    let name = "Wimm_2026-11-05_10-00-00_0D3F1C525A7E4B619C1D2F6A8B9C0D1E.txt";
    assert_eq!(told, [json!({"outcome":"saved", "file":name, "is_ignored":false})]);
    assert_eq!(home.note(name), format!("# Claude — Вопрос мой\n\nСессия Claude {CHAT}\n\n## Пользователь\n\nВопрос  мой\n\n## Claude\n\nОтвет\n"));
    let meta = sidecar::read(&sidecar_path(&home.store.recordings_dir().join(name))).unwrap();
    let id = CHAT.to_uppercase();
    assert_eq!(meta["origin"], json!({"source":"studio-session-import", "sessionId":id}));
    assert_eq!((&meta["recordingId"], &meta["fileExtension"], &meta["processingStatus"]), (&json!(id), &json!("txt"), &json!("completed")));
    assert!(home.pass().is_empty());

    // It goes on, and is written again when it is quiet.
    fs::write(&log, said("user", "Вопрос мой") + &said("assistant", "Ответ") + &said("user", "Ещё вопрос")).unwrap();
    home.touch(&log, -60);
    assert!(home.pass().is_empty());
    home.now += TimeDelta::hours(3);
    assert_eq!(home.pass(), [json!({"outcome":"updated", "file":name, "is_ignored":false})]);
    let longer = home.note(name);
    assert!(longer.ends_with("Ещё вопрос\n"));
    // A log that lost text never shortens the note.
    fs::write(&log, said("user", "Мало")).unwrap();
    home.now += TimeDelta::hours(3);
    home.touch(&log, 90);
    assert_eq!(home.pass(), [json!({"outcome":"nothing", "is_ignored":true})]);
    assert_eq!(home.note(name), longer);
    assert!(home.pass().is_empty());
}

#[test]
fn what_the_user_wrote_into_a_note_is_kept() {
    let mut home = Home::new();
    let log = home.log(&claude(CHAT), &said("user", "Вопрос"));
    let told = home.pass();
    let name = told[0]["file"].as_str().unwrap().to_string();
    let own = home.note(&name).replace("Вопрос\n", "Вопрос, и моя пометка\n");
    let note = home.store.recordings_dir().join(&name);
    fs::write(&note, &own).unwrap();
    home.now += TimeDelta::hours(3);
    fs::write(&log, said("user", "Вопрос") + &said("assistant", &"Длинный ответ. ".repeat(9))).unwrap();
    home.touch(&log, 90);
    assert_eq!(home.pass()[0]["outcome"], "updated");
    let kept: Vec<_> = history::versions(&home.store, &name).into_iter().map(|version| version.text).collect();
    assert_eq!(kept, [own]);
}

#[test]
fn a_chat_in_the_trash_stays_there() {
    let mut home = Home::new();
    home.log(&claude(CHAT), &said("user", "Вопрос"));
    let told = home.pass();
    let name = told[0]["file"].as_str().unwrap();
    fs::rename(home.store.recordings_dir().join(name), home.store.trash_dir().join(name)).unwrap();
    assert!(home.pass().is_empty());
}

#[test]
fn notes_of_older_imports_are_known_by_their_second_line() {
    let mut home = Home::new();
    home.log(&codex(CHAT), &(META.to_string() + &codex_said("user", "Вопрос")));
    let note = home.store.recordings_dir().join("previous.txt");
    fs::write(&note, format!("# Codex — Раньше\n\nСессия Codex {}\n", CHAT.to_uppercase())).unwrap();
    assert!(home.pass().is_empty());
    // What was read is remembered, and forgotten when the note changes.
    let cache = home.store.base_dir().join("Cache/SessionImport/note-headers.json");
    let headers: Value = serde_json::from_slice(&fs::read(&cache).unwrap()).unwrap();
    assert_eq!((&headers["version"], &headers["notes"]["previous.txt"]["session"]), (&json!(1), &json!(CHAT.to_uppercase())));
    fs::write(&note, "# Codex — Раньше\n\nНичья сессия\n").unwrap();
    assert_eq!(home.due()["due"].as_array().unwrap().len(), 1);
    fs::write(&cache, "{").unwrap();
    assert_eq!(home.due()["due"].as_array().unwrap().len(), 1);
}

#[test]
fn codex_says_who_talks_in_its_payload() {
    let mut home = Home::new();
    let service = codex_said("user", "# AGENTS.md instructions\n\nмного");
    let tool = "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"вывод\"}}\n";
    home.log(&codex(CHAT), &(META.to_string() + &service + &codex_said("user", "Настоящий\n вопрос") + tool + &codex_said("assistant", "Ответ")));
    let body = home.one();
    assert_eq!(body, format!("# Codex — Настоящий вопрос\n\nСессия Codex {CHAT}\n\n## Пользователь\n\nНастоящий\n вопрос\n\n## Codex\n\nОтвет\n"));
}

#[test]
fn what_is_no_chat_of_the_user_gives_nothing() {
    let mut home = Home::new();
    let id = |digit: u32| format!("0d3f1c52-5a7e-4b61-9c1d-2f6a8b9c0d1{digit}");
    let run = json!({"type":"user", "cwd":"/work/secretary/runs/r1", "timestamp":"2026-11-05T10:00:00Z", "message":{"role":"user", "content":"Пакет"}});
    home.log(&claude(&id(0)), &run.to_string());
    home.log(&claude(&id(1)), &said("user", "{\"sources\":[]}"));
    home.log(&claude(&id(2)), &said("assistant", "Сам с собой"));
    home.log(&claude(&id(3)), &said("user", "<local-command-stdout>x"));
    home.log(&claude(&id(4)), "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Без даты\"}}");
    home.log(&codex(&id(5)), &(META.replace("\"vscode\"", "{\"subagent\":\"review\"}") + &codex_said("user", "Проверь")));
    let told = home.pass();
    assert_eq!(told, vec![json!({"outcome":"nothing", "is_ignored":true}); 6]);
    assert!(home.pass().is_empty());
    // In braces, but no JSON.
    home.log(&claude(CHAT), &said("user", "\u{feff}{ это мысль в скобках }"));
    assert!(home.one().starts_with("# Claude — { это мысль в скобках }\n"));
    // A log that is gone need not be remembered.
    fs::remove_file(home.dir.path().join(claude(&id(0)))).unwrap();
    assert_eq!(home.due()["gone"], json!([home.dir.path().join(claude(&id(0)))]));
}

#[test]
fn titles_of_claude_and_long_ones() {
    let mut home = Home::new();
    let titles = "{\"aiTitle\":\"Сам\"}\n{\"customTitle\":\"Моё\\nназвание\"}\n{\"aiTitle\":\"Потом\"}\n[1]\n\n";
    home.log(&claude(CHAT), &(titles.to_string() + &said("user", "Вопрос")));
    assert!(home.one().starts_with("# Claude — Моё название\n"));
    assert_eq!(one_line(&format!(" {} б ", "я".repeat(99)), 100), "я".repeat(99) + " ");
    assert_eq!(one_line("a\u{a0}b\u{200b}c\u{2028}d", 100), "a b\u{200b}c d");
}

#[test]
fn a_broken_log_is_refused_and_read_again_later() {
    let mut home = Home::new();
    home.log(&claude(CHAT), &(said("user", "Личное") + "{\"type\":\"us"));
    let told = home.pass();
    assert_eq!(told, [json!({"refused":"line 2 of the log is not valid JSON"})]);
    assert_eq!(home.due()["due"].as_array().unwrap().len(), 1);
}

#[test]
fn a_chat_that_goes_on_while_it_is_read_waits() {
    let home = Home::new();
    let log = home.log(&claude(CHAT), &said("user", "Вопрос"));
    let due = home.due()["due"][0].clone();
    home.touch(&log, 1);
    assert_eq!(home.call("sessions_import", due), json!({"outcome":"changed", "is_ignored":false}));
}

#[test]
fn only_the_logs_of_chats_are_listed() {
    let home = Home::new();
    home.log(&claude(CHAT), "");
    home.log(&format!(".claude/projects/-work/{CHAT}/subagents/{OTHER}.jsonl"), "");
    home.log(&format!(".claude/projects/{OTHER}.jsonl"), "");
    home.log(".claude/projects/-work/notes.jsonl", "");
    home.log(&format!(".claude/projects/-work/.{OTHER}.jsonl"), "");
    home.log(&format!(".codex/archived_sessions/rollout-{OTHER}.jsonl"), "");
    home.log(".codex/sessions/rollout-short.jsonl", "");
    let due = home.due();
    let logs: Vec<_> = due["due"].as_array().unwrap().iter().map(|log| (log["agent"].as_str().unwrap(), log["log"].as_str().unwrap().ends_with(&format!("{OTHER}.jsonl")))).collect();
    assert_eq!(logs, [("codex", true), ("claude", false)]);
    // Both logs of one chat.
    home.log(&codex(OTHER), "");
    assert_eq!(home.due()["due"].as_array().unwrap().len(), 3);
}

#[test]
fn a_written_database_beside_counts_as_the_log() {
    let home = Home::new();
    let log = home.log(".gemini/antigravity/conversations/x.db", "");
    home.touch(&log, 200);
    let beside = home.log(".gemini/antigravity/conversations/x.db-wal", "");
    home.touch(&beside, 5);
    assert!(changed(&log).unwrap() > SystemTime::from(home.now) - Duration::from_secs(400));
}

#[cfg(target_os = "macos")]
#[test]
fn antigravity_is_read_from_its_database() {
    let field = |number: u32, bytes: &[u8]| {
        let key = number << 3 | 2;
        let head = if key < 128 { vec![key as u8] } else { vec![(key & 0x7F | 0x80) as u8, (key >> 7) as u8] };
        [head, vec![bytes.len() as u8], bytes.to_vec()].concat()
    };
    let hex = |bytes: Vec<u8>| bytes.iter().map(|byte| format!("{byte:02X}")).collect::<String>();
    let time = field(5, &field(1, &[0x08, 0x80, 0xE2, 0xCF, 0xD0, 0x06]));
    let user = |text: &str| hex([time.clone(), field(19, &field(2, text.as_bytes()))].concat());
    let agent = |text: &str| hex([time.clone(), field(20, &field(1, text.as_bytes()))].concat());
    let mut home = Home::new();
    let fill = |home: &Home, id: &str, steps: &[(u32, String)]| {
        let file = home.log(&format!(".gemini/antigravity/conversations/{id}.db"), "");
        let rows: Vec<_> = steps.iter().enumerate().map(|(at, (kind, payload))| format!("INSERT INTO steps VALUES ({at}, {kind}, X'{payload}');")).collect();
        let sql = format!("PRAGMA journal_mode=WAL; CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob); {}", rows.concat());
        assert!(Command::new("/usr/bin/sqlite3").arg(&file).arg(sql).output().unwrap().status.success());
        for end in ["-wal", "-shm"] {
            let _ = fs::remove_file(format!("{}{end}", file.display()));
        }
        home.touch(&file, 120);
        file
    };
    fill(&home, CHAT, &[(14, user("Вопрос")), (9, agent("Шаг")), (15, agent("Ответ")), (14, "FF".into())]);
    let body = home.one();
    assert_eq!(body, format!("# Antigravity — Вопрос\n\nСессия Antigravity {CHAT}\n\n## Пользователь\n\nВопрос\n\n## Antigravity\n\nОтвет\n"));
    fill(&home, OTHER, &[(14, user("<voice_instructions> x")), (15, agent("Ответ"))]);
    assert_eq!(home.pass(), [json!({"outcome":"nothing", "is_ignored":true})]);
    home.log(".gemini/antigravity/conversations/1a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d.db", "no database at all, whatever its name says");
    assert_eq!(home.pass(), [json!({"outcome":"nothing", "is_ignored":true})]);
}

#[test]
fn a_broken_log_does_not_hide_a_whole_one_of_the_same_chat() {
    let mut home = Home::new();
    home.log(&claude(CHAT), "{\"type\":\"us");
    home.log(&format!(".claude/projects/-work-moved/{CHAT}.jsonl"), &said("user", "Вопрос"));
    // A third one, cut at its start, gives the chat another date and still no second note.
    home.log(&format!(".claude/projects/-work-other/{CHAT}.jsonl"), &said("user", "Вопрос").replace("10:00", "11:00"));
    let told: Vec<_> = home.pass().iter().map(|told| told["outcome"].clone()).collect();
    assert_eq!(told, [json!(null), json!("saved"), json!("nothing")]);
    assert!(home.ignored.is_empty());
    assert_eq!(home.due()["due"].as_array().unwrap().len(), 0, "the note is newer than all three");
    assert_eq!(texts(&home.store.recordings_dir()).unwrap().len(), 1);
}

/// A program that broke off leaves its last words in the file beside the database.
#[cfg(target_os = "macos")]
#[test]
fn a_database_is_not_read_without_what_stands_beside_it() {
    let home = Home::new();
    let step = |key: [u8; 2], inner: u8, text: &str| {
        let said = [&[inner, text.len() as u8], text.as_bytes()].concat();
        let time = [0x2A, 8, 0x0A, 6, 0x08, 0x80, 0xE2, 0xCF, 0xD0, 0x06];
        [&time[..], &key, &[said.len() as u8], &said].concat().iter().map(|byte| format!("{byte:02X}")).collect::<String>()
    };
    let (user, agent) = (step([0x9A, 0x01], 0x12, "Вопрос"), step([0xA2, 0x01], 0x0A, "Ответ"));
    let log = home.log(&format!(".gemini/antigravity/conversations/{CHAT}.db"), "");
    let live = home.dir.path().join("live.db");
    let script = home.log("script.sql", &format!(
        "PRAGMA journal_mode=WAL;\nCREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob);\n\
         INSERT INTO steps VALUES (0, 14, X'{user}');\nPRAGMA wal_checkpoint(TRUNCATE);\nINSERT INTO steps VALUES (1, 15, X'{agent}');\n\
         .shell cp '{0}' '{1}'\n.shell cp '{0}-wal' '{1}-wal'\n", live.display(), log.display()));
    assert!(Command::new("/usr/bin/sqlite3").arg(&live).stdin(File::open(script).unwrap()).output().unwrap().status.success());
    let beside = PathBuf::from(format!("{}-wal", log.display()));
    assert!(fs::metadata(&beside).unwrap().len() > 0);
    home.touch(&log, 120);
    home.touch(&beside, 120);
    let told = home.call("sessions_import", home.due()["due"][0].clone());
    let is_whole = || home.note(told["file"].as_str().unwrap()).contains("Ответ");
    assert!(told["refused"].is_string() || is_whole(), "{told}: {}", home.note(told["file"].as_str().unwrap()));
}
