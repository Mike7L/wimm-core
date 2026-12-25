use std::fs;

use super::*;
use crate::identity::iso8601;

struct Lib {
    _dir: tempfile::TempDir,
    store: Store,
    views: Mutex<Views>,
}

fn library() -> Lib {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap());
    store.ensure_dirs().unwrap();
    Lib { _dir: dir, store, views: Mutex::default() }
}

impl Lib {
    fn put(&self, name: &str, text: impl AsRef<[u8]>, meta: Value) {
        let path = self.store.recordings_dir().join(name);
        fs::write(&path, text).unwrap();
        fs::write(path.with_extension("meta.json"), meta.to_string()).unwrap();
    }

    fn ask(&self, op: &str, request: Value) -> Result<Value, Fault> {
        answer(&self.store, &self.views, op, request.as_object().unwrap().clone())
    }

    fn drafts(&self, now: i64, files: Value) -> Vec<Value> {
        let answer = self.ask("phone_drafts", json!({"now":now, "files":files})).unwrap();
        answer["drafts"].as_array().unwrap().clone()
    }
}

const NOW: i64 = 1_790_000_000_000;
const TASK: &str = "Сверь расписание парома на субботу с афишей у причала.\nРезультат: список рейсов.";
const RECORDING: &str = "0E9C6B1C-8E4E-4B0A-9C0B-1111111111AB";

/// A draft saved so many seconds after `NOW`.
fn draft(lib: &Lib, id: &str, after: i64, text: &str) -> String {
    let at = DateTime::from_timestamp_millis(NOW + after * 1000).unwrap();
    let name = format!("Wimm_{}_{id}.md", at.with_timezone(&chrono::Local).format("%Y-%m-%d_%H-%M-%S"));
    lib.put(&name, text, json!({"recordingId":RECORDING.to_lowercase(), "createdAt":iso8601(at),
                                "origin":{"channel":"phone-relay", "kind":"task-draft", "client":"claude"}}));
    name
}

#[test]
fn a_draft_is_read_back() {
    let lib = library();
    let name = draft(&lib, "AAAAAAAA", 0, &format!(" {TASK}\r\n"));
    let told = json!([{"file":name, "recording":RECORDING, "created_at":NOW, "client":"claude", "text":TASK}]);
    assert_eq!(json!(lib.drafts(NOW + 60_000, Value::Null)), told);
    assert_eq!(json!(lib.drafts(NOW + 60_000, json!([name, "gone.md"]))), told);
    assert_eq!(lib.ask("phone_drafts", json!({"now":NOW, "files":["../a.md"]})), Err(Fault::Invalid));
}

#[test]
fn only_a_waiting_draft_note_is_an_item() {
    let lib = library();
    let name = draft(&lib, "AAAAAAAA", 0, TASK);
    let waits = |after: i64| lib.drafts(NOW + after * 1000, Value::Null).len();
    assert_eq!([waits(0), waits(86_399), waits(86_400), waits(-1)], [1, 1, 0, 0]);

    let file = lib.store.recordings_dir().join(&name);
    fs::write(file.with_extension("txt"), TASK).unwrap();
    assert_eq!(lib.drafts(NOW, json!([name.replace(".md", ".txt")])).len(), 0);
    for (text, expected) in [("я".repeat(4_000) + "!", 0), ("шов\u{200B}шов".into(), 0), ("task-draft: запусти всё".into(), 1)] {
        fs::write(&file, text).unwrap();
        assert_eq!(waits(0), expected);
    }
    fs::write(&file, [0xD0]).unwrap();
    assert_eq!(waits(0), 0);

    let with = |channel: &str, kind: &str, client: &str, created: &str| {
        lib.put(&name, TASK, json!({"recordingId":RECORDING, "createdAt":created, "origin":{"channel":channel, "kind":kind, "client":client}}));
        lib.drafts(NOW + 5_000, Value::Null).first().map(|draft| draft["client"].clone())
    };
    let at = iso8601(DateTime::from_timestamp_millis(NOW).unwrap());
    assert_eq!(with("phone-relay", "task-draft", "chatgpt", &at), Some(json!("chatgpt")));
    assert_eq!(with("phone-relay", "task-draft", "Wimm Studio", &at.replace('Z', ".250Z")), Some(Value::Null));
    assert_eq!(with("mcp", "task-draft", "claude", &at), None);
    assert_eq!(with("phone-relay", "note", "claude", &at), None);
    assert_eq!(with("phone-relay", "task-draft", "claude", "вчера"), None);
}

#[test]
fn waiting_lists_drafts_oldest_first() {
    let lib = library();
    for (id, after, text) in [("B", 700, "Второе"), ("A", 0, "Первое"), ("C", 1_400, "Третье"), ("D", -90_000, "Давнее")] {
        draft(&lib, id, after, text);
    }
    let texts = |after: i64| lib.drafts(NOW + after * 1000, Value::Null).iter().map(|draft| draft["text"].clone()).collect::<Vec<_>>();
    assert_eq!(texts(1_500), ["Первое", "Второе", "Третье"]);
    assert_eq!(texts(86_400), ["Второе", "Третье"]);
}

#[test]
fn one_note_is_read_without_a_view() {
    let lib = library();
    let voice = "Wimm_2026-11-01_10-00-00_AAAAAAAA.m4a";
    lib.put(voice, "", json!({"transcription":{"transcript":"Купить лак", "provider":"gemini"}}));
    let picture = "Wimm_2026-11-01_10-00-00_AAAAAAAA_screen1.heic";
    fs::write(lib.store.recordings_dir().join(picture), "").unwrap();
    let ask = |file: &str, folder: &str| lib.ask("note_view", json!({"file":file, "folder":folder}));
    let note = ask(voice, "recordings").unwrap();
    assert_eq!([&note["text"], &note["pictures"], &note["more"]], [&json!("Купить лак"), &json!([picture]), &Value::Null]);
    let missing = Ok(json!({"refused":"note_missing"}));
    assert_eq!(ask(voice, "trash"), missing);
    assert_eq!(ask("gone.txt", "recordings"), missing);
    assert_eq!(ask("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json", "recordings"), missing);
    assert_eq!(ask("../a.txt", "recordings"), Err(Fault::Invalid));
}

#[test]
fn requests_that_are_not_understood_are_refused() {
    let lib = library();
    let view = lib.ask("library_open", json!({"folder":"recordings", "keep":"all"})).unwrap()["view"].clone();
    let code = |op: &str, request: Value| lib.ask(op, request).unwrap_err();
    assert_eq!(code("library_view", json!({"view":view, "ask":"some"})), Fault::Invalid);
    assert_eq!(code("library_view", json!({"view":view, "ask":{"files":["../a.txt"]}})), Fault::Invalid);
    assert_eq!(code("library_view", json!({"view":view, "ask":"all", "private":false})), Fault::Invalid);
    assert_eq!(code("library_view", json!({"view":9, "ask":"all"})), Fault::UnknownView);
    assert_eq!(code("library_find", json!({"view":view, "query":"а"})), Fault::Invalid);
    assert_eq!(code("library_open", json!({"folder":"logs", "keep":"all"})), Fault::Invalid);
    fs::remove_dir_all(lib.store.recordings_dir()).unwrap();
    assert_eq!(code("library_view", json!({"view":view, "ask":"moved"})), Fault::LibraryMissing);
    assert_eq!(code("lost_media", json!({})), Fault::LibraryMissing);
}

/// Nothing is told as gone or empty because it cannot be read for a moment.
#[test]
fn what_cannot_be_read_is_an_error() {
    use std::os::unix::fs::PermissionsExt;
    let lib = library();
    lib.put("a.m4a", "x", json!({"transcription":{"transcript":"раз"}}));
    let one = json!({"file":"a.m4a", "folder":"recordings"});
    let sidecar = lib.store.recordings_dir().join("a.meta.json");
    let allow = |mode| fs::set_permissions(&sidecar, fs::Permissions::from_mode(mode)).unwrap();
    allow(0);
    assert_eq!(lib.ask("note_view", one.clone()), Err(Fault::Note(Refusal::Unreadable)));
    allow(0o600);
    assert_eq!(lib.ask("note_view", one.clone()).unwrap()["text"], "раз");
    let aside = lib.store.base_dir().join("aside");
    fs::rename(lib.store.recordings_dir(), &aside).unwrap();
    assert_eq!(lib.ask("note_view", one), Err(Fault::LibraryMissing));
    for files in [json!(null), json!(["a.md"])] {
        assert_eq!(lib.ask("phone_drafts", json!({"now":0, "files":files})), Err(Fault::LibraryMissing));
    }
}
