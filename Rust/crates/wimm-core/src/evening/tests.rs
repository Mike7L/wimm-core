use serde_json::Map;

use super::*;
use crate::identity::iso8601;

struct Journal {
    _dir: tempfile::TempDir,
    store: Store,
    now: DateTime<Local>,
}

impl Journal {
    fn new() -> Journal {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        Journal { _dir: dir, store, now: at(24, 21, 0) }
    }

    fn call(&self, op: &str, request: Value) -> Result<Value, Fault> {
        let Value::Object(request) = request else { panic!("no object") };
        crate::journals_ops::answer(&self.store, op, request, self.now)
    }

    fn open(&self) -> Value {
        self.call("evening_open", json!({})).unwrap()
    }

    fn save(&self, opened: &Value, page: &Value, digest: Value) -> Value {
        let asked = json!({"day":opened["day"], "file":opened["file"], "body":opened["body"], "document":page, "digest":digest});
        self.call("evening_save", asked).unwrap()
    }

    fn meta(&self, file: &str) -> Map<String, Value> {
        meta_of(&self.store.recordings_dir().join(file)).unwrap()
    }

    fn body(&self, file: &str) -> String {
        fs::read_to_string(self.store.recordings_dir().join(file)).unwrap()
    }

    fn versions(&self, file: &str) -> Vec<String> {
        history::versions(&self.store, file).into_iter().map(|version| version.text).collect()
    }
}

fn at(day: u32, hour: u32, minute: u32) -> DateTime<Local> {
    Local.with_ymd_and_hms(2026, 12, day, hour, minute, 0).unwrap()
}

fn page(sections: &[(&str, &str)]) -> Value {
    json!({"title":"Вечер, 24 декабря", "sections":sections.iter().map(|(heading, body)| json!({"heading":heading, "body":body})).collect::<Vec<_>>()})
}

fn note(at: DateTime<Local>, title: &str, kind: &str, sidecar: &str, minutes: f64) -> Value {
    json!({"date":at.timestamp_millis(), "title":title, "kind":kind, "sidecar":sidecar, "minutes":minutes})
}

#[test]
fn an_evening_lasts_until_four() {
    let day = |day| NaiveDate::from_ymd_opt(2026, 12, day).unwrap();
    assert_eq!(day_of(at(25, 0, 40)), day(24));
    assert_eq!(day_of(at(25, 3, 59)), day(24));
    assert_eq!(day_of(at(25, 4, 0)), day(25));
    assert_eq!(evening(day(24), &Local), (at(24, 4, 0), at(25, 4, 0)));
}

/// `TZ=Europe/Berlin` runs it with clock changes.
#[test]
fn clock_changes_move_the_evening() {
    let utc = |text: &str| DateTime::parse_from_rfc3339(text).unwrap().with_timezone(&Local);
    if utc("2026-07-01T00:00:00Z").offset().local_minus_utc() != 7200 {
        return;
    }
    for (moment, day, from, until) in [
        ("2026-03-29T02:30:00Z", "2026-03-28", "2026-03-28T03:00:00Z", "2026-03-29T03:00:00Z"),
        ("2026-03-30T01:30:00Z", "2026-03-29", "2026-03-29T03:00:00Z", "2026-03-30T02:00:00Z"),
        ("2026-10-25T01:30:00Z", "2026-10-24", "2026-10-24T02:00:00Z", "2026-10-25T02:00:00Z"),
        ("2026-10-25T02:30:00Z", "2026-10-25", "2026-10-25T02:00:00Z", "2026-10-26T03:00:00Z"),
        ("2026-10-26T02:30:00Z", "2026-10-25", "2026-10-25T02:00:00Z", "2026-10-26T03:00:00Z"),
        ("2026-10-26T03:30:00Z", "2026-10-26", "2026-10-26T03:00:00Z", "2026-10-27T03:00:00Z"),
    ] {
        assert_eq!(day_of(utc(moment)).to_string(), day);
        assert_eq!(evening(parsed(day).unwrap(), &Local), (utc(from), utc(until)), "{day}");
    }
}

#[test]
fn titles_and_questions_are_those_of_foundation() {
    let asked = |year, month| {
        let day = NaiveDate::from_ymd_opt(year, month, 3).unwrap();
        (title(day), prompts(day).map(|asked| PROMPTS.iter().position(|known| *known == asked).unwrap()))
    };
    assert_eq!(asked(2026, 1), ("Вечер, 3 января".into(), [8, 9]));
    assert_eq!(asked(2026, 3), ("Вечер, 3 марта".into(), [6, 7]));
    assert_eq!(asked(2026, 8), ("Вечер, 3 августа".into(), [0, 1]));
    assert_eq!(asked(2027, 12), ("Вечер, 3 декабря".into(), [2, 3]));
}

#[test]
fn a_page_is_read_as_swift_reads_it() {
    for (markdown, title, sections, again) in [
        ("# a\r\n\r\n## День\r\n\r\nтекст\r\n", "a\r", vec![("День\r", "текст")], "# a\r\n\n## День\r\n\nтекст\n"),
        ("a\r\nb", "", vec![("", "a\r\nb")], "# \n\na\r\nb\n"),
        ("#  t \u{a0}\n## \t h \u{200b}\nx\n\n", "t", vec![("h", "x")], "# t\n\n## h\n\nx\n"),
        ("# \n# b\n# c\n\nq", "b", vec![("", "# c\n\nq")], "# b\n\n# c\n\nq\n"),
        ("\u{feff}# t\n## a\n", "", vec![("", "\u{feff}# t"), ("a", "")], "# \n\n\u{feff}# t\n\n## a\n"),
        ("## x\n\n\n  a\n## x\nb", "", vec![("x", "a"), ("x", "b")], "# \n\n## x\n\na\n\n## x\n\nb\n"),
        ("", "", vec![], "# \n"),
        ("# t\n##no\n### z\n", "t", vec![("", "##no\n### z")], "# t\n\n##no\n### z\n"),
    ] {
        let page = Page::parse(markdown);
        assert_eq!(page.title, title, "{markdown:?}");
        assert_eq!(page.sections.iter().map(|one| (one.heading.as_str(), one.body.as_str())).collect::<Vec<_>>(), sections);
        assert_eq!(page.markdown(), again);
    }
}

#[test]
fn sections_have_their_places() {
    let mut page = Page { title: "t".into(), sections: Vec::new() };
    page.set("Мысли", "мысль");
    page.set("Что удивило?", " ответ ");
    page.set("День", "- 16:35");
    page.set("Что было трудно?", "");
    let headings = |page: &Page| page.sections.iter().map(|section| section.heading.clone()).collect::<Vec<_>>();
    assert_eq!(headings(&page), ["День", "Что удивило?", "Что было трудно?", "Мысли"]);
    page.set("День", "");
    page.set("Мысли", "");
    // One of the user's own is no question.
    page.set("Молоко", "");
    assert_eq!(headings(&page.without_skipped()), ["День", "Что удивило?", "Молоко", "Мысли"]);
}

#[test]
fn joined_pages_lose_nothing_and_repeat_nothing() {
    let join = |there: &str, here: &str| Page::parse(here).joined(Page::parse(there), None, None).markdown();
    for (there, here, both) in [
        // What stands before the headings stays there.
        ("# t\n\n## x\n\na\n", "# t\n\nq\n", "# t\n\nq\n\n## x\n\na\n"),
        ("# t\n\n## x\n\na\n\n## x\n\nb\n", "# t\n\n## x\n\na\n\n## x\n\nb\n", "# t\n\n## x\n\na\n\n## x\n\nb\n"),
        ("# t\n\n## x\n\na\n\nb\n", "# t\n\n## x\n\nb\n", "# t\n\n## x\n\na\n\nb\n"),
        ("# t\n\n## x\n\na\n", "# t\n\n## x\n\na\n\nb\n", "# t\n\n## x\n\na\n\nb\n"),
        // Part of a line is another text.
        ("# t\n\n## x\n\nab\n", "# t\n\n## x\n\na\n", "# t\n\n## x\n\nab\n\na\n"),
        ("# t\n\n## День\n\n- a\n\n- c\n", "# t\n\n## День\n\n- a\n- b\n\n- c\n", "# t\n\n## День\n\n- a\n\n- c\n- b\n"),
        // A note with nothing but its title takes the page as it is.
        ("# t\n", "# u\n\n## Мысли\n\na\n\n## x\n", "# t\n\n## Мысли\n\na\n\n## x\n"),
        ("", "# u\n", "# u\n"),
    ] {
        assert_eq!(join(there, here), both, "{there} + {here}");
    }
}

#[test]
fn the_digest_groups_photos_and_links_sidecars() {
    let notes = [
        note(at(24, 14, 32), "Фото", "image", "Wimm_P1.meta.json", 0.2),
        note(at(24, 14, 35), "Доска с планом", "image", "Wimm_P2.meta.json", 0.2),
        note(at(24, 16, 35), "Пошёл\nдождь", "voice", "Wimm_A.meta.json", 3.6),
        note(at(24, 18, 0), "Скриншот [1]", "image", "Wimm_P3.meta.json", 0.2),
        note(at(24, 19, 0), &"я".repeat(121), "text", "a b[й].meta.json", 9.0),
        note(at(24, 20, 0), "x[1]", "voice", "c.meta.json", 2.5),
    ];
    let notes: Vec<DayNote> = notes.into_iter().map(|note| serde_json::from_value(note).unwrap()).collect();
    assert_eq!(digest::lines(&notes, &Local), [
        "- 14:32 — [2 фото](Wimm_P1.meta.json) [·](Wimm_P2.meta.json): Доска с планом".to_string(),
        "- 16:35 — [Пошёл дождь · 4 мин](Wimm_A.meta.json)".into(),
        "- 18:00 — [Фото](Wimm_P3.meta.json): Скриншот [1]".into(),
        format!("- 19:00 — [{}…](a%20b%5B%D0%B9%5D.meta.json)", "я".repeat(119)),
        "- 20:00 — [x(1) · 3 мин](c.meta.json)".into(),
    ]);
}

#[test]
fn links_are_written_and_read_as_in_foundation() {
    let ascii: String = (32u8..127).map(char::from).chain(['й']).collect();
    assert_eq!(digest::answer(" ", &ascii), "[голос](%20!%22%23$%25&'()*+,-./0123456789:;%3C=%3E%3F@ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60\
        abcdefghijklmnopqrstuvwxyz%7B%7C%7D~%D0%B9)");
    let linked = |text| digest::linked(text);
    assert_eq!(linked("[a](x%20y.meta.json) [b](z%zz.meta.json)(c.meta.json) [q](dir/w.meta.json)"), ["x y.meta.json", "z%zz.meta.json", "w.meta.json"]);
    assert!(linked("](a.meta.json").is_empty());
    assert_eq!(linked("[x](a%ff.meta.json)"), ["a%ff.meta.json"]);
    assert_eq!(linked("[x](%D0%B9.meta.json)"), ["й.meta.json"]);
}

#[test]
fn opening_the_window_writes_nothing() {
    let journal = Journal::new();
    let opened = journal.open();
    assert_eq!((&opened["day"], &opened["file"], &opened["document"]), (&json!("2026-12-24"), &json!(null), &page(&[])));
    assert_eq!((&opened["since"], &opened["until"]), (&json!(at(24, 4, 0).timestamp_millis()), &json!(at(25, 4, 0).timestamp_millis())));
    assert_eq!(opened["prompts"].as_array().unwrap().len(), 2);
    assert_eq!(fs::read_dir(journal.store.recordings_dir()).unwrap().count(), 0);
    let other = journal.call("evening_open", json!({"day":"2026-03-01"})).unwrap();
    assert_eq!(other["document"]["title"], "Вечер, 1 марта");
}

#[test]
fn the_first_save_makes_the_note_and_the_next_ones_find_it() {
    let mut journal = Journal::new();
    let opened = journal.open();
    let first = page(&[("День", "- 16:35 — [a](a.meta.json)"), ("Что удивило?", "ответ"), ("Что было трудно?", ""), ("Мысли", "")]);
    let saved = journal.save(&opened, &first, json!("- 16:35 — [a](a.meta.json)"));
    assert_eq!((&saved["is_new"], &saved["is_written"]), (&json!(true), &json!(true)));
    let file = saved["file"].as_str().unwrap();
    let body = "# Вечер, 24 декабря\n\n## День\n\n- 16:35 — [a](a.meta.json)\n\n## Что удивило?\n\nответ\n\n## Мысли\n";
    assert_eq!((journal.body(file).as_str(), &saved["body"]), (body, &json!(body)));
    assert_eq!(journal.versions(file), ["# Вечер, 24 декабря\n", body]);
    let meta = Value::Object(journal.meta(file));
    let stamp = iso8601(journal.now);
    assert_eq!(meta["journal"], json!({
        "date":"2026-12-24", "prompts":opened["prompts"], "source":"fixed-v1",
        "digest":{"text":"- 16:35 — [a](a.meta.json)", "notes":["a.meta.json"], "builtAt":stamp},
    }));
    assert_eq!((&meta["title"], &meta["origin"]), (&json!("Вечер, 24 декабря"), &json!({"source":"studio-evening-journal"})));
    assert_eq!((&meta["fileExtension"], meta.get("createdAt")), (&json!("md"), None));
    assert!(meta["recordingId"].is_string() && meta.get("attachments").is_none());

    journal.now = at(25, 1, 0);
    let again = journal.open();
    assert_eq!((&again["file"], &again["body"], &again["digest"]), (&json!(file), &json!(body), &json!("- 16:35 — [a](a.meta.json)")));
    assert_eq!(journal.save(&again, &again["document"], json!(null))["is_written"], false);
    let closed = journal.call("evening_close", json!({"file":file})).unwrap();
    assert_eq!(journal.open()["closed_at"], closed["closed_at"]);
    assert_eq!(closed["closed_at"], json!(journal.now.timestamp_millis()));
    assert_eq!(fs::read_dir(journal.store.recordings_dir()).unwrap().filter(|entry| entry.as_ref().unwrap().path().extension().unwrap() == "md").count(), 1);
}

#[test]
fn a_text_from_another_device_is_kept_in_the_history() {
    let journal = Journal::new();
    let saved = journal.save(&journal.open(), &page(&[("Мысли", "раз")]), json!(null));
    let file = saved["file"].as_str().unwrap();
    let opened = journal.open();
    let phone = "# Вечер, 24 декабря\n\nс телефона\n";
    fs::write(journal.store.recordings_dir().join(file), phone).unwrap();
    let meta = json!({"noteCard":{"refined_text":"из карточки", "title":"t"}}).as_object().unwrap().clone();
    sidecar::upsert(&sidecar_path(&journal.store.recordings_dir().join(file)), meta).unwrap();
    let screen = journal.save(&opened, &page(&[("Мысли", "два")]), json!(null));
    assert_eq!(json!(journal.body(file)), screen["body"]);
    let versions = journal.versions(file);
    for text in [phone, "из карточки", opened["body"].as_str().unwrap(), screen["body"].as_str().unwrap()] {
        assert!(versions.iter().any(|version| version == text), "{text}");
    }
    let card = &journal.meta(file)["noteCard"];
    assert_eq!((&card["refined_text"], &card["title"]), (&screen["body"], &json!("t")));
    assert_eq!(card["refined_edited_at"], json!(journal.now.timestamp() as f64 - 978_307_200.0));
    // The card's text is the one that readers show.
    assert_eq!(journal.open()["body"], screen["body"]);
}

#[test]
fn nothing_is_replaced_that_cannot_be_read_or_kept() {
    let journal = Journal::new();
    let saved = journal.save(&journal.open(), &page(&[("Мысли", "раз")]), json!(null));
    let file = saved["file"].as_str().unwrap();
    let opened = journal.open();
    let two = json!({"day":opened["day"], "file":file, "body":opened["body"], "document":page(&[("Мысли", "два")]), "digest":null});
    // The history cannot be written: its folder is a file.
    let history = journal.store.base_dir().join("NoteHistory");
    fs::remove_dir_all(&history).unwrap();
    fs::write(&history, "").unwrap();
    assert_eq!(journal.call("evening_save", two.clone()), Err(Fault::Note(Refusal::NotSaved)));
    assert_eq!(json!(journal.body(file)), saved["body"]);
    fs::remove_file(&history).unwrap();
    let note = journal.store.recordings_dir().join(file);
    fs::write(&note, b"\xff").unwrap();
    assert_eq!(journal.call("evening_save", two), Err(Fault::Note(Refusal::Unreadable)));
    assert_eq!(fs::read(&note).unwrap(), b"\xff");
    // A second note would hide this one.
    fs::write(sidecar_path(&note), "{").unwrap();
    assert_eq!(journal.call("evening_open", json!({})), Err(Fault::Note(Refusal::Unreadable)));
}

#[test]
fn words_outlive_a_note_that_was_thrown_away() {
    let journal = Journal::new();
    let saved = journal.save(&journal.open(), &page(&[("Мысли", "раз")]), json!(null));
    let file = saved["file"].as_str().unwrap();
    let opened = journal.open();
    let note = journal.store.recordings_dir().join(file);
    fs::remove_file(sidecar_path(&note)).unwrap();
    fs::remove_file(&note).unwrap();
    // Without a change it stays away.
    assert_eq!(journal.save(&opened, &opened["document"], json!(null))["is_written"], false);
    let again = journal.save(&opened, &page(&[("Мысли", "раз и два")]), json!(null));
    assert_eq!(again["is_new"], true);
    assert_ne!(again["file"], json!(file));
    assert!(journal.body(again["file"].as_str().unwrap()).contains("раз и два"));
}

#[test]
fn a_spoken_answer_is_a_note_of_its_own() {
    let journal = Journal::new();
    let audio = "Wimm_2026-12-24_20-55-00_A1B2C3D4.m4a";
    fs::write(journal.store.recordings_dir().join(audio), "aac").unwrap();
    let asked = json!({"day":"2026-12-24", "file":audio, "text":" ответ ", "prompt":"Что удивило?", "document":page(&[("Что удивило?", "раньше"), ("Мысли", "")])});
    let told = journal.call("evening_answer", asked.clone()).unwrap();
    let line = "раньше\n\nответ ([голос](Wimm_2026-12-24_20-55-00_A1B2C3D4.meta.json))";
    assert_eq!(told, json!({"document":page(&[("Что удивило?", line), ("Мысли", "")]), "is_signed":true, "answers":[{"file":audio, "prompt":"Что удивило?"}]}));
    let meta = Value::Object(journal.meta(audio));
    assert_eq!(meta["origin"], json!({"source":"studio-evening-answer", "journalDate":"2026-12-24", "journalPrompt":"Что удивило?"}));
    assert_eq!(meta["transcription"]["localTranscript"], "ответ");
    // The words are on the page even when the recording's sidecar is broken.
    fs::write(sidecar_path(&journal.store.recordings_dir().join(audio)), "{").unwrap();
    let told = journal.call("evening_answer", asked).unwrap();
    assert_eq!((&told["is_signed"], &told["document"]["sections"][0]["body"]), (&json!(false), &json!(line)));
}

#[test]
fn an_untouched_digest_follows_and_an_edited_one_is_asked() {
    let journal = Journal::new();
    let notes = [
        note(at(24, 18, 0), "Вторая", "text", "b.meta.json", 0.0), note(at(24, 10, 0), "Первая", "text", "a.meta.json", 0.0),
        note(at(23, 10, 0), "Вчера", "text", "y.meta.json", 0.0), note(at(24, 11, 0), "Сам", "text", "Own.meta.json", 0.0),
        note(at(24, 12, 0), "Ответ", "voice", "v.meta.json", 1.0),
    ];
    let spoken = ("Что удивило?", "да ([голос](v.meta.json))");
    let ask = |sections: &[(&str, &str)], digest: Value, file: Value, how: &str| {
        let asked = json!({"day":"2026-12-24", "file":file, "document":page(sections), "digest":digest, "notes":notes, "how":how});
        journal.call("evening_digest", asked).unwrap()
    };
    let (a, b) = ("- 10:00 — [Первая](a.meta.json)", "- 18:00 — [Вторая](b.meta.json)");
    let both = format!("{a}\n{b}");
    // Nothing is written yet, so none of the notes is the evening's own.
    let all = format!("{a}\n- 11:00 — [Сам](Own.meta.json)\n{b}");
    let told = ask(&[spoken], json!(null), json!(null), "follow");
    assert_eq!(told["document"], page(&[("День", &all), spoken]));
    assert_eq!((&told["digest"], &told["missing"], &told["is_to_save"]), (&json!(all), &json!([]), &json!(false)));
    let told = ask(&[("День", a), spoken], json!(a), json!("Own.md"), "follow");
    assert_eq!((&told["digest"], &told["is_to_save"], told["notes"].as_array().unwrap().len()), (&json!(both), &json!(true), 2));
    let edited = format!("{a} и чай");
    let sections = [("День", edited.as_str()), spoken];
    let told = ask(&sections, json!(a), json!("Own.md"), "follow");
    assert_eq!((&told["document"], &told["digest"]), (&page(&sections), &json!(a)));
    assert_eq!((&told["missing"], &told["is_to_save"]), (&json!([b]), &json!(false)));
    let told = ask(&sections, json!(a), json!("Own.md"), "add_missing");
    assert_eq!(told["document"], page(&[("День", &format!("{edited}\n{b}")), spoken]));
    assert_eq!((&told["missing"], &told["is_to_save"]), (&json!([]), &json!(true)));
    let told = ask(&sections, json!(a), json!("Own.md"), "rebuild");
    assert_eq!((&told["document"], &told["is_to_save"]), (&page(&[("День", &both), spoken]), &json!(true)));
}

#[test]
fn photos_of_the_evening_are_known() {
    let journal = Journal::new();
    let add = |name: &str, meta: Value| {
        let file = journal.store.recordings_dir().join(name);
        fs::write(&file, "x").unwrap();
        fs::write(sidecar_path(&file), meta.to_string()).unwrap();
    };
    add("Wimm_2026-12-25_02-00-00_AAAAAAAA.jpg", json!({"origin":{"source":"studio-evening-photo", "assetId":"A/1", "sha256":"ab"}}));
    add("Wimm_2026-12-24_10-00-00_BBBBBBBB.jpg", json!({"origin":{"source":"clipboard", "sha256":"cd"}}));
    add("Wimm_2026-12-24_03-00-00_CCCCCCCC.jpg", json!({"origin":{"source":"studio-evening-photo", "sha256":"ef"}}));
    let told = journal.call("evening_photos", json!({"at":at(24, 12, 0).timestamp_millis()})).unwrap();
    assert_eq!(told, json!({
        "day":"2026-12-24", "since":at(24, 4, 0).timestamp_millis(), "until":at(25, 4, 0).timestamp_millis(), "assets":["A/1"], "hashes":["ab"],
    }));
}

#[test]
fn a_first_save_that_failed_half_way_leaves_no_second_note() {
    let journal = Journal::new();
    let opened = journal.open();
    let history = journal.store.base_dir().join("NoteHistory");
    fs::write(&history, "").unwrap();
    let asked = json!({"day":opened["day"], "file":null, "body":"", "document":page(&[("Мысли", "раз")]), "digest":"- a"});
    assert_eq!(journal.call("evening_save", asked.clone()), Err(Fault::Note(Refusal::NotSaved)));
    fs::remove_file(&history).unwrap();
    let saved = journal.call("evening_save", asked).unwrap();
    assert_eq!((&saved["is_new"], &saved["is_digest_saved"]), (&json!(false), &json!(true)));
    let files = fs::read_dir(journal.store.recordings_dir()).unwrap().filter(|entry| entry.as_ref().unwrap().path().extension().unwrap() == "md");
    assert_eq!(files.count(), 1);
    assert_eq!(journal.open()["body"], saved["body"]);
}

/// The note that another Mac made of the same evening, after the window opened here.
fn arrived(journal: &Journal, body: &str, digest: Value) -> String {
    let name = "Wimm_2026-12-24_20-00-00_0A0A0A0A.md";
    let file = journal.store.recordings_dir().join(name);
    fs::write(&file, body).unwrap();
    let digest = json!({"text":digest, "notes":[]});
    fs::write(sidecar_path(&file), json!({"journal":{"date":"2026-12-24", "prompts":["Своё?"], "digest":digest}}).to_string()).unwrap();
    name.into()
}

fn notes_of(journal: &Journal) -> usize {
    let files = fs::read_dir(journal.store.recordings_dir()).unwrap();
    files.filter(|entry| entry.as_ref().unwrap().path().extension().unwrap() == "md").count()
}

#[test]
fn a_first_save_joins_the_note_that_came_meanwhile() {
    let journal = Journal::new();
    let opened = journal.open();
    let there = "# Вечер, 24 декабря\n\nс телефона\n\n## День\n\n- a\n\n## Что удивило?\n\nтуман\n\n## Молоко\n\nкупить\n\n## Мысли\n\nраз\n";
    let file = arrived(&journal, there, json!("- a"));
    let here = page(&[("", "отсюда"), ("День", "- a\n- b"), ("Что удивило?", "снег"), ("Что было трудно?", "встать"), ("Молоко", "купить"), ("Мысли", "")]);
    let saved = journal.save(&opened, &here, json!("- a\n- b"));
    let body = "# Вечер, 24 декабря\n\nс телефона\n\nотсюда\n\n## День\n\n- a\n- b\n\n## Что удивило?\n\nтуман\n\nснег\n\n## Молоко\n\nкупить\n\n\
        ## Что было трудно?\n\nвстать\n\n## Мысли\n\nраз\n";
    assert_eq!((&saved["file"], &saved["body"], journal.body(&file).as_str()), (&json!(file), &json!(body), body));
    assert_eq!((&saved["is_new"], &saved["is_written"], &saved["is_merged"]), (&json!(false), &json!(true), &json!(true)));
    // All that the window needs to go on with that note.
    assert_eq!(saved["opened"], journal.open());
    assert_eq!((&saved["opened"]["digest"], &saved["opened"]["prompts"]), (&json!("- a\n- b"), &json!(["Своё?"])));
    assert_eq!(journal.versions(&file), [there, body]);
    assert_eq!(notes_of(&journal), 1);
    // The same once more adds nothing.
    let again = journal.save(&opened, &here, json!("- a\n- b"));
    assert_eq!((&again["body"], &again["is_written"], &again["is_merged"]), (&json!(body), &json!(false), &json!(true)));
    // From now on the page is saved as any other.
    let next = journal.save(&saved["opened"], &page(&[("Мысли", "два")]), json!(null));
    assert_eq!((&next["is_merged"], next.get("opened")), (&json!(false), None));
}

#[test]
fn of_two_digests_the_edited_one_stays() {
    for (there, made_there, here, made_here, day, made) in [
        // Both as they were made: the window's is newer.
        ("- a", "- a", "- a\n- b", "- a\n- b", "- a\n- b", "- a\n- b"),
        ("- a и чай", "- a", "- a\n- b", "- a\n- b", "- a и чай", "- a"),
        ("- a", "- a", "- b и чай", "- b", "- b и чай", "- b"),
        ("- a и чай\n- c", "- a", "- c\n- b и сок", "- b", "- a и чай\n- c\n- b и сок", "- b"),
        ("", "- a", "- b", "- b", "- b", "- b"),
        // The window has none: that of the note goes on following the library.
        ("- a", "- a", "", "- b", "- a", "- a"),
    ] {
        let journal = Journal::new();
        let opened = journal.open();
        arrived(&journal, &format!("# Вечер, 24 декабря\n\n## День\n\n{there}\n"), json!(made_there));
        let saved = journal.save(&opened, &page(&[("День", here), ("Мысли", "раз")]), json!(made_here));
        let now = journal.open();
        assert_eq!(now["document"], page(&[("День", day), ("Мысли", "раз")]), "{there} + {here}");
        assert_eq!((&now["digest"], &saved["is_digest_saved"]), (&json!(made), &json!(true)), "{there} + {here}");
        // Where it is the window's page, there is nothing to show.
        assert_eq!((&saved["is_merged"], saved.get("opened").is_some()), (&json!(day != here), day != here), "{there} + {here}");
    }
}

#[test]
fn a_note_that_cannot_be_read_is_not_no_note() {
    let journal = Journal::new();
    let opened = journal.open();
    let file = journal.store.recordings_dir().join(arrived(&journal, "# Вечер, 24 декабря\n\nс телефона\n", json!("")));
    let asked = json!({"day":opened["day"], "file":null, "body":"", "document":page(&[("Мысли", "раз")]), "digest":null});
    let sidecar = fs::read(sidecar_path(&file)).unwrap();
    fs::write(sidecar_path(&file), "{").unwrap();
    assert_eq!(journal.call("evening_save", asked.clone()), Err(Fault::Note(Refusal::Unreadable)));
    fs::write(sidecar_path(&file), sidecar).unwrap();
    fs::write(&file, b"\xff").unwrap();
    assert_eq!(journal.call("evening_save", asked), Err(Fault::Note(Refusal::Unreadable)));
    assert_eq!((notes_of(&journal), fs::read(&file).unwrap()), (1, b"\xff".to_vec()));
}

#[test]
fn a_digest_that_was_not_saved_is_saved_with_the_same_text() {
    let journal = Journal::new();
    let sections = page(&[("День", "- a"), ("Мысли", "раз")]);
    let saved = journal.save(&journal.open(), &sections, json!(null));
    let file = saved["file"].as_str().unwrap();
    let note = journal.store.recordings_dir().join(file);
    let opened = journal.open();
    let sidecar = fs::read(sidecar_path(&note)).unwrap();
    fs::write(sidecar_path(&note), "{").unwrap();
    assert_eq!(journal.save(&opened, &sections, json!("- a"))["is_digest_saved"], false);
    fs::write(sidecar_path(&note), sidecar).unwrap();
    let again = journal.save(&opened, &sections, json!("- a"));
    assert_eq!((&again["is_digest_saved"], &again["is_written"]), (&json!(true), &json!(false)));
    assert_eq!(journal.open()["digest"], "- a");
    // Once it is there, nothing is written.
    let before = fs::metadata(sidecar_path(&note)).unwrap().modified().unwrap();
    assert_eq!(journal.save(&opened, &sections, json!("- a"))["is_digest_saved"], true);
    assert_eq!(fs::metadata(sidecar_path(&note)).unwrap().modified().unwrap(), before);
    // A note that was thrown away gets no sidecar for it.
    fs::remove_file(sidecar_path(&note)).unwrap();
    fs::remove_file(&note).unwrap();
    assert_eq!(journal.save(&opened, &sections, json!("- a и b"))["is_digest_saved"], false);
    assert_eq!(fs::read_dir(journal.store.recordings_dir()).unwrap().count(), 0);
}

/// The zone is the process's, so each one gets a process of its own.
#[test]
fn every_moment_is_within_the_evening_it_belongs_to() {
    const CHILD: &str = "WIMM_EVENING_ZONE";
    if std::env::var_os(CHILD).is_none() {
        for zone in ["Europe/Berlin", "America/New_York", "America/Santiago", "Africa/Cairo", "Australia/Lord_Howe"] {
            let mut child = std::process::Command::new(std::env::current_exe().unwrap());
            child.args(["evening::tests::every_moment_is_within_the_evening_it_belongs_to", "--exact"]).env("TZ", zone).env(CHILD, zone);
            let run = child.output().unwrap();
            let told = String::from_utf8_lossy(&run.stdout);
            assert!(run.status.success() && told.contains("1 passed"), "{zone}: {told}");
        }
    }
    let first = Local.with_ymd_and_hms(2026, 1, 1, 12, 0, 0).unwrap();
    for quarters in 0..365 * 96 {
        let moment = first + TimeDelta::minutes(15 * quarters);
        let (from, until) = evening(day_of(moment), &Local);
        assert!(from <= moment && moment < until, "{moment} is not between {from} and {until}");
    }
    // What is written in such a night in Berlin is there when the window opens again.
    let mut journal = Journal::new();
    for night in ["2026-03-29T02:30:00Z", "2026-10-26T02:30:00Z"] {
        journal.now = DateTime::parse_from_rfc3339(night).unwrap().with_timezone(&Local);
        let saved = journal.save(&journal.open(), &page(&[("Мысли", "ночью")]), json!(null));
        assert_eq!(journal.open()["file"], saved["file"], "{night}");
    }
}

#[test]
fn a_day_out_of_all_calendars_is_refused() {
    let journal = Journal::new();
    for day in ["262142-12-31", "-262143-01-01", "+10000-01-01", "0000-12-31", "2026-02-30", ""] {
        assert_eq!(journal.call("evening_open", json!({"day":day})), Err(Fault::Invalid), "{day}");
    }
    for at in [i64::MIN, i64::MAX, 8_210_266_876_799_999, -8_334_601_228_800_000] {
        assert_eq!(journal.call("evening_photos", json!({"at":at})), Err(Fault::Invalid), "{at}");
    }
    assert!(journal.call("evening_open", json!({"day":"9999-12-31"})).is_ok());
}
