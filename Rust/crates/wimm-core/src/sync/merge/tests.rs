use super::*;

fn object(value: Value) -> Object {
    value.as_object().cloned().unwrap()
}

fn now() -> Time {
    "2026-12-25T10:00:00Z".parse().unwrap()
}

fn at(seconds: i64) -> Time {
    DateTime::from_timestamp(REFERENCE + seconds, 0).unwrap()
}

fn run_texts(record: &Object) -> Vec<&str> {
    crate::evidence::objects(Some(record), PREVIOUS).into_iter().filter_map(|run| text(Some(run), "transcript")).collect()
}

/// Of a recording: only sidecars.
fn sidecars(mine: Value, theirs: Value) -> Merged {
    note(&object(mine), &object(theirs), None, false, false, now()).unwrap()
}

/// Of a typed note whose file is `mine` here since `my_time`, and `theirs` in the record since second 100.
fn typed(mine: (&str, Value), my_time: i64, theirs: (&str, Value)) -> Merged {
    let files = Typed { mine: mine.0.as_bytes(), my_time: at(my_time), theirs: theirs.0.as_bytes(), their_time: at(100) };
    note(&object(mine.1), &object(theirs.1), Some(files), true, false, now()).unwrap()
}

#[test]
fn card_dates_are_seconds_since_2001_or_text() {
    let date = |value: Value| card_date(Some(&value));
    assert_eq!(date(json!(0)), Some("2001-01-01T00:00:00Z".parse().unwrap()));
    assert_eq!(date(json!(1.5)).unwrap().timestamp_millis(), REFERENCE * 1000 + 1500);
    assert_eq!(date(json!(-0.5)).unwrap().timestamp(), REFERENCE - 1);
    assert_eq!(date(json!("2026-11-11T10:00:00Z")), Some("2026-11-11T10:00:00Z".parse().unwrap()));
    assert_eq!(date(json!("2026-11-11T10:00:00.250Z")).unwrap().timestamp_subsec_millis(), 250);
    assert_eq!(date(json!("2026-11-11T10:00:00.5+0200")), Some("2026-11-11T08:00:00.5Z".parse().unwrap()));
    for none in [Value::Null, json!("yesterday"), json!([1]), json!(1e300)] {
        assert_eq!(date(none), None);
    }
    assert_eq!(card_date(None), None);
    let time = at(800_000_000) + chrono::TimeDelta::milliseconds(500);
    assert_eq!(card_date(Some(&card_seconds(time))), Some(time));
}

#[test]
fn the_later_text_by_hand_wins_with_its_time() {
    let card_of = |text: &str, edited: Option<f64>, processed: f64, title: &str| {
        let mut card = object(json!({"refined_text":text, "processed_at":processed, "title":title}));
        card.extend(edited.map(|edited| (EDITED.to_string(), json!(edited))));
        card
    };
    // The rest of the card is the record's.
    let merged = card(&card_of("mine", Some(200.0), 0.0, "m"), &card_of("theirs", Some(100.0), 50.0, "r"), true, false);
    assert!(merged.keeps_text);
    assert_eq!(Value::Object(merged.card), json!({"refined_text":"mine", EDITED:200.0, "processed_at":50.0, "title":"r"}));
    // Also where nothing was edited: it heals what an older build saved over it.
    assert!(card(&card_of("mine", Some(200.0), 0.0, "m"), &card_of("theirs", Some(100.0), 0.0, "r"), false, false).keeps_text);
    // A tie, and a difference within one second, go to the record. A hand beats a model.
    assert!(!card(&card_of("mine", Some(100.0), 0.0, "m"), &card_of("theirs", Some(100.0), 0.0, "r"), true, false).keeps_text);
    assert!(!card(&card_of("mine", Some(100.9), 0.0, "m"), &card_of("theirs", Some(100.1), 0.0, "r"), true, false).keeps_text);
    assert!(card(&card_of("mine", Some(100.0), 0.0, "m"), &card_of("theirs", None, 900.0, "r"), true, false).keeps_text);
    // A later analysis made here stays, with the record's later text in it, but only in an edit.
    let (mine, theirs) = (card_of("mine", Some(100.0), 90.0, "m"), card_of("theirs", Some(200.0), 50.0, "r"));
    let merged = card(&mine, &theirs, true, false);
    assert_eq!((&merged.card["title"], &merged.card[REFINED], merged.keeps_text), (&json!("m"), &json!("theirs"), false));
    assert_eq!(card(&mine, &theirs, false, false).card["title"], "r");
    // A model's text leaves no time of an edit behind.
    let merged = card(&card_of("mine", None, 9.0, "m"), &card_of("theirs", None, 0.0, "r"), true, false);
    assert_eq!((merged.keeps_text, merged.card.get(EDITED)), (true, None));
    // A typed note's title follows its text.
    let merged = card(&card_of("mine", Some(200.0), 0.0, "m"), &card_of("theirs", Some(100.0), 0.0, "r"), false, true);
    assert_eq!(merged.card["title"], "m");
}

#[test]
fn a_phones_text_is_an_echo_or_an_edit() {
    let record = object(json!({"transcript":"mac re-run", "localTranscript":"live", "provider":"gemini", "model":"g",
        "previousRuns":[{"transcript":"мои\u{306}"}]}));
    for echo in ["мой", " live\n", "mac re-run", " "] {
        assert_eq!(phone_text(&record, echo, now()).unwrap(), record);
    }
    let edited = phone_text(&record, " edited ", now()).unwrap();
    assert_eq!((&edited["transcript"], edited.get("provider"), edited.get("model")), (&json!("edited"), None, None));
    assert_eq!(run_texts(&edited), ["мои\u{306}", "mac re-run"]);
    assert_eq!(edited[PREVIOUS][1]["provider"], "gemini");
    let damaged = object(json!({"transcript":"a", "previousRuns":"lost?"}));
    assert!(phone_text(&damaged, "b", now()).is_err());
}

#[test]
fn a_replaced_transcript_joins_the_earlier_runs() {
    let mine = object(json!({"transcript":"mac run", "provider":"parakeet", "previousRuns":[{"transcript":"older"}, {"text":"read"}]}));
    let theirs = object(json!({"transcript":"phone run", "provider":"gemini"}));
    let merged = transcripts(&mine, &theirs, now()).unwrap();
    assert_eq!((&merged["transcript"], run_texts(&merged)), (&json!("phone run"), vec!["older", "mac run"]));
    assert_eq!(merged[PREVIOUS][1], json!({"text":"read"}));
    // The same record again adds nothing.
    assert_eq!(transcripts(&merged, &merged, now()).unwrap(), merged);
    let same = transcripts(&object(json!({"transcript":"phone run"})), &theirs, now()).unwrap();
    assert_eq!(same, theirs);
    // One without words never replaces words.
    let silent = object(json!({"transcript":"", "speechStatus":"no_speech"}));
    assert_eq!(transcripts(&mine, &silent, now()).unwrap(), mine);
    assert_eq!(transcripts(&silent, &silent, now()).unwrap(), silent);
    // Earlier texts that cannot be read are not replaced, on either side.
    let damaged = object(json!({"transcript":"x", "previousRuns":"lost?"}));
    assert!(transcripts(&damaged, &theirs, now()).is_err() && transcripts(&mine, &damaged, now()).is_err());
    // At most eight, and the newest of a kind stays.
    let many: Vec<Value> = (0..8).map(|number| json!({"transcript":format!("cloud {number}"), "provider":"gemini"})).collect();
    let theirs = object(json!({"transcript":"new", "provider":"gemini", "previousRuns":many}));
    let merged = transcripts(&mine, &theirs, now()).unwrap();
    assert_eq!(merged[PREVIOUS].as_array().unwrap().len(), 8);
    assert!(run_texts(&merged).contains(&"mac run") && run_texts(&merged).contains(&"cloud 7"));
}

#[test]
fn live_text_never_replaces_a_run_on_the_file() {
    let live = object(json!({"transcript":"live, longer", "localTranscript":"live, longer", "speechStatus":"speech"}));
    let mine = object(json!({"transcript":"mac run", "localTranscript":"live", "provider":"parakeet"}));
    let merged = transcripts(&mine, &live, now()).unwrap();
    assert_eq!(Value::Object(merged), json!({"transcript":"mac run", "localTranscript":"live, longer", "provider":"parakeet"}));
    let fresh = transcripts(&object(json!({"transcript":"live"})), &live, now()).unwrap();
    assert_eq!((&fresh["transcript"], run_texts(&fresh)), (&json!("live, longer"), vec!["live"]));
}

#[test]
fn only_words_or_a_record_replace_a_transcription() {
    let record = json!({"transcript":"words"});
    for mine in [record.clone(), json!("words")] {
        for theirs in [json!({"transcription":null}), json!({}), json!({"transcription":5}), json!({"transcription":[1]})] {
            let merged = sidecars(json!({"transcription":mine}), theirs);
            assert_eq!((&merged.sidecar[TRANSCRIPTION], merged.lost.len()), (&mine, 0));
        }
    }
    assert_eq!(sidecars(json!({"transcription":"words"}), json!({"transcription":" "})).sidecar[TRANSCRIPTION], "words");
    assert_eq!(sidecars(json!({"transcription":null}), json!({"transcription":record})).sidecar[TRANSCRIPTION], record);
    assert_eq!(sidecars(json!({}), json!({"transcription":"words"})).sidecar[TRANSCRIPTION], "words");
}

#[test]
fn a_plain_text_that_is_replaced_is_kept() {
    // Over it a record: it becomes an earlier run, unless the record knows it.
    let merged = sidecars(json!({"transcription":" typed "}), json!({"transcription":{"transcript":"run", "previousRuns":[{"transcript":"old"}]}}));
    let record = merged.sidecar[TRANSCRIPTION].as_object().unwrap();
    assert_eq!((&record["transcript"], run_texts(record)), (&json!("run"), vec!["old", "typed"]));
    assert_eq!(record[PREVIOUS][1]["replacedAt"], "2026-12-25T10:00:00Z");
    for known in [json!({"transcript":"typed"}), json!({"transcript":"", "localTranscript":"typed"}),
        json!({"transcript":"b", "previousRuns":[{"transcript":"typed"}]})] {
        assert_eq!(sidecars(json!({"transcription":"typed"}), json!({"transcription":known})).sidecar[TRANSCRIPTION], known);
    }
    let silent = sidecars(json!({"transcription":"typed"}), json!({"transcription":{"transcript":"", "speechStatus":"no_speech"}}));
    assert_eq!(run_texts(silent.sidecar[TRANSCRIPTION].as_object().unwrap()), ["typed"]);
    let damaged = note(&object(json!({"transcription":"typed"})), &object(json!({"transcription":{"previousRuns":"?"}})), None, false, false, now());
    assert!(damaged.is_err());
    // Over it another plain text: it goes to the note's history.
    let merged = sidecars(json!({"transcription":"mine"}), json!({"transcription":"theirs"}));
    assert_eq!((&merged.sidecar[TRANSCRIPTION], merged.lost), (&json!("theirs"), vec!["mine".to_string()]));
    assert!(sidecars(json!({"transcription":"same"}), json!({"transcription":"same\n"})).lost.is_empty());
}

#[test]
fn the_record_wins_key_by_key_and_a_card_is_never_erased() {
    let mine = json!({"summary":"only here", "title":"m", "ocr":{"text":"a", "x":1}, "noteCard":{"refined_text":"t"}});
    let merged = sidecars(mine.clone(), json!({"title":"r", "ocr":{"text":"b"}, "noteCard":null}));
    assert_eq!(Value::Object(merged.sidecar), json!({"summary":"only here", "title":"r", "ocr":{"text":"b"}, "noteCard":{"refined_text":"t"}}));
    assert!(!merged.kept_local && !merged.keeps_file);
    for theirs in [json!({}), json!({"noteCard":"x"})] {
        assert_eq!(sidecars(mine.clone(), theirs).sidecar[CARD], mine[CARD]);
    }
    let merged = sidecars(json!({"noteCard":null}), json!({"noteCard":{"title":"r"}}));
    assert_eq!(merged.sidecar[CARD], json!({"title":"r"}));
}

#[test]
fn a_losing_card_text_is_lost_only_if_a_hand_wrote_it() {
    let card = |text: &str, edited: Value| json!({"noteCard":{"refined_text":text, "refined_edited_at":edited}});
    let merged = sidecars(card("mine", json!(60)), card("theirs", json!(120)));
    assert_eq!((merged.lost, merged.kept_local), (vec!["mine".to_string()], false));
    let merged = sidecars(card("mine", json!(120)), card("theirs", json!(60)));
    assert_eq!((merged.lost, merged.kept_local), (vec!["theirs".to_string()], true));
    // A model's text can be made again.
    let merged = sidecars(card("mine", Value::Null), card("theirs", json!(60)));
    assert_eq!((merged.lost.len(), merged.kept_local), (0, false));
    // By hand, though its time cannot be read.
    let merged = sidecars(card("mine", json!("yesterday")), card("theirs", json!(60)));
    assert_eq!((merged.lost, merged.kept_local), (vec!["mine".to_string()], false));
    // The same words, shown with other white space, or spelled otherwise.
    let merged = sidecars(card("мой\n", json!(60)), card("мои\u{306}", json!(120)));
    assert!(merged.lost.is_empty());
    let merged = sidecars(card("same", json!(120)), card("same", json!(60)));
    assert_eq!((merged.lost.len(), merged.kept_local), (0, false));
}

#[test]
fn the_later_file_of_a_typed_note_stays() {
    let merged = typed(("mine", json!({"transcription":"mine"})), 101, ("theirs", json!({"transcription":"theirs"})));
    assert_eq!((merged.keeps_file, merged.kept_local, &merged.sidecar[TRANSCRIPTION]), (true, true, &json!("mine")));
    assert_eq!(merged.lost.iter().collect::<HashSet<_>>(), HashSet::from([&"theirs".to_string()]));
    for my_time in [100, 60] {
        let merged = typed(("mine", json!({"transcription":"mine"})), my_time, ("theirs", json!({"transcription":"theirs"})));
        assert_eq!((merged.keeps_file, merged.kept_local, &merged.sidecar[TRANSCRIPTION]), (false, false, &json!("theirs")));
        assert_eq!(merged.lost.iter().collect::<HashSet<_>>(), HashSet::from([&"mine".to_string()]));
    }
    let merged = typed(("same", json!({})), 500, ("same", json!({})));
    assert!(!merged.keeps_file && !merged.kept_local && merged.lost.is_empty());
    // An edit that an old iPhone kept beside the file is no copy of it.
    let merged = typed(("mine", json!({"transcription":"edited"})), 60, ("theirs", json!({"transcription":"theirs"})));
    assert_eq!(merged.lost, ["mine", "edited"]);
}

#[test]
fn an_older_card_does_not_hide_a_later_file() {
    let card = |text: &str, edited: i64| json!({"noteCard":{"title":text, "summary":text, "refined_text":text, "refined_edited_at":edited}});
    // The file here is later and has no card: one is made from the record's.
    let merged = typed(("mine", json!({})), 120, ("theirs", card("theirs", 100)));
    let shown = &merged.sidecar[CARD];
    assert_eq!((&shown[REFINED], &shown["summary"], &shown[EDITED]), (&json!("mine"), &json!("mine"), &json!(120.0)));
    assert!(merged.kept_local && merged.lost.contains(&"theirs".to_string()));
    // A card without a text keeps what else it says.
    let merged = typed(("mine", json!({"noteCard":{"title":"m", "summary":"s"}})), 120, ("theirs", card("theirs", 100)));
    let shown = &merged.sidecar[CARD];
    assert_eq!((&shown[REFINED], &shown["title"], &shown["summary"]), (&json!("mine"), &json!("m"), &json!("s")));
    // A card that says nothing of the text makes none.
    let merged = typed(("mine", json!({})), 120, ("theirs", json!({"noteCard":{"title":"r"}})));
    assert_eq!(merged.sidecar[CARD], json!({"title":"r"}));
    // The other way round.
    for theirs in [json!({}), json!({"noteCard":null}), json!({"noteCard":{"title":"r"}})] {
        let merged = typed(("mine", card("mine", 60)), 60, ("theirs", theirs));
        let shown = &merged.sidecar[CARD];
        assert_eq!((&shown[REFINED], &shown[EDITED], merged.kept_local), (&json!("theirs"), &json!(100.0), false));
        assert!(merged.lost.contains(&"mine".to_string()));
    }
}

/// Whatever the dates say, every text written by hand is shown or handed back.
#[test]
fn no_text_by_hand_disappears() {
    let sidecar = |card: Option<(&str, Option<i64>)>, words: Value| {
        let card = card.map(|(text, edited)| json!({"refined_text":text, "refined_edited_at":edited, "title":"t"}));
        json!({"noteCard":card, "transcription":words})
    };
    let cards = |text: &'static str| [None, Some((text, Some(60))), Some((text, Some(100))), Some((text, Some(140)))];
    for (mine, theirs) in cards("my card").into_iter().flat_map(|mine| cards("their card").map(|theirs| (mine, theirs))) {
        for my_words in [json!("my words"), json!({"transcript":"my words"}), Value::Null] {
            for their_words in [json!("their words"), json!({"transcript":"their words"}), Value::Null] {
                for (my_time, is_edited) in [(60, false), (60, true), (100, true), (140, false), (140, true)] {
                    let (my_meta, their_meta) = (sidecar(mine, my_words.clone()), sidecar(theirs, their_words.clone()));
                    let files = Typed { mine: b"my file", my_time: at(my_time), theirs: b"their file", their_time: at(100) };
                    let merged = note(&object(my_meta), &object(their_meta), Some(files), true, is_edited, now()).unwrap();
                    let file = if merged.keeps_file { "my file" } else { "their file" };
                    let all = format!("{file} {} {}", Value::Object(merged.sidecar.clone()), merged.lost.join(" "));
                    let words = if my_words.is_null() { None } else { Some("my words") };
                    let expected = ["my file", "their file"].into_iter().chain(mine.map(|card| card.0)).chain(theirs.map(|card| card.0));
                    for text in expected.chain(words) {
                        assert!(all.contains(text), "{text} is gone: {all}");
                    }
                }
            }
        }
    }
}

#[test]
fn names_follow_the_base_of_the_note_here() {
    let named = |name: &str, role, remote: &str, base: &str| {
        let file = Listed { role, relative_path: name.into(), file_name: name.into(), byte_size: 1, modified_at: now() };
        local_name(&file, remote, base)
    };
    for (name, role, expected) in [
        ("Rec_A.m4a", Role::Primary, "Rec_B.m4a"),
        ("Rec_A.meta.json", Role::Metadata, "Rec_B.meta.json"),
        ("Rec_A_screen1.heic", Role::Screenshot, "Rec_B_screen1.heic"),
        ("Rec_A_Attach_photo.jpg", Role::Attachment, "Rec_B_Attach_photo.jpg"),
        ("photo.jpg", Role::Attachment, "Rec_B_Attach_photo.jpg"),
        ("photo.jpg", Role::Screenshot, "Rec_B_screen_photo.jpg"),
        ("Rec_AB.m4a", Role::Other, "Rec_B_Rec_AB.m4a"),
        ("x.meta.json", Role::Metadata, "Rec_B.meta.json"),
        ("other.m4a", Role::Primary, "Rec_B.m4a"),
        ("other", Role::Primary, "Rec_B"),
    ] {
        assert_eq!(named(name, role, "Rec_A", "Rec_B").as_deref(), Some(expected));
    }
    let roles = [Role::Primary, Role::Metadata, Role::Attachment, Role::Screenshot, Role::Mini, Role::Other];
    for name in ["", ".", "..", "../evil.m4a", "Rec_A/../../evil", "/tmp/evil", "sub/photo.jpg", "dir/", "a\0b"] {
        assert!(roles.iter().all(|role| named(name, *role, "Rec_A", "Rec_A").is_none()), "{name}");
    }
    assert!(roles.iter().all(|role| named("a.m4a", *role, "Rec_A", "../evil").is_none()));
    assert_eq!(named("../x.m4a", Role::Primary, "../x", "Rec"), None);
}

#[test]
fn an_old_iphones_name_loses_its_colons() {
    for (old, new) in [
        ("recording_2026-07-23T08:47:17Z", "recording_2026-07-23T08-47-17Z"),
        ("recording_2026-07-23T08:47:17Z_a:b.m4a", "recording_2026-07-23T08-47-17Z_a:b.m4a"),
        ("recording_2026-07-23T08:47:17Zx", "recording_2026-07-23T08:47:17Zx"),
        ("recording_2026-07-23T08:47", "recording_2026-07-23T08:47"),
        ("Wimm_10:00", "Wimm_10:00"),
    ] {
        assert_eq!(portable_name(old), new);
    }
}

#[test]
fn paths_in_the_sidecar_follow_the_files() {
    let names = [("a.m4a", "b.m4a"), ("a.m4a.png", "b.png")].map(|(remote, local)| (remote.to_string(), local.to_string()));
    let id = "6A03CBEF-1234-5678-9ABC-DEF012345678";
    let meta = json!({"recordingURL":"Recordings/a.m4a", "title":"a.m4a", "noteCard":{"note_file":"a.m4a"},
        "attachments":[{"url":"x/a.m4a.png"}, "a.m4a"], "url":["a.m4a"], "audioPath":7});
    let renamed = Value::Object(remap(object(meta), &names, id));
    assert_eq!(renamed, json!({"recordingURL":"Recordings/b.m4a", "title":"a.m4a", "noteCard":{"note_file":"b.m4a"},
        "attachments":[{"url":"x/b.png"}, "a.m4a"], "url":["a.m4a"], "audioPath":7, "syncId":id, "recordingId":id}));
    assert_eq!(remap(Object::new(), &[], "old-id").get(RECORDING_ID_KEY), None);
}

#[test]
fn an_edit_by_hand_is_in_the_card_or_in_a_typed_file() {
    let dir = tempfile::tempdir().unwrap();
    let make = |name: &str, seconds: i64, meta: &str| {
        let file = dir.path().join(name);
        std::fs::write(&file, "x").unwrap();
        std::fs::File::open(&file).unwrap().set_modified(at(seconds).into()).unwrap();
        std::fs::write(sidecar_path(&file), meta).unwrap();
        file
    };
    let card = r#"{"noteCard":{"refined_edited_at":100}}"#;
    assert_eq!(hand_edit(&make("a.m4a", 500, card)), Some(at(100)));
    assert_eq!(hand_edit(&make("b.md", 500, card)), Some(at(500)));
    assert_eq!(hand_edit(&make("c.md", 50, card)), Some(at(100)));
    assert_eq!(hand_edit(&make("d.m4a", 500, "{}")), None);
    std::fs::remove_file(dir.path().join("a.m4a")).unwrap();
    assert_eq!(hand_edit(&dir.path().join("a.m4a")), None);
}

/// `й` and `ё` are one letter or two, and a ledger and a disk need not agree.
#[test]
fn an_accent_in_the_name_can_be_spelled_in_two_ways() {
    let (one, two) = ("Отчёт", "Отче\u{308}т");
    for (base, spelled) in [(one, two), (two, one)] {
        let listed = |role: Role, name: String| Listed {
            role, relative_path: format!("Recordings/{name}"), file_name: name, byte_size: 1, modified_at: now(),
        };
        let screenshot = listed(Role::Screenshot, format!("{spelled}_screen1.heic"));
        assert_eq!(local_name(&screenshot, base, "here").as_deref(), Some("here_screen1.heic"));
        let other = listed(Role::Other, format!("{spelled}ы.pdf"));
        assert_eq!(local_name(&other, base, "here"), Some(format!("here_{spelled}ы.pdf")));
    }
}
