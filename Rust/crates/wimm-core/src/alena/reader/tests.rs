use super::*;
use crate::alena::log::{save, Exchange, CHECK_IN, TYPED};
use crate::library::StudioLibrary;
use chrono::{NaiveTime, Timelike};
use std::fs;

const DOCUMENT: &str = "# Документ\n\n## Семья\n\nЖивут в Киле.\n\n## Работа\n\nДругая тема.";
const CURRENT: &str = "Wimm_2026-11-06_19-00-00_CCCCCCCC.txt";

struct Library {
    _dir: tempfile::TempDir,
    store: Store,
}

fn library(notes: &[(&str, &str)]) -> Library {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    store.ensure_dirs().unwrap();
    let library = Library { _dir: dir, store };
    for (name, text) in notes {
        library.write(name, text);
    }
    library
}

/// The moment of a clock in the user's zone.
fn local(text: &str) -> DateTime<Utc> {
    moment(&Local, text, false).unwrap()
}

/// The question's own note began at 19:00 and is 12 seconds long.
fn open(document: &str) -> Open {
    let source_date = local("2026-11-06T19:00");
    Open { document: Document::Text(document.into()), queue: None, source_date: Some(source_date), as_of: source_date + TimeDelta::seconds(12) }
}

impl Library {
    fn write(&self, name: &str, text: &str) {
        fs::write(self.store.recordings_dir().join(name), text).unwrap();
    }

    fn reader(&self, open: &Open) -> Reader {
        let notes = StudioLibrary::new(self.store.clone()).snapshot(CURRENT).unwrap();
        Reader::open(&self.store, Ok(Arc::new(notes)), open)
    }

    fn said(&self, at: DateTime<Utc>, source: &str, request: &str, answer: &str) {
        let exchange = Exchange { request: request.into(), answer: answer.into(), note: None, context: String::new(), source: source.into() };
        save(&self.store, &exchange, at).unwrap();
    }
}

impl Reader {
    fn json(&self, name: &str, arguments: Value) -> Value {
        let answer = self.read(name, &arguments.to_string());
        serde_json::from_str(&answer).unwrap_or_else(|_| panic!("{name}: {answer}"))
    }

    fn say(&self, name: &str, arguments: Value) -> String {
        self.read(name, &arguments.to_string())
    }
}

fn unread(code: &'static str, open: &Open) -> (Library, Reader) {
    let library = library(&[]);
    let reader = Reader::open(&library.store, Err(code), open);
    (library, reader)
}

fn previews(page: &Value) -> Vec<&str> {
    page["items"].as_array().unwrap().iter().map(|item| item["preview"].as_str().unwrap()).collect()
}

fn count(page: &Value) -> usize {
    page["items"].as_array().unwrap().len()
}

// MARK: - The document

#[test]
fn the_outline_leads_to_a_section_and_its_blocks() {
    let reader = library(&[]).reader(&open(DOCUMENT));
    assert_eq!(reader.read("document_outline", "{}"), concat!(
        r###"{"items":[{"bytes":99,"depth":1,"id":"b0","title":"# Документ"},{"bytes":40,"depth":2,"id":"b1","title":"## Семья"},"###,
        r###"{"bytes":39,"depth":2,"id":"b3","title":"## Работа"}],"total":3}"###));
    assert_eq!(reader.read("document_section", r#"{"id":"b1"}"#), concat!(
        r###"{"blocks":[{"id":"b1","section":"## Семья","text":"## Семья\n\n"},{"id":"b2","section":"## Семья","text":"Живут в Киле.\n\n"}],"###,
        r###""heading":{"bytes":40,"depth":2,"id":"b1","title":"## Семья"},"matches":[],"status":"complete","totalBlocks":2}"###));
    assert_eq!(reader.json("document_section", json!({"id":"b1", "offset":1}))["blocks"].as_array().unwrap().len(), 1);
    assert_eq!(reader.json("document_section", json!({"id":"нет"})),
               json!({"status":"not_found", "blocks":[], "matches":[], "totalBlocks":0}));
    assert_eq!(reader.read("document_blocks", r#"{"ids":["b2","b999999"]}"#), concat!(
        r###"{"blocks":[{"id":"b2","path":"# Документ › ## Семья","section":"## Семья","text":"Живут в Киле.\n\n"}],"###,
        r###""missing":["b999999"]}"###));
    let transcript = reader.transcript();
    assert!(transcript.starts_with("### document_outline {}\n\n{\"items\""), "{transcript}");
    assert!(transcript.contains("\n\n### document_section {\"id\":\"b1\"}\n\n{\"blocks\""));
}

#[test]
fn a_search_in_the_document_names_what_it_left_out() {
    let reader = library(&[]).reader(&open(DOCUMENT));
    let found = reader.json("document_find", json!({"queries":[" Киле ", ""]}));
    assert_eq!(found["reports"], json!([{"query":"Киле", "status":"matched", "omittedForBudget":[], "unmatchedTerms":[]}]));
    let hit = found["blocks"].as_array().unwrap().iter().find(|block| block["text"].as_str().unwrap().contains("Киле")).unwrap();
    assert_eq!(hit["path"], "# Документ › ## Семья");
    assert_eq!(reader.json("document_find", json!({"query":"Киле"})), found);
    assert_eq!(reader.json("document_find", json!({"queries":["Марсель"]}))["reports"][0]["unmatchedTerms"], json!(["марсель"]));
    let six = json!({"queries":["а", "б", "в", "г", "д", "е"]});
    assert_eq!(reader.json("document_find", six)["reports"].as_array().unwrap().len(), 6);
    for arguments in [json!({}), json!({"queries":[]}), json!({"queries":[" "]}), json!({"queries":[], "query":"Киле"}), json!({"queries":[1]}),
                      json!({"queries":["а", "б", "в", "г", "д", "е", "ж"]})] {
        assert_eq!(reader.say("document_find", arguments.clone()), "error: supply 1–6 non-empty queries", "{arguments}");
    }
    assert_eq!(reader.json("document_find", json!({"queries":[1], "query":"Киле"})), found);
}

#[test]
fn a_missing_document_is_named() {
    let library = library(&[]);
    let nowhere = Document::Path(library.store.base_dir().join("нет.md"));
    for document in [Document::Text(String::new()), Document::Text("\u{FEFF}".into()), nowhere] {
        let reader = library.reader(&Open { document, ..open("") });
        for (name, arguments) in [("document_outline", json!({})), ("open_items", json!({})), ("document_find", json!({"query":"Киль"}))] {
            assert_eq!(reader.say(name, arguments), NO_DOCUMENT);
        }
        assert_eq!(reader.json("document_section", json!({"id":"b1"}))["status"], "not_found");
        assert_eq!(reader.json("document_blocks", json!({"ids":["b1"]})), json!({"blocks":[], "missing":["b1"]}));
    }
}

#[test]
fn a_document_in_a_file_stays_as_it_was_opened() {
    let library = library(&[]);
    let path = library.store.base_dir().join("me.md");
    fs::write(&path, format!("\u{FEFF}{DOCUMENT}")).unwrap();
    let open = Open { document: Document::Path(path.clone()), ..open("") };
    let reader = library.reader(&open);
    fs::write(&path, "# Другой").unwrap();
    assert_eq!(reader.json("document_outline", json!({}))["total"], 3);
    assert_eq!(library.reader(&open).json("document_outline", json!({}))["total"], 1);
    forget_document();
    assert_eq!(reader.json("document_outline", json!({}))["total"], 3);
}

#[test]
fn an_outline_has_100_headings_to_a_page() {
    let headings = |count: usize| (0..count).map(|i| format!("# Глава {i}\n\n")).collect::<String>();
    let whole = library(&[]).reader(&open(&headings(100))).json("document_outline", json!({}));
    assert_eq!((count(&whole), whole.get("nextOffset")), (100, None));
    let reader = library(&[]).reader(&open(&headings(101)));
    let first = reader.json("document_outline", json!({}));
    assert_eq!((count(&first), &first["nextOffset"], &first["total"]), (100, &json!(100), &json!(101)));
    let second = reader.json("document_outline", json!({"offset":100}));
    assert_eq!((count(&second), second.get("nextOffset")), (1, None));
    assert_eq!(reader.read("document_outline", r#"{"offset":500}"#), r#"{"items":[],"total":101}"#);
}

#[test]
fn a_section_and_a_search_stop_at_16000_bytes() {
    // The heading takes 5 bytes.
    let document = |last: usize| format!("# Q\n\n{}\n\n{}", "a".repeat(7_998), "b".repeat(last));
    let section = |document: &str| library(&[]).reader(&open(document)).json("document_section", json!({"id":"b0"}));
    assert_eq!(section(&document(7_995))["status"], "complete");
    let cut = section(&document(7_996));
    assert_eq!((&cut["status"], &cut["nextOffset"], &cut["totalBlocks"]), (&json!("partial"), &json!(2), &json!(3)));
    // One block that is too long is still read.
    let long = library(&[]).reader(&open(&format!("# Q\n\n{}", "a".repeat(20_000)))).json("document_section", json!({"id":"b0", "offset":1}));
    assert_eq!(long["status"], "complete");
    let find = |length: usize| {
        let reader = library(&[]).reader(&open(&format!("маяк {}", "a".repeat(length))));
        reader.json("document_find", json!({"query":"маяк"}))["reports"][0].clone()
    };
    assert_eq!(find(16_000 - 9)["status"], "matched");
    let left_out = find(16_000 - 8);
    assert_eq!((&left_out["status"], &left_out["omittedForBudget"]), (&json!("partial"), &json!(["b0"])));
}

#[test]
fn blocks_are_read_by_twenty_and_up_to_64000_bytes() {
    let paragraphs: String = (0..21).map(|i| format!("Абзац {i}.\n\n")).collect();
    let reader = library(&[]).reader(&open(&paragraphs));
    let ids = |count: usize| json!({"ids":(0..count).map(|i| format!("b{i}")).collect::<Vec<_>>()});
    assert_eq!(reader.json("document_blocks", ids(20))["blocks"].as_array().unwrap().len(), 20);
    for arguments in [ids(21), ids(0), json!({}), json!({"ids":"b1"}), json!({"ids":["b1", 2]})] {
        assert_eq!(reader.say("document_blocks", arguments), "error: supply 1–20 block IDs");
    }
    let read = |length: usize| library(&[]).reader(&open(&"a".repeat(length))).say("document_blocks", json!({"ids":["b0"]}));
    // The text alone fits, with its frame it does not.
    assert_eq!(read(64_000), "error: read exceeds 64000 bytes; request individual blocks or a smaller page");
    assert_eq!(read(64_001), "error: requested blocks exceed 64000 bytes; request fewer IDs");
    let frame = read(1).len() - 1;
    assert_eq!(read(64_000 - frame).len(), 64_000);
    assert!(read(64_001 - frame).starts_with("error: read exceeds"));
}

#[test]
fn open_matters_are_listed_as_previews_and_read_by_their_block() {
    let long = "Очень длинное дело. ".repeat(30);
    let marked = format!("Без главы. **[D3]**\n\n# Документ\n\n## Деньги\n\nВыяснить, пришла ли выплата за ноябрь. **[D7]**\n\n\
                          Просто абзац без метки.\n\n## Аренда\n\n{long}**[D12]**");
    let reader = library(&[]).reader(&open(&marked));
    let listed = reader.json("open_items", json!({}));
    assert_eq!(listed["items"][0], json!({"id":"b0", "number":3, "path":"", "preview":"Без главы. **[D3]**"}));
    assert_eq!((&listed["items"][1]["number"], &listed["items"][1]["path"]), (&json!(7), &json!("# Документ › ## Деньги")));
    assert_eq!(listed["items"][2]["preview"].as_str().unwrap().chars().count(), 200);
    assert_eq!((&listed["total"], listed.get("nextOffset")), (&json!(3), None));
    assert!(reader.say("document_blocks", json!({"ids":[listed["items"][2]["id"]]})).contains("[D12]"));
    let second = reader.json("open_items", json!({"offset":2}));
    assert_eq!((count(&second), &second["items"][0]["number"]), (1, &json!(12)));
    assert_eq!(library(&[]).reader(&open(DOCUMENT)).read("open_items", "{}"), "not_found: the document has no open matters marked [D…]");
}

#[test]
fn open_matters_have_80_to_a_page_and_36000_bytes() {
    let page = |count: usize, words: &str| {
        let document: String = (0..count).map(|i| format!("{words} **[D{i}]**\n\n")).collect();
        library(&[]).reader(&open(&document)).json("open_items", json!({}))
    };
    assert_eq!(page(80, "Дело").get("nextOffset"), None);
    assert_eq!(page(81, "Дело")["nextOffset"], 80);
    let long = page(81, &"\u{1F600}".repeat(200));
    let shown = count(&long);
    assert!(shown < 80 && long["nextOffset"] == shown, "{shown}");
    let bytes: usize = long["items"].as_array().unwrap().iter().map(|item| sorted(item).len() + 1).sum();
    let one = bytes / shown;
    assert!(bytes + 128 <= 36_000 && bytes + 128 + one > 36_000, "{bytes}");
}

#[test]
fn a_page_ends_at_its_last_byte_and_never_has_nothing() {
    let items = || [json!("aaaa"), json!("bbbb")].into_iter();
    assert_eq!(page(items(), 0, 2, 128 + 14), r#"{"items":["aaaa","bbbb"],"total":2}"#);
    assert_eq!(page(items(), 0, 2, 128 + 13), r#"{"items":["aaaa"],"nextOffset":1,"total":2}"#);
    assert_eq!(page(items(), 5, 9, 0), r#"{"items":["aaaa"],"nextOffset":6,"total":9}"#);
    assert_eq!(page(std::iter::empty(), usize::MAX, 2, 0), r#"{"items":[],"total":2}"#);
}

// MARK: - The notes

#[test]
fn the_note_before_and_the_last_hour_leave_out_this_note_and_later_ones() {
    let library = library(&[
        ("Wimm_2026-11-06_17-00-00_AAAAAAAA.txt", "Старое"), ("Wimm_2026-11-06_18-30-00_BBBBBBBB.aac", ""), (CURRENT, "Алёна, что я сказал?"),
        ("Wimm_2026-11-06_19-01-00_DDDDDDDD.txt", "Будущее"),
    ]);
    library.write("Wimm_2026-11-06_18-30-00_BBBBBBBB.meta.json",
                  r#"{"transcription":{"localTranscript":"Они живут в Киле","transcript":"Они живут у моря","provider":"parakeet"}}"#);
    let reader = library.reader(&open(""));
    let list = reader.json("notes_last_hour", json!({}));
    assert_eq!((&list["total"], previews(&list)), (&json!(1), vec!["Они живут у моря"]));
    assert_eq!(list["items"][0]["date"], iso8601(local("2026-11-06T18:30")));
    assert_eq!((&list["items"][0]["kind"], &list["items"][0]["speech"]), (&json!("audio"), &json!("speech")));
    let previous = reader.json("previous_note", json!({}));
    let text = previous["text"].as_str().unwrap();
    assert!(text.starts_with("date: ") && text.contains("Киле") && text.contains("у моря") && !text.contains("Старое"), "{text}");
    assert_eq!(previous["totalCharacters"], text.graphemes(true).count());
    assert_eq!(reader.json("read_note", json!({"id":previous["id"]})), previous);
    for id in ["../secret", CURRENT, "Wimm_2026-11-06_19-01-00_DDDDDDDD.txt", ""] {
        assert_eq!(reader.say("read_note", json!({"id":id})),
                   "not_found: no matching prior note; use an ID exactly as notes_today, notes_last_hour or search_notes returned it");
    }
    assert_eq!(reader.say("read_note", json!({"id":1})), "error: id required");
    assert!(!reader.transcript().contains("not_found"), "a refusal is no evidence");
}

/// The question is asked at the end of a long recording: the hour is the one before it began.
#[test]
fn the_last_hour_is_counted_from_the_start_of_the_note() {
    let library = library(&[
        ("Wimm_2026-11-06_17-59-59_AAAAAAAA.txt", "Рано"), ("Wimm_2026-11-06_18-00-00_BBBBBBBB.txt", "Ровно час"),
        ("Wimm_2026-11-06_18-59-59_DDDDDDDD.txt", "Только что"),
    ]);
    let late = Open { as_of: local("2026-11-06T20:30"), ..open("") };
    assert_eq!(previews(&library.reader(&late).json("notes_last_hour", json!({}))), ["Только что", "Ровно час"]);
}

#[test]
fn today_reaches_an_hour_back_after_midnight() {
    let library = library(&[
        ("Wimm_2026-11-05_22-59-59_AAAAAAAA.txt", "Рано"), ("Wimm_2026-11-05_23-10-00_BBBBBBBB.txt", "Поздно вечером"),
        ("Wimm_2026-11-06_00-00-00_DDDDDDDD.txt", "Полночь"),
    ]);
    let asked = |time: &str| {
        let date = local(time);
        library.reader(&Open { source_date: None, as_of: date, ..open("") }).json("notes_today", json!({}))
    };
    assert_eq!(previews(&asked("2026-11-06T00:05")), ["Полночь", "Поздно вечером"]);
    assert_eq!(previews(&asked("2026-11-06T19:00")), ["Полночь"]);
    assert_eq!(asked("2026-11-07T19:00"), json!({"items":[], "total":0}));
}

#[test]
fn a_period_has_50_notes_to_a_page_and_words_10() {
    let library = library(&[]);
    for i in 0..60 {
        library.write(&format!("Wimm_2026-11-06_{:02}-{:02}-00_{i:08}.txt", 1 + i / 6, i % 6 * 10), &format!("Запись {i} про маяк"));
    }
    let reader = library.reader(&open(""));
    let period = reader.json("search_notes", json!({"since":"2026-11-06"}));
    assert_eq!((count(&period), &period["total"], &period["nextOffset"]), (50, &json!(60), &json!(50)));
    assert_eq!(previews(&period)[0], "Запись 59 про маяк");
    let rest = reader.json("search_notes", json!({"since":"2026-11-06", "offset":50}));
    assert_eq!((count(&rest), rest.get("nextOffset")), (10, None));
    let words = reader.json("search_notes", json!({"query":" маяк "}));
    assert_eq!((count(&words), &words["total"], &words["nextOffset"]), (10, &json!(60), &json!(10)));
    assert_eq!(count(&reader.json("notes_today", json!({}))), 50);
    let hour = library.reader(&Open { source_date: Some(local("2026-11-06T11:00")), ..open("") });
    assert_eq!(count(&hour.json("notes_last_hour", json!({}))), 6);
    assert_eq!(reader.say("search_notes", json!({"query":"маяк", "offset":60})), r#"{"items":[],"total":60}"#);
}

#[test]
fn the_last_hour_has_20_notes_to_a_page() {
    let library = library(&[]);
    for i in 0..21 {
        library.write(&format!("Wimm_2026-11-06_18-{:02}-00_{i:08}.txt", 10 + i), "Маяк");
    }
    let page = library.reader(&open("")).json("notes_last_hour", json!({}));
    assert_eq!((count(&page), &page["nextOffset"], &page["total"]), (20, &json!(20), &json!(21)));
}

#[test]
fn a_list_of_long_previews_stops_at_24000_bytes() {
    let library = library(&[]);
    for i in 0..50 {
        library.write(&format!("Wimm_2026-11-06_12-{i:02}-00_{i:08}.txt"), &"я".repeat(300));
    }
    let page = library.reader(&open("")).json("notes_today", json!({}));
    let shown = count(&page);
    assert_eq!((&page["nextOffset"], &page["total"]), (&json!(shown), &json!(50)));
    assert_eq!(previews(&page)[0].chars().count(), 240);
    let one = sorted(&page["items"][0]).len() + 1;
    assert_eq!(shown, (24_000 - 128) / one);
}

#[test]
fn words_find_older_notes_but_not_the_note_that_asks() {
    let library = library(&[
        ("Wimm_2026-09-27_10-00-00_AAAAAAAA.txt", "Тётя Роза переехала в Киль весной."), ("Wimm_2026-11-05_10-00-00_BBBBBBBB.txt", "Купить хлеб."),
        (CURRENT, "Алёна, где живёт тётя Роза? Киль?"),
    ]);
    let reader = library.reader(&open(""));
    let found = reader.json("search_notes", json!({"query":"Киль"}));
    assert_eq!((&found["total"], previews(&found)), (&json!(1), vec!["Тётя Роза переехала в Киль весной."]));
    let read = reader.json("read_note", json!({"id":found["items"][0]["id"]}));
    assert!(read["text"].as_str().unwrap().contains("Тётя Роза"));
    for query in ["Марсель", "!!!"] {
        assert_eq!(reader.say("search_notes", json!({"query":query})),
                   "not_found: no note matches all of these words; try fewer or other words, or a wider period");
    }
}

#[test]
fn a_period_takes_in_its_last_day_and_a_bad_date_is_the_models_to_mend() {
    let library = library(&[
        ("Wimm_2026-11-04_23-59-59_AAAAAAAA.txt", "Позавчера"), ("Wimm_2026-11-05_00-00-00_BBBBBBBB.txt", "Утро вчера"),
        ("Wimm_2026-11-05_23-59-59_DDDDDDDD.txt", "Вечер вчера"), ("Wimm_2026-11-06_00-00-00_EEEEEEEE.txt", "Сегодня"),
        ("Wimm_2026-11-07_00-00-00_FFFFFFFF.txt", "Завтра"),
    ]);
    let reader = library.reader(&open(""));
    let list = |arguments: Value| previews(&reader.json("search_notes", arguments)).into_iter().map(str::to_string).collect::<Vec<_>>();
    assert_eq!(list(json!({"since":"2026-11-05", "until":" 2026-11-05 "})), ["Вечер вчера", "Утро вчера"]);
    assert_eq!(list(json!({"since":"2026-11-05T23:59", "until":"2026-11-30"})), ["Сегодня", "Вечер вчера"], "nothing after the question");
    assert_eq!(list(json!({"until":"2026-11-05T00:00"})), ["Позавчера"], "a moment is not in its own period");
    assert_eq!(list(json!({"query":"вчера", "since":"2026-11-05"})).len(), 2);
    assert_eq!(reader.say("search_notes", json!({"since":" вчера "})), "error: cannot read date вчера; use YYYY-MM-DD");
    for arguments in [json!({}), json!({"query":"  "}), json!({"since":20261105, "until":""})] {
        assert_eq!(reader.say("search_notes", arguments), "error: give query words, or since/until to list a period");
    }
    assert_eq!(reader.say("search_notes", json!({"since":"2026-10-01", "until":"2026-10-02"})),
               "not_found: no note matches this period; try fewer or other words, or a wider period");
}

#[test]
fn a_long_note_is_read_in_pages_of_12000_characters() {
    // Letters of two and three code points, one of them with no composed form.
    let library = library(&[("Wimm_2026-11-06_18-30-00_BBBBBBBB.txt", &format!("{}👨‍👩‍👧", "е\u{308}g\u{308}".repeat(6_500)))]);
    let reader = library.reader(&open(""));
    let first = reader.json("previous_note", json!({}));
    // The files are not read again for the next page.
    library.write("Wimm_2026-11-06_18-30-00_BBBBBBBB.txt", "Другое");
    let (text, total) = (first["text"].as_str().unwrap(), first["totalCharacters"].as_u64().unwrap() as usize);
    assert_eq!((text.graphemes(true).count(), &first["nextOffset"]), (12_000, &json!(12_000)));
    let second = reader.json("read_note", json!({"id":first["id"], "offset":12_000}));
    assert_eq!((second["text"].as_str().unwrap().graphemes(true).count(), second.get("nextOffset")), (total - 12_000, None));
    let whole = format!("{text}{}", second["text"].as_str().unwrap());
    assert!(whole.ends_with("👨‍👩‍👧") && whole.graphemes(true).count() == total);
    let last = reader.json("read_note", json!({"id":first["id"], "offset":total - 12_000}));
    assert_eq!(last.get("nextOffset"), None);
    let beyond = reader.json("read_note", json!({"id":first["id"], "offset":total}));
    assert_eq!((&beyond["text"], beyond.get("nextOffset")), (&json!(""), None));
}

// MARK: - Arguments

#[test]
fn arguments_are_an_object_with_an_offset_from_zero() {
    let reader = library(&[]).reader(&open(DOCUMENT));
    for arguments in ["", "[]", "null", "{", "\"{}\""] {
        assert_eq!(reader.read("document_outline", arguments), "error: arguments must be a JSON object", "{arguments}");
    }
    for offset in [json!(-1), json!("-1")] {
        assert_eq!(reader.say("document_outline", json!({"offset":offset})), "error: offset must be nonnegative");
    }
    for (offset, left) in [(json!(2), 1), (json!(2.0), 1), (json!("2"), 1), (json!(null), 3), (json!(1.5), 3), (json!("x"), 3), (json!([2]), 3)] {
        assert_eq!(count(&reader.json("document_outline", json!({"offset":offset}))), left, "{offset}");
    }
    let search = |query: &str, offset: i64| reader.say("search_notes", json!({"query":query, "since":"2026-11-01", "offset":offset}));
    assert_eq!(search("маяк", i64::MAX - 10), "error: offset is too large");
    assert_eq!(search("маяк", i64::MAX - 11), r#"{"items":[],"total":0}"#);
    assert_eq!(search("", i64::MAX - 50), "error: offset is too large");
    assert_eq!(search("", i64::MAX - 51), r#"{"items":[],"total":0}"#);
    for name in ["notes_today", "notes_last_hour", "document_outline"] {
        assert_eq!(reader.json(name, json!({"offset":i64::MAX})).get("nextOffset"), None);
    }
    assert_eq!(reader.read("my_recent_replies", "{}"), "error: unavailable read tool");
    assert_eq!(reader.read("document_section", "{}"), "error: id required (a heading ID from document_outline)");
}

#[test]
fn the_tools_are_told_in_one_order_with_schemas_that_parse() {
    let library = library(&[]);
    let names = |reader: &Reader| reader.tools().iter().map(|tool| tool.name).collect::<Vec<_>>();
    let without = names(&library.reader(&open("")));
    assert_eq!(without, ["previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline", "document_find",
                         "document_section", "document_blocks", "open_items"]);
    let reader = library.reader(&Open { queue: Some(Document::Text(String::new())), ..open("") });
    assert_eq!(names(&reader).last(), Some(&"secretary_questions"));
    for tool in reader.tools() {
        let schema: Value = serde_json::from_str(&tool.parameters).unwrap();
        assert!(schema["properties"].is_object() && !tool.description.is_empty(), "{}", tool.name);
    }
    let of = |name: &str| reader.tools().into_iter().find(|tool| tool.name == name).unwrap().parameters;
    assert_eq!(of("notes_today"), r#"{"type":"object","properties":{"offset":{"type":"integer","minimum":0}},"required":[]}"#);
    assert_eq!(of("read_note"), r#"{"type":"object","properties":{"id":{"type":"string"},"offset":{"type":"integer","minimum":0}},"required":["id"]}"#);
}

// MARK: - Questions of the secretary

#[test]
fn the_secretarys_questions_come_ten_to_a_page() {
    let library = library(&[]);
    let asked = |queue: String| library.reader(&Open { queue: Some(Document::Text(queue)), ..open("") });
    let reader = asked("# Очередь\n\n## Открытые вопросы\n\n- **Q12.** Когда переезд Розы? [S3]\n  - A) Весной\n  - B) Летом\n  - Рекомендую: b\n\n\
                        ## Закрытые\n\n- **Q3.** Старый вопрос.\n".into());
    assert_eq!(reader.read("secretary_questions", "{}"),
               r#"{"items":[{"number":12,"options":["a) Весной","b) Летом"],"recommend":"b","text":"Когда переезд Розы? [S3]"}],"total":1}"#);
    let many = |count: usize| {
        let items: String = (1..=count).map(|i| format!("- Q{i}. {}\n", "ё".repeat(590 + i))).collect();
        asked(format!("## Открытые вопросы\n\n{items}"))
    };
    assert_eq!(many(10).json("secretary_questions", json!({})).get("nextOffset"), None);
    let page = many(11).json("secretary_questions", json!({}));
    assert_eq!((count(&page), &page["nextOffset"], &page["items"][0]), (10, &json!(10), &json!({"number":11, "text":"ё".repeat(600)})));
    assert_eq!(page["items"][9]["text"].as_str().unwrap().chars().count(), 592);
    let missing = Some(Document::Path(library.store.base_dir().join("нет.md")));
    for queue in [None, missing] {
        let reader = library.reader(&Open { queue, ..open("") });
        assert_eq!(reader.read("secretary_questions", "{}"), "not_found: the secretary's question queue is not available");
        assert!(reader.tools().iter().all(|tool| tool.name != "secretary_questions"));
    }
}

// MARK: - Reading ahead, memory, sessions

#[test]
fn what_is_read_ahead_is_kept_as_evidence() {
    let library = library(&[
        ("Wimm_2026-11-05_21-00-00_AAAAAAAA.txt", "Вчерашнее"), ("Wimm_2026-11-06_08-15-00_BBBBBBBB.txt", "Утром про выплату"),
        ("Wimm_2026-11-06_18-30-00_DDDDDDDD.txt", "Вечерняя запись"),
    ]);
    let reader = library.reader(&open(&format!("{DOCUMENT}\n\n## Деньги\n\nВыяснить выплату за ноябрь. **[D7]**")));
    let context = reader.preload(true).unwrap();
    let expected = ["document_outline", "open_items", "notes_today"].map(|name| (name, reader.read(name, "{}")));
    let told = |frame: fn(&str, &str) -> String| expected.iter().map(|(name, page)| frame(name, page)).collect::<Vec<_>>().join("\n\n");
    assert_eq!(context, told(|name, page| format!("{name}:\n{page}")));
    assert!(reader.transcript().starts_with(&told(|name, page| format!("### {name} {{}}\n\n{page}"))));
    assert!(context.contains("Утром про выплату") && context.contains("Вечерняя запись") && !context.contains("Вчерашнее"));
}

#[test]
fn notes_that_cannot_be_read_are_said_and_the_document_still_answers() {
    let (library, reader) = unread("library_unreadable", &open(DOCUMENT));
    library.said(open("").as_of - TimeDelta::minutes(5), "Recordings/a.m4a", "готово", "Отлично.");
    let said = "error: the user's notes cannot be read right now (library_unreadable); say so and do not guess what they contain; \
                the document tools still work";
    for (name, arguments) in [("search_notes", json!({"query":"Киль"})), ("notes_today", json!({})), ("notes_last_hour", json!({})),
                              ("previous_note", json!({})), ("read_note", json!({"id":"AB12CD34"}))] {
        assert_eq!(reader.say(name, arguments), said, "{name}");
    }
    assert_eq!(reader.preload(true).unwrap_err(), "library_unreadable");
    assert_eq!(reader.transcript(), "", "a failed read ahead leaves nothing behind");
    let context = reader.preload(false).unwrap();
    assert!(context.contains("## Семья") && context.ends_with(said), "{context}");
    let log = reader.session_log(DateTime::<Utc>::MIN_UTC);
    assert!(log.starts_with("(заметки этой работы сейчас не читаются: library_unreadable; скажи об этом и не догадывайся, что в них)\n"));
    assert!(log.contains("ты: «Отлично.»"), "{log}");
}

#[test]
fn a_session_log_has_its_notes_oldest_first_and_then_her_replies() {
    let library = library(&[
        ("Wimm_2026-11-06_18-00-00_AAAAAAAA.txt", "До работы"), ("Wimm_2026-11-06_18-30-00_BBBBBBBB.txt", " Открыл форму\n"),
        ("Wimm_2026-11-06_18-40-00_DDDDDDDD.txt", "Приложил справку"), (CURRENT, "Алёна, что дальше"),
        ("Wimm_2026-11-06_19-01-00_EEEEEEEE.txt", "Потом"),
    ]);
    let since = local("2026-11-06T18:30");
    library.said(since - TimeDelta::minutes(15), "Recordings/a.m4a", "раньше", "Старое.");
    library.said(since + TimeDelta::minutes(15), "Recordings/a.m4a", "что дальше", "Справка.\n");
    library.said(since + TimeDelta::minutes(20), CHECK_IN, "Тишина 5 мин.", "Как идёт?");
    let reader = library.reader(&open(""));
    let id = |name: &str| reader.listed().unwrap().read(Some(name), local("2026-11-06T19:00").with_timezone(&Local)).unwrap().id.clone();
    let (first, second) = (id("Wimm_2026-11-06_18-30-00_BBBBBBBB.txt"), id("Wimm_2026-11-06_18-40-00_DDDDDDDD.txt"));
    let replies = "Твои реплики в этой работе, от новых к старым:\n18:50 он: «Тишина 5 мин.» ты: «Как идёт?»\n18:45 он: «что дальше» ты: «Справка.»";
    let log = format!("18:30 [N:{first}] Открыл форму\n18:40 [N:{second}] Приложил справку\n{replies}");
    assert_eq!(reader.session_log(since), log);
    assert_eq!(reader.transcript(), format!("### work_session_log\n\n{log}"));

    // To the byte: both notes, then only the newer one, which stays however long it is.
    let line = |id: &str, text: &str| format!("18:30 [N:{id}] {text}").len();
    let both = line(&first, "Открыл форму") + line(&second, "Приложил справку");
    let notes = |limit: usize| reader.session(since, limit).split("\nТвои").next().unwrap().to_string();
    assert_eq!(notes(both).lines().count(), 2);
    for limit in [both - 1, 0] {
        assert_eq!(notes(limit), format!("(ещё 1 более ранних записей не поместились: search_notes с since)\n18:40 [N:{second}] Приложил справку"));
    }
    assert_eq!(library.reader(&open("")).session_log(local("2026-11-06T18:59")), "");
}

#[test]
fn her_replies_in_a_session_are_clipped_and_limited() {
    let library = library(&[]);
    let as_of = open("").as_of;
    for i in 1..=16 {
        library.said(as_of - TimeDelta::minutes(i), "Recordings/a.m4a", &format!("вопрос {i}"), &"я".repeat(1_501));
    }
    let reader = library.reader(&open(""));
    let log = reader.session(as_of - TimeDelta::hours(1), usize::MAX);
    assert_eq!(log.lines().count(), 1 + 15);
    assert!(log.lines().nth(1).unwrap().ends_with(&format!("он: «вопрос 1» ты: «{}…»", "я".repeat(1_500))));
    assert_eq!(reader.session_log(as_of - TimeDelta::hours(1)).lines().count(), 1 + 7, "24 000 bytes");
}

#[test]
fn her_memory_is_five_exchanges_without_check_ins() {
    let library = library(&[]);
    let as_of = open("").as_of;
    let reader = library.reader(&open(""));
    assert_eq!(reader.recent_exchanges(None), None);
    library.said(as_of - TimeDelta::minutes(15), TYPED, "договор подписал", "Поняла.");
    library.said(as_of - TimeDelta::minutes(5), CHECK_IN, "Тишина 5 мин.", "Как идёт?");
    library.said(as_of - TimeDelta::minutes(1), "Recordings/a.m4a", "что делать", "Позвони в кассу.");
    let recent = reader.recent_exchanges(None).unwrap();
    assert_eq!(recent, "6 ноября, 18:45 (набрано текстом, заметки нет) он: «договор подписал» ты: «Поняла.»\n\
                        6 ноября, 18:59 он: «что делать» ты: «Позвони в кассу.»");
    assert_eq!(reader.transcript(), format!("### recent_exchanges\n\n{recent}"));
    // A long session, whose log has its own replies, does not push out what was said before it.
    for i in 0..20 {
        library.said(as_of - TimeDelta::seconds(i), "Recordings/a.m4a", "в работе", "Да.");
    }
    assert_eq!(reader.recent_exchanges(Some(as_of - TimeDelta::minutes(10))).unwrap().lines().count(), 1);
    assert_eq!(reader.recent_exchanges(None).unwrap().lines().count(), 5);
}

#[test]
fn a_question_about_a_past_day_brings_the_notes_of_that_day() {
    let outcome = format!("Я туда ходил. {}Сказали ждать до среды.", "Была очередь. ".repeat(25));
    let library = library(&[
        ("Wimm_2026-11-04_23-59-59_AAAAAAAA.txt", "Накануне"), ("Wimm_2026-11-05_23-00-00_BBBBBBBB.txt", &outcome),
        ("Wimm_2026-11-06_00-00-00_DDDDDDDD.txt", "На следующий день"),
    ]);
    let reader = library.reader(&open(""));
    // The question is asked on a Friday.
    let today = NaiveDate::from_ymd_opt(2026, 11, 6).unwrap();
    let context = reader.past_day("Я был в кассе в прошлый четверг. Что дальше?", today).unwrap();
    assert!(context.starts_with("search_notes {\"since\":\"2026-11-05\",\"until\":\"2026-11-05\"}:\n{\"items\":["), "{context}");
    assert!(context.contains("Я туда ходил") && !context.contains("ждать до среды"));
    assert!(!context.contains("Накануне") && !context.contains("На следующий день"));
    assert!(reader.transcript().starts_with("### search_notes {\"since\":\"2026-11-05\""));
    assert_eq!(reader.past_day("Что дальше?", today), None);
    // Read ahead before midnight, asked after it: on Friday «прошлая пятница» is a week ago, on Saturday it was yesterday.
    let friday = |today| reader.past_day("в прошлую пятницу", today).unwrap();
    assert!(friday(today).contains("2026-10-30") && friday(today.succ_opt().unwrap()).contains("2026-11-06"));
}

// MARK: - Dates

/// Central Europe in 2026, whatever zone the tests run in.
#[derive(Clone, Debug)]
struct Berlin;

impl Berlin {
    fn at(summer: bool) -> FixedOffset {
        FixedOffset::east_opt(if summer { 7_200 } else { 3_600 }).unwrap()
    }

    fn day(month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, month, day).unwrap()
    }
}

impl TimeZone for Berlin {
    type Offset = FixedOffset;

    fn from_offset(_: &FixedOffset) -> Berlin {
        Berlin
    }

    fn offset_from_local_date(&self, day: &NaiveDate) -> LocalResult<FixedOffset> {
        self.offset_from_local_datetime(&day.and_time(NaiveTime::MIN))
    }

    fn offset_from_local_datetime(&self, time: &NaiveDateTime) -> LocalResult<FixedOffset> {
        let is_hour = |day: NaiveDate| time.date() == day && time.hour() == 2;
        if is_hour(Berlin::day(3, 29)) {
            LocalResult::None
        } else if is_hour(Berlin::day(10, 25)) {
            LocalResult::Ambiguous(Berlin::at(true), Berlin::at(false))
        } else {
            LocalResult::Single(self.offset_from_utc_datetime(&(*time - TimeDelta::hours(1))))
        }
    }

    fn offset_from_utc_date(&self, day: &NaiveDate) -> FixedOffset {
        self.offset_from_utc_datetime(&day.and_time(NaiveTime::MIN))
    }

    fn offset_from_utc_datetime(&self, time: &NaiveDateTime) -> FixedOffset {
        let at = |day: NaiveDate| day.and_hms_opt(1, 0, 0).unwrap();
        Berlin::at((at(Berlin::day(3, 29))..at(Berlin::day(10, 25))).contains(time))
    }
}

/// What Swift's formatters made of the same texts in Berlin: the start and the end of a period.
#[test]
fn dates_are_read_as_swift_reads_them() {
    let read = |text: &str, is_end| moment(&Berlin, text, is_end).map(|date| date.to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
    for (text, since, until) in [
        ("2026-12-03", "2026-12-02T23:00:00.000Z", "2026-12-03T22:59:59.999Z"),
        ("2026-12-3", "2026-12-02T23:00:00.000Z", "2026-12-03T22:59:59.999Z"),
        ("2026-9-6", "2026-09-05T22:00:00.000Z", "2026-09-06T21:59:59.999Z"),
        ("2026/12/03", "2026-12-02T23:00:00.000Z", "2026-12-03T22:59:59.999Z"),
        ("2026.12.03", "2026-12-02T23:00:00.000Z", "2026-12-03T22:59:59.999Z"),
        ("2026-11-31", "2026-11-30T23:00:00.000Z", "2026-12-01T22:59:59.999Z"),
        ("2026-02-31", "2026-03-02T23:00:00.000Z", "2026-03-03T22:59:59.999Z"),
        ("2026-10-25", "2026-10-24T22:00:00.000Z", "2026-10-25T22:59:59.999Z"),
        ("2026-03-29", "2026-03-28T23:00:00.000Z", "2026-03-29T21:59:59.999Z"),
    ] {
        assert_eq!((read(text, false).as_deref(), read(text, true).as_deref()), (Some(since), Some(until)), "{text}");
    }
    for (text, date) in [
        ("2026-12-03T10:00", "2026-12-03T09:00:00.000Z"),
        ("2026-12-03T9:5", "2026-12-03T08:05:00.000Z"),
        ("2026-12-03T10:00:05", "2026-12-03T09:00:05.000Z"),
        ("2026-12-03 10:00", "2026-12-03T09:00:00.000Z"),
        ("2026-12-03  10:00", "2026-12-03T09:00:00.000Z"),
        ("2026-12-03T24:00", "2026-12-03T23:00:00.000Z"),
        ("2026-12-03T10:00:05Z", "2026-12-03T10:00:05.000Z"),
        ("2026-12-03T10:00:05z", "2026-12-03T10:00:05.000Z"),
        ("2026-12-03T24:00:00Z", "2026-12-04T00:00:00.000Z"),
        ("2026-12-03T10:00:05.25Z", "2026-12-03T10:00:05.250Z"),
        ("2026-12-03T10:00:05.9999Z", "2026-12-03T10:00:05.999Z"),
        ("2026-12-03T10:00:05.5+02:00", "2026-12-03T08:00:05.500Z"),
        ("2026-12-03T10:00:05+0230", "2026-12-03T07:30:05.000Z"),
        ("2026-12-03T10:00:05-0800", "2026-12-03T18:00:05.000Z"),
        ("2026-12-03T10:00:05+02", "2026-12-03T08:00:05.000Z"),
        ("2026-12-03T10:00:05+2", "2026-12-03T08:00:05.000Z"),
        ("2026-12-03T10:00:05Zx", "2026-12-03T10:00:05.000Z"),
        ("2026-12-03T10:00:05Z[Europe/Berlin]", "2026-12-03T10:00:05.000Z"),
        ("2026-12-03T10:00:05+02:00 CET", "2026-12-03T08:00:05.000Z"),
        ("2026-10-25T02:30", "2026-10-25T01:30:00.000Z"),
        ("2026-03-29T02:30", "2026-03-29T01:30:00.000Z"),
        ("2026-03-29T03:00", "2026-03-29T01:00:00.000Z"),
    ] {
        assert_eq!((read(text, false).as_deref(), read(text, true).as_deref()), (Some(date), Some(date)), "{text}");
    }
    for text in ["вчера", "20261203", "2026-12", "2026-13-01", "2026-0-3", "2026-12-0", "2026-12-32", "2026-12-03x", "2026-12-03T", "2026-12-03T10",
                 "2026-12-03T25:00", "2026-12-03T10:60", "2026-12-03T10:00:60", "2026-12-03T10:00:", "2026-12-03T10:00Z", "2026-12-03 10:00:05",
                 "2026-12-03 10:00:05Z", "2026-12-03 T10:00", "2026-12-03t10:00:05z", "2026-12-03T10:00:05.5", "2026-12-03T10:00:05.Z",
                 "2026-12-03T10:00:05,5Z", "+2026-12-03"] {
        assert_eq!(read(text, false), None, "{text}");
    }
}

/// Runs its check only in a zone like Berlin's, not in UTC.
#[test]
fn the_clock_of_this_computer_reads_the_same() {
    let summer = Local.from_utc_datetime(&Berlin::day(7, 1).and_time(NaiveTime::MIN)).offset().local_minus_utc();
    let winter = Local.from_utc_datetime(&Berlin::day(12, 1).and_time(NaiveTime::MIN)).offset().local_minus_utc();
    if (summer, winter) != (7_200, 3_600) {
        return;
    }
    for text in ["2026-03-29", "2026-10-25", "2026-03-29T02:30", "2026-03-29T03:00", "2026-10-25T01:59", "2026-10-25T02:30", "2026-10-25T03:00"] {
        for is_end in [false, true] {
            assert_eq!(moment(&Local, text, is_end), moment(&Berlin, text, is_end), "{text}");
        }
    }
}

#[test]
fn a_bound_goes_up_to_the_next_millisecond() {
    let at = |nanos: i64| DateTime::from_timestamp_nanos(1_000_000_000 + nanos);
    assert_eq!(to_millisecond(at(5_000_000)), at(5_000_000));
    assert_eq!(to_millisecond(at(5_000_001)), at(6_000_000));
    assert_eq!(to_millisecond(at(999_999_999)), at(1_000_000_000));
}
