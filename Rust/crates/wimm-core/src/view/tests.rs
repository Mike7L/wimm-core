use super::*;
use crate::evidence::Object;
use crate::runs::needs_file_run;

const VOICE: &str = "Wimm_2026-11-01_10-00-00_AAAAAAAA.m4a";
const TYPED: &str = "Wimm_2026-11-02_10-00-00_BBBBBBBB.txt";

struct Lib {
    _dir: tempfile::TempDir,
    store: Store,
}

fn library() -> Lib {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap());
    store.ensure_dirs().unwrap();
    Lib { _dir: dir, store }
}

impl Lib {
    /// `bytes` in the file, and `meta` beside it unless it is null.
    fn put(&self, name: &str, bytes: impl AsRef<[u8]>, meta: Value) {
        let path = self.store.recordings_dir().join(name);
        fs::write(&path, bytes).unwrap();
        if !meta.is_null() {
            fs::write(path.with_extension("meta.json"), meta.to_string()).unwrap();
        }
    }

    fn note(&self, name: &str, more: bool) -> Value {
        note(&self.store, &self.store.recordings_dir().join(name), &[], more).unwrap()
    }

    fn reading(&self, name: &str, wanted: Wanted) -> Reading {
        let path = self.store.recordings_dir().join(name);
        read(&path, &NoteFile::of(path.clone()), wanted)
    }

    fn face(&self, name: &str) -> Face {
        self.reading(name, Wanted::default()).face.unwrap()
    }

    /// The note of one recording or typed file; its row must say the same.
    fn one(&self, name: &str, bytes: impl AsRef<[u8]>, meta: Value) -> Value {
        self.put(name, bytes, meta);
        let (note, face) = (self.note(name, false), self.face(name));
        for wanted in [Wanted::default(), Wanted { folded: true, trashed_at: false }] {
            let read = self.reading(name, wanted);
            let row = read.face.unwrap();
            assert_eq!(json!([row.preview, row.heading, row.state, row.duration, row.sidecar, read.date]),
                       json!([note["preview"], note["head"], note["state"], note["duration"], note["sidecar"], note["date"]]));
            assert_eq!((row.minutes, row.needs_run, row.is_chat), (face.minutes, face.needs_run, face.is_chat));
        }
        note
    }
}

fn picked(note: &Value, keys: &[&str]) -> Value {
    keys.iter().map(|key| note[key].clone()).collect()
}

const TEXTS: [&str; 6] = ["state", "shown", "text", "refined", "live", "transcript"];

#[test]
fn a_recording_shows_its_card_then_its_transcript_then_what_was_heard() {
    let lib = library();
    let shows = |meta: Value| picked(&lib.one(VOICE, "sound", meta), &TEXTS);
    assert_eq!(shows(json!({"transcription":{"transcript":" Купить лак ", "localTranscript":"купить лак", "provider":"gemini"},
                            "noteCard":{"refined_text":" Купить лак. "}})),
               json!(["text", "refined", "Купить лак", " Купить лак. ", "купить лак", "cloud"]));
    // An empty card hides nothing.
    assert_eq!(shows(json!({"transcription":{"transcript":"Купить лак", "provider":"parakeet"}, "noteCard":{"refined_text":" "}})),
               json!(["text", "text", "Купить лак", null, null, "local"]));
    // One key of a wrong type takes nothing else with it.
    assert_eq!(shows(json!({"transcription":{"transcript":"Да", "provider":"test"}, "noteCard":{"title":5, "refined_text":"Да!"}})),
               json!(["text", "refined", "Да", "Да!", null, "other"]));
    assert_eq!(shows(json!({"transcription":{"localTranscript":"слышно"}})), json!(["text", "live", null, null, "слышно", "live"]));
    assert_eq!(shows(json!({"transcription":{"transcript":"Transcription failed", "localTranscript":"слышно"}})),
               json!(["text", "live", null, null, "слышно", "live"]));
    // Copied, or written by an old iPhone: no file run has read it.
    assert_eq!(shows(json!({"transcription":{"transcript":"слышно", "localTranscript":"слышно"}})),
               json!(["text", "text", "слышно", null, null, "live"]));
    assert_eq!(shows(json!({"transcription":"слышно"})), json!(["text", "text", "слышно", null, null, "live"]));
}

#[test]
fn a_recording_without_a_text_says_why() {
    let lib = library();
    let state = |meta: Value| {
        let note = lib.one(VOICE, "sound", meta);
        assert_eq!(picked(&note, &["shown", "text", "preview", "is_insertable"]), json!([null, null, null, false]));
        note["state"].as_str().unwrap().to_string()
    };
    assert_eq!(state(Value::Null), "failed");
    assert_eq!(state(json!({"transcription":{"transcript":"Transcription failed (timeout)"}})), "failed");
    assert_eq!(state(json!({"transcription":{"speechStatus":"noSpeech", "localTranscript":"угу"}})), "no_speech");
    assert_eq!(state(json!({"transcription":{"speechStatus":"no_speech", "transcript":"No speech detected"}})), "no_speech");
    assert_eq!(state(json!({"transcription":{"transcript":"[[NO_SPEECH]]"}})), "no_speech");
    assert_eq!(state(json!({"isStreamingSkipped":true})), "skipped");
    assert_eq!(state(json!({"streamingSkipReason":"quiet"})), "skipped");
    fs::remove_file(lib.store.recordings_dir().join(VOICE)).unwrap();
    // A transcript made later counts more than the gate.
    assert_eq!(lib.one(VOICE, "sound", json!({"isStreamingSkipped":true, "transcription":{"transcript":"Да"}}))["state"], "text");
    assert_eq!(lib.one("a.png", "x", Value::Null)["state"], "no_text");
    assert_eq!(lib.one("b.pdf", "x", json!({"document":{"text":"Договор"}}))["text"], "Договор");
    assert_eq!(lib.one("c.png", "x", json!({"transcription":{"transcript":"No text recognized"}}))["state"], "no_text");
}

#[test]
fn a_typed_note_is_its_file() {
    let lib = library();
    let text = |bytes: &[u8], meta: Value| picked(&lib.one(TYPED, bytes, meta), &TEXTS[..4]);
    assert_eq!(text("\u{FEFF}Чай \u{200B}\n".as_bytes(), json!({"transcription":"копия"})), json!(["text", "text", "Чай", null]));
    assert_eq!(text(b" \n", json!({})), json!(["no_text", null, null, null]));
    assert_eq!(text(b" \n", json!({"noteCard":{"refined_text":"Правка"}})), json!(["text", "refined", null, "Правка"]));

    // The card of a long shared file holds its beginning, until somebody edits it.
    let copy = |edited: Value| json!({"noteCard":{"refined_text":"Длинный ", "refined_edited_at":edited}});
    assert_eq!(text("Длинный текст".as_bytes(), copy(Value::Null)), json!(["text", "text", "Длинный текст", null]));
    assert_eq!(text("Длинный текст".as_bytes(), copy(json!(800000000.0))), json!(["text", "refined", "Длинный текст", "Длинный "]));

    // Never its readable parts: an editor would save them over the rest.
    assert_eq!(text(b"\xD0 \xFF", json!({})), json!(["unreadable", null, null, null]));
    assert_eq!(text(b"\xD0 \xFF", json!({"document":{"text":"копия"}})), json!(["unreadable", "text", "копия", null]));
    let note = lib.note(TYPED, true);
    assert_eq!(picked(&note, &["typed", "is_insertable"]), json!([null, false]));
}

/// They go back to `note_edit` as what the editor saw.
#[test]
fn an_editor_gets_the_texts_as_they_are_stored() {
    let lib = library();
    lib.put(TYPED, "\u{FEFF} Чай\n", json!({"noteCard":{"refined_text":" Чай\n", "refined_edited_at":1.5}}));
    let note = lib.note(TYPED, true);
    assert_eq!(picked(&note, &["typed", "refined", "text", "edited_at"]), json!([" Чай\n", " Чай\n", "Чай", 978307201500i64]));
    lib.put(TYPED, " \n", json!({"noteCard":{"refined_text":" "}}));
    assert_eq!(picked(&lib.note(TYPED, true), &["typed", "refined"]), json!([" \n", " "]));
    assert_eq!(picked(&lib.note(TYPED, false), &["typed", "refined", "more"]), json!([null, null, null]));
}

#[test]
fn a_preview_is_one_line_of_120_characters() {
    let family = "👨\u{200D}👩\u{200D}👧";
    assert_eq!(preview(" \n"), None);
    assert_eq!(preview(" Да,\r\n\tнет  "), Some("Да, нет".into()));
    assert_eq!(preview(&"я".repeat(120)), Some("я".repeat(120)));
    assert_eq!(preview(&"й".repeat(121)), Some("й".repeat(120) + "…"));
    assert_eq!(preview(&family.repeat(121)), Some(family.repeat(120) + "…"));
    // The accent after the 120th belongs to it.
    let accented = "я".repeat(119) + "и\u{306}";
    assert_eq!((preview(&accented), preview(&(accented.clone() + "!"))), (Some(accented.clone()), Some(accented + "…")));
    for status in ["Transcription failed (err: 5)", "no speech detected", "[[NO_SPEECH]]", "No text recognized"] {
        assert_eq!(preview(status), None);
    }
    assert_eq!(preview("No speech detected yesterday"), Some("No speech detected yesterday".into()));
    // What is kept of a text gives the same as the text.
    for text in [&"й🇩🇪 ".repeat(90), &"# Длинный заголовок ".repeat(20), "## План\nЧай", &family.repeat(121)] {
        let (start, exact) = (Start::keep(text).unwrap(), Exact::keep(text).unwrap());
        let shown = preview(exact.as_str()).unwrap();
        assert_eq!(preview(start.as_str()).as_ref(), Some(&shown));
        assert_eq!(heading(start.as_str(), &shown), heading(exact.as_str(), &shown));
        assert_eq!((start.characters(), exact.characters()), [swift_trim(text).graphemes(true).count(); 2].into());
        assert!(start.begins(&format!("{}!", swift_trim(text))) && !start.begins("й"));
    }
}

#[test]
fn characters_are_counted_piece_by_piece_as_swift_counts_them() {
    let parts = ["я", "a", " ", "\n", "\r\n", "\r", "→", "👨\u{200D}👩", "🇩🇪", "🇩", "\u{306}", "и\u{306}", "\u{200D}", "\u{600}", "©", "\u{FE0F}",
                 "가", "\u{1100}", "\u{1161}", "क\u{94D}", "ष", "❤", "―", "\u{AD}", "─"];
    // Every three of them in a row, with what stands alone before and after.
    for at in 0..parts.len().pow(3) {
        let [a, b, c] = [1, parts.len(), parts.len().pow(2)].map(|step| parts[at / step % parts.len()]);
        for text in [format!("{a}{b}{c}"), format!("да {a}{b}{c}, нет {c}{a}")] {
            assert_eq!(characters(&text), text.graphemes(true).count(), "{text:?}");
        }
    }
    assert_eq!(characters(""), 0);
}

#[test]
fn a_heading_is_marked_by_its_length() {
    let length = |text: &str| preview(text).map_or(0, |preview| heading(text, &preview));
    assert_eq!(length("# План на день\nКупить чай"), 14);
    assert_eq!(length("###### Да"), 9);
    assert_eq!(length("####### Да"), 0);
    assert_eq!(length("#тег и текст"), 0);
    assert_eq!(length("#\nтекст"), 0);
    assert_eq!(length("План"), 0);
    // Cut by the preview.
    assert_eq!(length(&format!("# {}", "я".repeat(200))), 120);
}

#[test]
fn minutes_are_heard_or_read() {
    let lib = library();
    let minutes = |name: &str, text: &str, meta: Value| {
        lib.put(name, text, meta);
        lib.face(name).minutes
    };
    assert_eq!(minutes(VOICE, "", json!({"duration":90, "transcription":{"audioDurationSec":600}})), 1.5);
    assert_eq!(minutes(VOICE, "", json!({"duration":2})), 10.0 / 60.0);
    assert_eq!(minutes(VOICE, "", json!({"transcription":{"transcript":"я".repeat(1400)}})), 2.0);
    // Two code points, one character.
    assert_eq!(minutes(TYPED, &"и\u{306}".repeat(1400), json!({})), 2.0);
    assert_eq!(minutes("a.png", "", json!({})), 10.0 / 60.0);
}

/// `awaits_file_run` gets its facts from the stream here, and from the whole sidecar there.
#[test]
fn a_row_needs_a_run_when_the_queue_says_so() {
    let lib = library();
    let runs = |runs: Value| json!({"transcription":{"localTranscript":"слышно", "previousRuns":runs}});
    let cases = [
        json!({}), json!({"duration":0.5}), json!({"duration":5}), json!({"transcription":"слышно"}), json!({"transcription":7}),
        json!({"transcription":{"transcript":"Да"}}), json!({"transcription":{"transcript":"Да", "localTranscript":"Да"}}),
        json!({"transcription":{"transcript":"Да", "localTranscript":" Да\n", "provider":null}}),
        json!({"transcription":{"transcript":"Да", "localTranscript":"Да", "provider":"gemini"}}),
        json!({"transcription":{"speechStatus":"no_speech"}}), json!({"transcription":{"speechStatus":"noSpeech"}}),
        json!({"transcription":{"speechStatus":" no_speech "}}), json!({"transcription":{"transcript":"мой", "localTranscript":"мои\u{306}"}}),
        runs(json!([{"transcript":"Было"}])), runs(json!([{"text":"Было"}])), runs(json!([{"text":" "}, {}])),
        runs(json!([{"text":"Было"}, 5])), runs(json!({"text":"Было"})), runs(json!("Было")), runs(json!(null)),
        json!({"duration":"0.5"}), json!({"duration":"5"}), json!({"duration":true}), runs(json!([{"text":"\u{FEFF} \u{200B}"}])),
    ];
    let mut needed = 0;
    for meta in cases {
        for name in [VOICE, "Wimm_2026-11-01_10-00-00_AAAAAAAA_micro.m4a", "a.png"] {
            lib.put(name, "", meta.clone());
            let fields: Object = meta.as_object().unwrap().clone();
            let expected = needs_file_run(Path::new(name), &fields);
            needed += usize::from(expected);
            assert_eq!(lib.face(name).needs_run, expected, "{name} {meta}");
        }
    }
    assert_eq!(needed, 16);
}

#[test]
fn only_a_text_that_somebody_wants_can_be_pasted() {
    let lib = library();
    let pasted = |refined: &str| {
        lib.one(VOICE, "", json!({"transcription":{"transcript":"Да"}, "noteCard":{"refined_text":refined}}))["is_insertable"].clone()
    };
    assert_eq!(pasted("Да."), true);
    assert_eq!(pasted("Transcription failed: 500"), false);
    assert_eq!(pasted("No speech detected"), false);
}

#[test]
fn a_chat_is_known_by_its_origin_or_its_first_lines() {
    let lib = library();
    let is_chat = |name: &str, text: &str, meta: Value| {
        lib.put(name, text, meta);
        lib.face(name).is_chat
    };
    let header = "# Чат\n\nСессия Codex 0E9C6B1C-8E4E-4B0A-9C0B-111111111111\nтекст";
    assert!(is_chat(TYPED, "x", json!({"origin":{"source":"studio-session-import"}})));
    assert!(is_chat(TYPED, header, json!({})));
    assert!(!is_chat("a.md", header, json!({})));
    assert!(!is_chat(TYPED, &header.replace("Codex", "Чужой"), json!({})));
    assert!(!is_chat(VOICE, "x", json!({"origin":{"source":"studio-session-import"}})));
}

#[test]
fn a_large_sidecar_is_read_as_the_small_ones() {
    let lib = library();
    let words = "Слово ".repeat(400_000);
    lib.one(VOICE, "", json!({"transcription":{"transcript":words, "raw":words}, "noteCard":{"refined_text":words}}));
    assert!(fs::metadata(lib.store.recordings_dir().join(VOICE).with_extension("meta.json")).unwrap().len() > STREAMED_SIDECAR);
}

#[test]
fn the_origin_names_device_and_microphone() {
    let lib = library();
    let origin = |name: &str, meta: Value| lib.one(name, "", meta)["origin"].clone();
    assert_eq!(origin(VOICE, json!({"origin":{"platform":"iPhone", "device":"iPhone16,1"}, "audioInput":{"name":"AirPods"}})),
               "iPhone · iPhone16,1 · AirPods");
    assert_eq!(origin(VOICE, json!({"origin":{"platform":"Mac", "device":"Mac"}})), "Mac");
    assert_eq!(origin(VOICE, json!({"audioInput":{"name":" "}})), Value::Null);
    assert_eq!(origin("recording_2026-11-01T10-00-00Z.m4a", Value::Null), "iPhone");
}

#[test]
fn an_open_note_has_every_reading_of_it() {
    let lib = library();
    lib.put(VOICE, "", json!({
        "addedAt":"2026-11-03T10:00:00Z",
        "location":{"latitude":55.5, "longitude":37.25, "accuracy":12, "source":"media", "fixedAt":"2026-11-01T09:00:00Z"},
        "audioInput":{"name":"AirPods"},
        "shareSource":{"app":"Safari", "url":"https://example.com/a", "date":"2026-10-01T10:00:00Z", "dateBasis":"file"},
        "document":{"text":"Договор", "textProvider":"pdfkit"}, "ocr":{"text":"С экрана", "source":"screenshot"},
        "transcription":{
            "transcript":"Второй", "provider":"gemini", "model":"m-1", "startedAt":"2026-11-02T10:00:00Z", "localTranscript":"слышно",
            "previousRuns":[{"transcript":"Нулевой", "provider":"openrouter"},
                            {"transcript":"Первый", "provider":"parakeet", "replacedAt":"2026-11-02T09:00:00Z"}],
            "speakerTurns":{"speakers":2, "engine":"e-1", "createdAt":"2026-11-02T11:00:00Z",
                            "turns":[{"speaker":1, "start":0, "end":1.5, "text":"Да"}, {"speaker":2, "start":2, "end":3, "text":"Нет"}],
                            "voices":[{"voice":1, "card":"P003", "score":0.8, "windows":4}, {"voice":2, "card":"Пётр"}]}}
    }));
    let more = lib.note(VOICE, true)["more"].clone();
    let kinds: Vec<Value> = more["variants"].as_array().unwrap().iter()
        .map(|run| picked(run, &["id", "kind", "text", "provider", "date", "is_current"])).collect();
    assert_eq!(json!(kinds), json!([
        ["realtime", "realtime", "слышно", null, null, false],
        ["speakers", "speakers", null, "parakeet", 1793617200000i64, false],
        ["local", "local", "Первый", "parakeet", 1793610000000i64, false],
        ["cloud", "cloud", "Второй", "gemini", 1793613600000i64, true],
        ["previous-0", "previous", "Нулевой", "openrouter", null, false],
        ["previous-2", "previous", "Договор", "pdfkit", null, false],
    ]));
    assert_eq!(more["speakers"], json!({"speakers":2,
        "turns":[{"speaker":1, "start":0.0, "end":1.5, "text":"Да"}, {"speaker":2, "start":2.0, "end":3.0, "text":"Нет"}],
        "voices":[{"voice":1, "card":"P003", "score":0.8}, {"voice":2, "card":null, "score":null}]}));
    assert_eq!(more["place"], json!({"latitude":55.5, "longitude":37.25, "accuracy":12.0, "source":"media", "fixed_at":1793523600000i64}));
    assert_eq!(picked(&more, &["document_text", "ocr_text", "added_at", "microphone"]), json!(["Договор", "С экрана", 1793700000000i64, "AirPods"]));
    assert_eq!(more["share"], json!({"app":"Safari", "url":"https://example.com/a", "file_name":null, "title":null,
                                     "date":1790848800000i64, "date_basis":"file", "shared_at":null}));

    // One whose maker nobody knows, and the copy of an old iPhone.
    let ids = |meta: Value| {
        lib.put(VOICE, "", meta);
        let more = lib.note(VOICE, true)["more"].clone();
        more["variants"].as_array().unwrap().iter().map(|run| format!("{} {}", run["id"], run["is_current"]).replace('"', "")).collect::<Vec<_>>()
    };
    assert_eq!(ids(json!({"transcription":{"transcript":"Да", "provider":"test"}})), ["current true"]);
    assert_eq!(ids(json!({"transcription":"Да"})), ["realtime true"]);
    assert_eq!(ids(json!({})), [""; 0]);
}

/// Another reader is stricter than the one of the texts: what is shown must be there all the same.
#[test]
fn the_shown_text_is_there_in_a_sidecar_that_is_not_quite_json() {
    let lib = library();
    for (name, broken) in [(VOICE, "1e999"), (TYPED, r#""\ud83d""#)] {
        lib.put(name, "Чай", Value::Null);
        let sidecar = lib.store.recordings_dir().join(name).with_extension("meta.json");
        fs::write(sidecar, format!(r#"{{"noteCard":{{"refined_text":" Правка\n"}}, "future":{broken}}}"#)).unwrap();
        for more in [false, true] {
            assert_eq!(picked(&lib.note(name, more), &["state", "shown", "refined"]), json!(["text", "refined", " Правка\n"]), "{name} {more}");
        }
    }
}

#[test]
fn an_edit_from_what_was_shown_is_taken() {
    let lib = library();
    let texts = ["\u{FEFF}Чай\r\n\0\t ", "\u{FEFF}\u{FEFF}Чай", "и\u{306}й \u{200B}", "", " \n", "\u{2028}\u{85}x\u{301}", "👨\u{200D}👩\u{200D}👧\u{E000}\u{10FFFF}"];
    for typed in texts {
        for refined in texts {
            lib.put(TYPED, typed, json!({"noteCard":{"refined_text":refined, "refined_edited_at":1}}));
            let note = lib.note(TYPED, true);
            assert_eq!(picked(&note, &["typed", "refined"]), json!([crate::letters::without_bom(typed), crate::letters::without_bom(refined)]));
            let edit = json!({"file":TYPED, "text":"Новое", "refined_was":note["refined"], "typed_was":note["typed"], "title":"", "summary":"",
                              "retitle":false, "edited_at":2.0});
            let saved = crate::note_edit::edit(&lib.store, serde_json::from_value(edit).unwrap());
            assert_eq!(saved, Ok(json!({"is_file_behind":false})), "{typed:?} {refined:?}");
        }
    }
}
