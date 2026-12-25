use super::*;
use crate::sidecar::read;
use std::fs;

const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4.m4a";

fn note(file: &str, meta: Value) -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    store.ensure_dirs().unwrap();
    let path = store.recordings_dir().join(file);
    fs::write(&path, "x").unwrap();
    fs::write(sidecar_path(&path), meta.to_string()).unwrap();
    (dir, store)
}

fn ask(store: &Store, file: &str, change: Value) -> Result<Value, Refusal> {
    let asked = serde_json::from_value(json!({"file":file, "change":change})).unwrap();
    super::change(store, asked, "2026-12-25T05:00:00+01:00".parse().unwrap())
}

fn meta(store: &Store, file: &str) -> Value {
    Value::Object(read(&sidecar_path(&store.recordings_dir().join(file))).unwrap())
}

fn run(text: &str, provider: &str) -> Value {
    json!({"kind":"run", "provider":provider, "model":"m", "started_at":"2026-12-25T04:00:00Z", "elapsed_ms":12, "text":text,
        "is_silence":text.is_empty()})
}

#[test]
fn a_run_replaces_the_last_one_and_keeps_its_text() {
    let (_dir, store) = note(NOTE, json!({"transcriptionFailure":{"reason":"x"}, "transcriptionFailureDetails":{"at":"y"},
        "noteCard":{"title":"Т"}, "audioSpeechLabelOverride":"owner",
        "transcription":{"transcript":"старое", "provider":"parakeet", "model":"ultra", "localTranscript":"живое",
            "confidence":0.5, "quality":{"status":"ok"}, "speakerTurns":{"schema":1}, "speechClassification":{"label":"owner"},
            "future":[1], "raw":"{}"}}));
    ask(&store, NOTE, run(" новое ", "gemini")).unwrap();
    let after = meta(&store, NOTE);
    let transcription = &after["transcription"];
    assert_eq!(transcription["transcript"], "новое");
    assert_eq!(transcription["previousRuns"], json!([{"transcript":"старое", "provider":"parakeet", "model":"ultra",
        "confidence":0.5, "quality":{"status":"ok"}, "replacedAt":"2026-12-25T04:00:00Z"}]));
    assert_eq!((&transcription["future"], &transcription["localTranscript"]), (&json!([1]), &json!("живое")));
    for key in ["speakerTurns", "speechClassification", "raw", "confidence"] {
        assert!(transcription.get(key).is_none(), "{key}");
    }
    assert!(after.get("transcriptionFailure").is_none() && after.get("transcriptionFailureDetails").is_none());
    assert_eq!(after["audioSpeechLabelOverride"], "owner");
    assert_eq!((&after["noteCard"]["title"], &after["fileExtension"]), (&json!("Т"), &json!("m4a")));
    // Silence does not replace a text, and an empty text is no answer.
    assert_eq!(ask(&store, NOTE, run("", "gemini")).unwrap(), json!({"is_written":false, "kept":"text"}));
    let mut nothing = run("  ", "gemini");
    nothing["is_silence"] = json!(false);
    assert_eq!(ask(&store, NOTE, nothing).unwrap()["kept"], "empty");
    assert_eq!(meta(&store, NOTE), after);
    // The same words from another model are no earlier text.
    ask(&store, NOTE, run("новое", "parakeet")).unwrap();
    assert_eq!(meta(&store, NOTE)["transcription"]["previousRuns"], transcription["previousRuns"]);
}

#[test]
fn a_run_is_called_good_only_when_everything_was_checked() {
    let quality = |change: Value| {
        let (_dir, store) = note(NOTE, json!({}));
        ask(&store, NOTE, change).unwrap();
        meta(&store, NOTE)["transcription"]["quality"].clone()
    };
    let mut sure = run("Понятная фраза", "parakeet");
    sure["confidence"] = json!(0.99);
    let kept = quality(sure);
    assert_eq!((&kept["status"], &kept["issues"], &kept["checks"]["loop"]), (&json!("unknown"), &json!([]), &json!("checked")));
    assert_eq!((&kept["checks"]["silence"], &kept["checks"]["word_confidence"]), (&json!("unavailable"), &json!("insufficient_data")));
    assert!(kept.get("p10Confidence").is_none() && kept.get("lowConfidenceWordShare").is_none());

    let text: Vec<String> = (0..60).map(|second| format!("слово{second}")).collect();
    let mut whole = run(&text.join(" "), "parakeet");
    whole["confidence"] = json!(0.95);
    whole["sound"] = json!({"seconds":60.0, "loudness":vec![0.05; 60], "speech":[[0.0, 60.0]]});
    whole["words"] = (0..60).map(|second| json!({"start":second, "end":f64::from(second) + 0.8, "confidence":0.95})).collect();
    let kept = quality(whole);
    assert_eq!((&kept["status"], &kept["issues"]), (&json!("ok"), &json!([])));
    assert!(kept["checks"].as_object().unwrap().values().all(|state| state == "checked"));
}

#[test]
fn silence_is_a_verdict_only_where_no_run_has_found_words() {
    let said = |before: Value| {
        let (_dir, store) = note(NOTE, before);
        let kept = ask(&store, NOTE, run("", "parakeet")).unwrap()["kept"].clone();
        (kept, meta(&store, NOTE)["transcription"].clone())
    };
    let (kept, after) = said(json!({}));
    assert_eq!((&kept, &after["speechStatus"]), (&Value::Null, &json!("no_speech")));
    // Words that were only heard while recording may be made up over silence.
    for live in [json!("живое"), json!({"transcript":"живое", "localTranscript":"живое", "speechStatus":"speech"})] {
        let (kept, after) = said(json!({"transcription":live}));
        assert_eq!((&kept, &after["transcript"], &after["speechStatus"]), (&Value::Null, &json!(""), &json!("no_speech")));
        assert_eq!((&after["localTranscript"], after.get("previousRuns")), (&json!("живое"), None));
    }
    let (kept, after) = said(json!({"transcription":{"transcript":"живое", "localTranscript":"живое", "provider":"gemini"}}));
    assert_eq!((kept, &after["transcript"]), (json!("text"), &json!("живое")));
}

#[test]
fn a_live_text_stays_beside_whatever_replaces_it() {
    let texts = |after: &Value| {
        let transcription = &after["transcription"];
        (transcription["transcript"].clone(), transcription["localTranscript"].clone(), transcription.get("previousRuns").cloned())
    };
    // An old iPhone wrote the live text alone, as a string.
    for change in [run("с файла", "gemini"), json!({"kind":"text", "text":"с файла", "seconds":null})] {
        let (_dir, store) = note(NOTE, json!({"transcription":"живое"}));
        ask(&store, NOTE, change).unwrap();
        assert_eq!(texts(&meta(&store, NOTE)), (json!("с файла"), json!("живое"), None));
    }
    let (_dir, store) = note(NOTE, json!({}));
    assert_eq!(ask(&store, NOTE, json!({"kind":"live", "text":" \n"})).unwrap(), json!({"is_written":false, "kept":"empty"}));
    assert_eq!(meta(&store, NOTE), json!({}));
}

#[test]
fn a_run_of_an_attached_voice_does_not_touch_the_note_beside_it() {
    let before = json!({"transcription":{"transcript":"речь", "provider":"gemini"}});
    let (_dir, store) = note(NOTE, before.clone());
    let voice = "Wimm_2026-12-24_10-00-00_A1B2C3D4_Attach_voice.opus";
    fs::write(store.recordings_dir().join(voice), "x").unwrap();
    ask(&store, voice, run("другое", "gemini")).unwrap();
    assert_eq!((meta(&store, NOTE), &meta(&store, voice)["transcription"]["transcript"]), (before, &json!("другое")));
}

#[test]
fn earlier_texts_that_are_no_list_stop_the_write() {
    let before = json!({"transcription":{"transcript":"старое", "provider":"gemini", "previousRuns":"?"}});
    let (_dir, store) = note(NOTE, before.clone());
    assert_eq!(ask(&store, NOTE, run("новое", "gemini")), Err(Refusal::Unreadable));
    assert_eq!(meta(&store, NOTE), before);
}

#[test]
fn only_eight_runs_stay_but_always_one_of_each_kind() {
    let (_dir, store) = note(NOTE, json!({}));
    ask(&store, NOTE, run("на устройстве", "parakeet")).unwrap();
    for number in 0..12 {
        ask(&store, NOTE, run(&format!("облако {number}"), "gemini")).unwrap();
    }
    let after = meta(&store, NOTE);
    let kept = after["transcription"]["previousRuns"].as_array().unwrap();
    assert_eq!((kept.len(), &kept[0]["transcript"], &kept[1]["transcript"]), (8, &json!("на устройстве"), &json!("облако 4")));
}

#[test]
fn the_recorder_keeps_what_others_wrote() {
    let (_dir, store) = note(NOTE, json!({"origin":{"platform":"ios"}}));
    let state = |text: &str, is_complete: bool| {
        json!({"kind":"recorder", "recording_id":null, "live_text":text, "seconds":4.5, "started_at":1_798_171_200_000_i64, "is_complete":is_complete})
    };
    ask(&store, NOTE, state("", false)).unwrap();
    let first = meta(&store, NOTE);
    assert_eq!((&first["transcription"], &first["isComplete"], &first["recordingURL"]), (&json!(""), &json!(false), &json!(format!("Recordings/{NOTE}"))));
    ask(&store, NOTE, state("раз", false)).unwrap();
    ask(&store, NOTE, run("раз два", "gemini")).unwrap();
    ask(&store, NOTE, state("раз дв", true)).unwrap();
    let last = meta(&store, NOTE);
    assert_eq!((&last["transcription"]["transcript"], &last["transcription"]["localTranscript"]), (&json!("раз два"), &json!("раз дв")));
    assert_eq!((&last["isComplete"], &last["origin"]), (&json!(true), &json!({"platform":"ios"})));
}

#[test]
fn an_imported_voice_memo_still_waits_for_a_run() {
    let (_dir, store) = note(NOTE, json!({}));
    ask(&store, NOTE, json!({"kind":"voice_memo", "source_path":"/VM/a.m4a", "timestamp":"2023-01-14T00:59:49Z", "voice_memos":{"file":"a.m4a"}})).unwrap();
    let after = meta(&store, NOTE);
    assert_eq!(after, json!({"sourcePath":"/VM/a.m4a", "timestamp":"2023-01-14T00:59:49Z", "voiceMemos":{"file":"a.m4a"}, "isComplete":true,
        "recordingURL":format!("Recordings/{NOTE}"), "lastSaved":"2026-12-25T04:00:00Z", "fileExtension":"m4a"}));
    assert!(crate::runs::needs_file_run(&store.recordings_dir().join(NOTE), after.as_object().unwrap()));
}

#[test]
fn fields_of_others_are_refused_and_a_place_is_set_once() {
    let (_dir, store) = note(NOTE, json!({"title":"Т"}));
    for key in ["transcription", "noteCard", "attachments", "syncId", "createdAt", "importedAt", "duration"] {
        assert_eq!(ask(&store, NOTE, json!({"kind":"fields", "set":{key:1}})), Err(Refusal::Changed), "{key}");
    }
    let place = |latitude: f64| json!({"kind":"fields", "set_missing":{"location":{"latitude":latitude}}, "needs_file":true});
    assert_eq!(ask(&store, NOTE, place(1.0)).unwrap()["is_written"], true);
    assert_eq!(ask(&store, NOTE, place(2.0)).unwrap()["is_written"], false);
    ask(&store, NOTE, json!({"kind":"fields", "merge":{"origin":{"source":"a"}}})).unwrap();
    ask(&store, NOTE, json!({"kind":"fields", "merge":{"origin":{"doc":"b"}}, "remove":["title"]})).unwrap();
    assert_eq!(meta(&store, NOTE), json!({"location":{"latitude":1.0}, "origin":{"source":"a", "doc":"b"}, "fileExtension":"m4a"}));
    // A note in the making has no file yet; one that is gone is not made again.
    let new = "Wimm_2026-12-24_11-00-00_A1B2C3D5.m4a";
    let title = json!({"kind":"fields", "set":{"title":"Н"}});
    assert_eq!(ask(&store, new, title.clone()), Err(Refusal::Missing));
    let asked = serde_json::from_value(json!({"file":new, "is_new":true, "change":title})).unwrap();
    super::change(&store, asked, Local::now()).unwrap();
    assert_eq!(meta(&store, new)["title"], "Н");
}

#[test]
fn a_new_card_keeps_what_the_user_made_of_the_old_one() {
    let (_dir, store) = note(NOTE, json!({"noteCard":{"title":"Была", "refined_text":"моё", "refined_edited_at":7.5, "is_liked":true,
        "is_draft":true, "model_used":"old", "future":1}}));
    let card = json!({"kind":"card", "card":{"title":"Стала", "refined_text":"модель", "refined_edited_at":null, "is_liked":false,
        "is_draft":false, "connected_note_ids":null}, "lang":null, "glossary":null});
    ask(&store, NOTE, card.clone()).unwrap();
    let after = meta(&store, NOTE);
    assert_eq!(after["noteCard"], json!({"title":"Стала", "refined_text":"моё", "refined_edited_at":7.5, "is_liked":true, "is_draft":true,
        "connected_note_ids":null, "future":1}));
    assert_eq!((&after["schema"], &after["analysisGlossary"]), (&json!("WimmMeta@v1"), &Value::Null));
    let mut fallback = card;
    fallback["is_fallback"] = json!(true);
    assert_eq!(ask(&store, NOTE, fallback).unwrap()["kept"], "card");
}

#[test]
fn a_split_belongs_to_one_text_and_failures_are_counted_for_it() {
    let (_dir, store) = note(NOTE, json!({"transcription":{"transcript":"раз два", "provider":"parakeet"}}));
    let of = || speakers::candidate(meta(&store, NOTE)["transcription"].as_object().unwrap());
    assert_eq!(of().unwrap()["model"], "parakeet:ultra");
    for left in [true, true, false] {
        ask(&store, NOTE, json!({"kind":"split_failed", "transcript":"раз два", "error":"x"})).unwrap();
        assert_eq!(of().is_some(), left);
    }
    assert_eq!(ask(&store, NOTE, json!({"kind":"split", "transcript":"другое", "split":{}})).unwrap()["kept"], "other_text");
    let split = json!({"schema":1, "createdAt":"2026-12-25T04:00:00Z"});
    ask(&store, NOTE, json!({"kind":"split", "transcript":"раз два", "split":split})).unwrap();
    let voices = |at: &str| ask(&store, NOTE, json!({"kind":"voices", "created_at":at, "voices":[{"voice":1}]})).unwrap()["is_written"].clone();
    assert_eq!((voices("2026-12-25T04:00:05Z"), voices("2026-12-25T04:00:00Z")), (json!(false), json!(true)));
    let after = meta(&store, NOTE);
    assert!(after["transcription"].get("speakerTurnsSkipped").is_none());
    assert_eq!(after["transcription"]["speakerTurns"]["voices"], json!([{"voice":1}]));
}

#[test]
fn a_picture_says_what_the_note_is_but_never_replaces_speech() {
    let picture = "Wimm_2026-12-24_10-00-00_A1B2C3D4.heic";
    let read = |screenshot: Option<&str>, text: &str| json!({"kind":"images", "images":[{"screenshot":screenshot, "record":{"source":format!("Recordings/{picture}"), "n":text},
        "text":text, "provider":"vision", "model":"v", "completed_at":"2026-12-25T03:00:00Z", "elapsed_ms":5}]});
    let (_dir, store) = note(picture, json!({"ocr":"старое", "transcription":{"transcript":"старое"}}));
    ask(&store, picture, read(None, "вывеска")).unwrap();
    let after = meta(&store, picture);
    assert_eq!((&after["ocr"]["text"], &after["document"]["text"], &after["transcription"]["transcript"]), (&json!("вывеска"), &json!("вывеска"), &json!("вывеска")));
    assert_eq!(after["ocr"]["previousRuns"][0]["text"], "старое");
    ask(&store, picture, read(None, "вывеска 2")).unwrap();
    assert_eq!(meta(&store, picture)["ocr"]["previousImageAnalyses"].as_array().unwrap().len(), 1);

    let (_dir, store) = note(NOTE, json!({"transcription":{"transcript":"речь", "provider":"gemini"}}));
    let shot = store.recordings_dir().join(picture);
    fs::write(&shot, "x").unwrap();
    ask(&store, NOTE, read(shot.to_str(), "экран")).unwrap();
    ask(&store, NOTE, read(shot.to_str(), "экран 2")).unwrap();
    ask(&store, NOTE, read(shot.to_str(), "")).unwrap();
    let after = meta(&store, NOTE);
    assert_eq!((&after["transcription"]["transcript"], &after["ocr"]["text"]), (&json!("речь"), &json!(format!("[image source: {picture}]\nэкран 2"))));
    let rows = after["ocr"]["images"].as_array().unwrap();
    assert_eq!((rows.len(), &rows[0]["lastEmptyAttempt"]["n"], &rows[0]["previousImageAnalyses"][0]["n"]), (1, &json!(""), &json!("экран")));
}

#[test]
fn a_document_without_text_keeps_its_pages_and_a_made_up_text_is_cleared() {
    let file = "Wimm_2026-12-24_10-00-00_A1B2C3D4.pdf";
    let (_dir, store) = note(file, json!({}));
    let document = |text: &str, page: &str| json!({"kind":"document", "text":text, "provider":"pdfkit", "pages":[{"page":1, "text":page}], "source_sha256":"h", "seconds":10.0});
    ask(&store, file, document("", "")).unwrap();
    assert!(meta(&store, file).get("transcription").is_none());
    ask(&store, file, document("Счёт  за  чай .", "Счёт")).unwrap();
    let after = meta(&store, file);
    assert_eq!((&after["transcription"]["transcript"], &after["document"]["previousPageRuns"][0]["sourceSHA256"]), (&json!("Счёт за чай."), &json!("h")));
    ask(&store, file, json!({"kind":"clear", "reason":"asr"})).unwrap();
    let after = meta(&store, file);
    assert_eq!((&after["transcription"]["speechStatus"], &after["suspectedNoSpeech"]), (&json!("no_speech"), &json!(true)));
    assert_eq!(ask(&store, file, json!({"kind":"clear", "reason":"asr"})).unwrap()["kept"], "empty");
}

#[test]
fn a_cleared_note_keeps_what_the_model_did_not_make_up() {
    let before = |edited: Value| json!({"recordingId":"R", "syncId":"S", "analysisGlossary":{"version":"1"},
        "noteCard":{"title":"Монитор", "summary":"Обзор", "refined_text":"текст", "refined_edited_at":edited, "model_used":"m", "processed_at":5.5,
            "is_liked":true, "note_file":NOTE},
        "transcription":{"transcript":"текст", "provider":"gemini", "raw":"{}", "audioDurationSec":9.5}});
    let clear = || json!({"kind":"clear", "reason":"asr"});
    let (_dir, store) = note(NOTE, before(Value::Null));
    ask(&store, NOTE, clear()).unwrap();
    let after = meta(&store, NOTE);
    assert_eq!(after["noteCard"], json!({"title":"", "summary":"No speech detected", "refined_edited_at":null, "is_liked":true, "note_file":NOTE}));
    assert_eq!((&after["recordingId"], &after["syncId"], after.get("analysisGlossary")), (&json!("R"), &json!("S"), None));
    let transcription = &after["transcription"];
    assert_eq!((&transcription["transcript"], &transcription["audioDurationSec"], transcription.get("raw")), (&json!(""), &json!(9.5), None));

    let (_dir, store) = note(NOTE, before(json!(7.5)));
    assert_eq!(ask(&store, NOTE, clear()).unwrap(), json!({"is_written":false, "kept":"edited"}));
    assert_eq!(meta(&store, NOTE), before(json!(7.5)));
}

#[test]
fn who_speaks_is_stored_for_the_text_it_was_heard_in() {
    let (_dir, store) = note(NOTE, json!({"transcription":{"transcript":"раз", "speechStatus":"speech"}}));
    let heard = |text: &str| json!({"kind":"speech", "transcript":text, "speech_status":"speech", "found":{"label":"owner"}});
    assert_eq!(ask(&store, NOTE, heard("два")).unwrap()["kept"], "other_text");
    ask(&store, NOTE, heard("раз")).unwrap();
    assert_eq!(meta(&store, NOTE)["transcription"]["speechClassification"], json!({"label":"owner"}));
    // What the user says of it stands.
    let (_dir, store) = note(NOTE, json!({"audioSpeechLabelOverride":"two_people", "transcription":{"transcript":"раз", "speechStatus":"speech"}}));
    assert_eq!(ask(&store, NOTE, heard("раз")).unwrap()["kept"], "other_text");
}

#[test]
fn a_picture_replaces_only_a_text_that_was_read_off_it() {
    let picture = "Wimm_2026-12-24_10-00-00_A1B2C3D4.png";
    let read = json!({"kind":"images", "images":[{"screenshot":null, "record":{"n":1}, "text":"новое", "provider":"vision", "model":"v",
        "completed_at":null, "elapsed_ms":5}]});
    let (_dir, store) = note(picture, json!({"refinedText":"моё", "ocr":{"text":"старое"},
        "transcription":{"transcript":"старое", "provider":"gemini", "confidence":0.9, "quality":{"status":"ok"}, "future":1}}));
    ask(&store, picture, read.clone()).unwrap();
    let after = meta(&store, picture);
    let transcription = &after["transcription"];
    assert_eq!((&transcription["transcript"], &transcription["future"], &after["refinedText"]), (&json!("новое"), &json!(1), &json!("моё")));
    assert!(transcription.get("confidence").is_none() && transcription.get("quality").is_none());
    assert_eq!(transcription["previousRuns"][0]["transcript"], "старое");

    // Words that nobody read off the picture are the user's own, or were spoken.
    let (_dir, store) = note(picture, json!({"transcription":{"transcript":"моё"}}));
    ask(&store, picture, read.clone()).unwrap();
    let after = meta(&store, picture);
    assert_eq!((&after["transcription"], &after["ocr"]["text"]), (&json!({"transcript":"моё"}), &json!("новое")));
    let (_dir, store) = note(picture, json!({"ocr":{"text":"речь"}, "transcription":{"transcript":"речь"}}));
    fs::write(store.recordings_dir().join("Wimm_2026-12-24_10-00-00_A1B2C3D4_micro.m4a"), "x").unwrap();
    ask(&store, picture, read).unwrap();
    assert_eq!(meta(&store, picture)["transcription"]["transcript"], "речь");
}
