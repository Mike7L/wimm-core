use std::fs;

use chrono::TimeZone;

use super::*;

struct Library {
    _dir: tempfile::TempDir,
    store: Store,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        Library { _dir: dir, store }
    }

    fn add(&self, name: &str, meta: Value) {
        self.file(name);
        self.file_with(&format!("{}.meta.json", file_base(Path::new(name))), &meta.to_string());
    }

    fn file(&self, name: &str) {
        self.file_with(name, "x");
    }

    fn file_with(&self, name: &str, text: &str) {
        fs::write(self.store.recordings_dir().join(name), text).unwrap();
    }

    fn choose(&self, request: Value) -> Value {
        choose(&self.store, serde_json::from_value(request).unwrap(), now()).unwrap()
    }
}

fn now() -> DateTime<Local> {
    Local.with_ymd_and_hms(2026, 12, 20, 12, 0, 0).unwrap()
}

#[test]
fn recordings_without_a_file_run_are_chosen() {
    let library = Library::new();
    let live = json!({"transcription":{"localTranscript":"живой текст", "transcript":"живой текст"}});
    library.add("Wimm_2026-12-19_10-00-00_BBBBBBBB.m4a", live);
    library.file("Wimm_2026-12-18_10-00-00_AAAAAAAA.m4a");
    library.file("Wimm_2026-12-18_10-00-00_AAAAAAAA_mini.m4a");
    library.add("Wimm_2026-12-17_10-00-00_CCCCCCCC.m4a", json!({"transcription":{"transcript":"готово", "provider":"parakeet"}}));
    library.add("Wimm_2026-12-17_11-00-00_CCCCCCCC.m4a", json!({"transcription":{"speechStatus":"no_speech"}}));
    library.file("Wimm_2026-12-06_11-59-59_DDDDDDDD.m4a");
    library.file("Wimm_2026-12-06_12-00-00_EEEEEEEE.m4a");
    library.file("Wimm_2026-12-20_11-57-01_FFFFFFFF.m4a");
    library.file("Wimm_2026-12-20_11-57-00_ABABABAB.m4a");
    library.file("Wimm_2026-12-20_11-00-00_ACACACAC.m4a");
    library.file("recording_2026-12-19T10-00-00Z.m4a");
    library.file("Wimm_2026-12-19_10-00-00_ADADADAD.txt");
    library.file("Wimm_2026-12-19_12-00-00_BROKEN00.m4a");
    library.file_with("Wimm_2026-12-19_12-00-00_BROKEN00.meta.json", "{");
    let chosen = library.choose(json!({"what":"transcripts", "active":"Wimm_2026-12-20_11-00-00_ACACACAC.m4a"}));
    assert_eq!(chosen, json!({"files":[
        "Wimm_2026-12-06_12-00-00_EEEEEEEE.m4a", "Wimm_2026-12-18_10-00-00_AAAAAAAA.m4a",
        "Wimm_2026-12-19_10-00-00_BBBBBBBB.m4a", "Wimm_2026-12-20_11-57-00_ABABABAB.m4a",
    ]}));
    // One that came from another device is finished.
    let given = json!({"what":"transcripts", "files":["Wimm_2026-12-20_11-57-01_FFFFFFFF.m4a", "Wimm_2026-12-06_11-59-59_DDDDDDDD.m4a"]});
    assert_eq!(library.choose(given), json!({"files":["Wimm_2026-12-20_11-57-01_FFFFFFFF.m4a"]}));
}

#[test]
fn what_was_in_the_queue_is_not_asked_for_again() {
    let library = Library::new();
    let name = "Wimm_2026-12-19_10-00-00_BBBBBBBB.m4a";
    library.file(name);
    let queue = marks_file(&library.store);
    let failed = json!({"schema":"RetranscriptionQueue@v1", "entries":[{
        "file":format!("/elsewhere/Recordings/{name}"), "noteId":"N", "model":"parakeet:ultra", "analyze":false,
        "requestedAt":"2026-12-19T10:00:00Z", "state":"failed", "outcome":"нет",
    }]});
    fs::write(&queue, failed.to_string()).unwrap();
    assert_eq!(library.choose(json!({"what":"transcripts"})), json!({"files":[]}));
    fs::write(&queue, "{").unwrap();
    assert!(library.choose(json!({"what":"transcripts"}))["refused"].is_string());
}

fn marks_file(store: &Store) -> std::path::PathBuf {
    let folder = crate::marks::directory(store);
    fs::create_dir_all(&folder).unwrap();
    folder.join("retranscription-queue.json")
}

#[test]
fn pictures_that_nobody_read_are_chosen() {
    let library = Library::new();
    library.file("Wimm_2026-12-18_10-00-00_AAAAAAAA.png");
    library.add("Wimm_2026-12-19_10-00-00_BBBBBBBB.JPG", json!({"transcription":{"transcript":" Фото "}, "document":{"text":"Screenshot"}}));
    library.add("Wimm_2026-12-19_11-00-00_BBBBBBBB.png", json!({"transcription":"подпись"}));
    library.add("Wimm_2026-12-19_12-00-00_BBBBBBBB.png", json!({"ocr":{"text":""}}));
    library.add("Wimm_2026-12-19_13-00-00_BBBBBBBB.png", json!({"document":{"text":"Счёт"}}));
    // The screenshot of a recording is no note.
    library.file("Wimm_2026-12-19_14-00-00_CCCCCCCC.m4a");
    library.file("Wimm_2026-12-19_14-00-00_CCCCCCCC.heic");
    library.file("Wimm_2026-12-01_10-00-00_DDDDDDDD.png");
    library.file("Wimm_2026-12-19_15-00-00_EEEEEEEE.pdf");
    assert_eq!(library.choose(json!({"what":"pictures"})), json!({"files":[
        "Wimm_2026-12-19_10-00-00_BBBBBBBB.JPG", "Wimm_2026-12-18_10-00-00_AAAAAAAA.png",
    ]}));
    let given = json!({"what":"pictures", "files":["Wimm_2026-12-01_10-00-00_DDDDDDDD.png", "Wimm_2026-12-19_12-00-00_BBBBBBBB.png"]});
    assert_eq!(library.choose(given), json!({"files":["Wimm_2026-12-01_10-00-00_DDDDDDDD.png"]}));
}

#[test]
fn no_library_has_nothing_to_catch_up() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    for what in ["transcripts", "pictures"] {
        let asked = serde_json::from_value(json!({"what":what})).unwrap();
        assert_eq!(choose(&store, asked, now()).unwrap(), json!({"files":[]}));
    }
}
