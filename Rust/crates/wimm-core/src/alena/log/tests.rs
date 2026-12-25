use std::fs::File;
use std::time::SystemTime;

use chrono::{FixedOffset, MappedLocalTime, NaiveDateTime};

use super::*;

fn library() -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    fs::create_dir_all(folder(&store)).unwrap();
    (dir, store)
}

fn at(text: &str) -> DateTime<Utc> {
    text.parse().unwrap()
}

fn asked(source: &str, request: &str, answer: &str) -> Exchange {
    let note = (source != TYPED && source != CHECK_IN).then(|| "заметка **Алёна:** в тексте".to_string());
    Exchange { request: request.into(), answer: answer.into(), note, context: String::new(), source: source.into() }
}

fn put(store: &Store, name: &str, date: DateTime<Utc>, source: &str, request: &str) -> PathBuf {
    let file = folder(store).join(name);
    fs::write(&file, asked(source, request, "ответ\n\nвторой абзац").text(date)).unwrap();
    file
}

fn requests(replies: &[Reply]) -> Vec<&str> {
    replies.iter().map(|reply| reply.request.as_str()).collect()
}

#[test]
fn a_file_has_the_shape_on_disk() {
    let (_dir, store) = library();
    fs::remove_dir(folder(&store)).unwrap();
    let now = at("2026-12-01T10:00:00.9Z");
    let exchange = Exchange {
        request: "где ключи?".into(),
        answer: "На полке.".into(),
        note: Some("Алёна, где ключи?".into()),
        context: "### notes_today {}\n\n{}".into(),
        source: "Recordings/x.m4a".into(),
    };
    let file = save(&store, &exchange, now).unwrap();
    assert_eq!(
        fs::read_to_string(&file).unwrap(),
        "# Алёна\n2026-12-01T10:00:00Z\nИсточник: Recordings/x.m4a\n\n**Запрос:** где ключи?\n\n**Алёна:** На полке.\n\n\
         ## Текущая заметка\n\nАлёна, где ключи?\n\n## Прочитанный контекст\n\n### notes_today {}\n\n{}\n"
    );
    let name = file.file_name().unwrap().to_str().unwrap();
    assert!(name.len() == 39 && name.ends_with(".md") && !name[..36].contains(|c: char| c.is_ascii_lowercase()), "{name}");
    assert_eq!(fs::read_dir(folder(&store)).unwrap().count(), 1, "no temporary file is left");

    for (source, note) in [(TYPED, "(нет: вопрос набран текстом)"), (CHECK_IN, "(нет: Алёна заговорила сама после тишины)")] {
        let text = asked(source, "Тишина 5 мин.", "Как идёт?").text(now);
        assert!(text.ends_with(&format!("**Алёна:** Как идёт?\n\n## Текущая заметка\n\n{note}\n\n## Прочитанный контекст\n\n\n")), "{text}");
    }
}

#[test]
fn a_file_gives_its_parts_back() {
    let now = at("2026-12-01T10:00:00Z");
    let exchange = Exchange { context: "### notes_today {}\n\n{}".into(), ..asked("a.m4a", "вопрос", "ответ\n\nвторой абзац") };
    let text = exchange.text(now);
    let parts = Parts::of(&text).unwrap();
    let whole = Parts {
        date: now,
        source: "a.m4a",
        request: "вопрос",
        answer: "ответ\n\nвторой абзац",
        note: "заметка **Алёна:** в тексте",
        context: "\n### notes_today {}\n\n{}\n",
    };
    assert_eq!(parts, whole);

    // Cut after the answer, and with an answer still empty.
    let cut = "# Алёна\n2026-12-01T11:00:00+01:00\nИсточник: текст\n\n**Запрос:** да\n\n**Алёна:** ";
    assert_eq!(Parts::of(cut), Some(Parts { date: now, source: TYPED, request: "да", answer: "", note: "", context: "" }));
    let no_date = text.replace("2026-12-01T10:00:00Z", "вчера");
    for other in ["", "# Чужой файл", "# Алёна", "# Алёна\n2026-12-01T10:00:00Z\nИсточник: текст\n\n**Запрос:** да", no_date.as_str()] {
        assert_eq!(Parts::of(other), None, "{other}");
    }
}

/// A saved exchange pasted into the question is part of the question.
#[test]
fn a_pasted_exchange_stays_in_the_request() {
    let now = at("2026-12-01T10:00:00Z");
    let spoken = asked("a.m4a", "где ключи?", "На полке.").text(now);
    for request in ["почему?\n\n**Запрос:** где ключи?\n\n**Алёна:** На полке.\n\n**Алёна:** Нет.", &spoken] {
        let text = asked(TYPED, request, "Не знаю.").text(now);
        let parts = Parts::of(&text).unwrap();
        assert_eq!((parts.request, parts.answer, parts.note), (request, "Не знаю.", NO_TYPED_NOTE));
    }
    // Nobody speaks the heading, so there it is in the answer.
    let text = asked("a.m4a", "вопрос", "так:\n\n**Алёна:** привет").text(now);
    assert_eq!(Parts::of(&text).unwrap().request, "вопрос");
}

#[test]
fn the_day_shows_its_exchanges_oldest_first() {
    let (_dir, store) = library();
    let zone = FixedOffset::east_opt(3600).unwrap();
    for (name, date, source, request) in [
        ("e.md", "2026-12-01T22:59:59Z", "Recordings/x.m4a", "последний"),
        ("d.md", "2026-12-01T23:00:00Z", TYPED, "завтра"),
        ("c.md", "2026-11-30T23:00:00Z", TYPED, "первый"),
        ("b.md", "2026-11-30T22:59:59Z", TYPED, "вчера"),
        ("2.md", "2026-12-01T10:00:00Z", CHECK_IN, "Тишина 5 мин."),
        ("1.md", "2026-12-01T10:00:00Z", TYPED, "тогда же"),
        ("a.txt", "2026-12-01T10:00:00Z", TYPED, "не то окончание"),
    ] {
        put(&store, name, at(date), source, request);
    }
    fs::write(folder(&store).join("3.md"), "# Чужой файл").unwrap();
    fs::write(folder(&store).join("4.md"), b"# \xff").unwrap();
    let day = "2026-12-01".parse().unwrap();
    let shown = replies(&store, day, zone);
    assert_eq!(requests(&shown), ["первый", "тогда же", "Тишина 5 мин.", "последний"]);
    assert_eq!(shown.iter().map(|reply| (reply.is_typed, reply.is_check_in)).collect::<Vec<_>>(), [(true, false), (true, false), (false, true), (false, false)]);
    assert_eq!(shown[0].file, folder(&store).join("c.md"));

    // Not changed since the day began: not opened.
    File::options().write(true).open(&shown[0].file).unwrap().set_modified(SystemTime::from(at("2026-11-30T22:00:00Z"))).unwrap();
    assert_eq!(replies(&store, day, zone).len(), 3);
    assert!(replies(&Store::at(store.base_dir().join("none")), day, zone).is_empty());
}

#[test]
fn memory_is_the_past_day_without_check_ins() {
    let (_dir, store) = library();
    let now = Utc::now();
    let ago = |minutes: i64| now - TimeDelta::minutes(minutes);
    put(&store, "1.md", ago(10), "a.m4a", "вопрос");
    put(&store, "2.md", ago(25 * 60), "b.m4a", "старый");
    put(&store, "3.md", ago(21 * 60), TYPED, "набрал");
    put(&store, "4.md", ago(-1), TYPED, "ещё не спрошен");
    // More than are attached, and all of them newer than what he typed.
    for minute in 0..30 {
        put(&store, &format!("тишина {minute}.md"), ago(20 + minute), CHECK_IN, "Тишина 5 мин.");
    }
    assert_eq!(requests(&recent(&store, now, 5)), ["вопрос", "набрал"]);
    assert_eq!(recent(&store, now, 5)[0].answer, "ответ\n\nвторой абзац");
    assert_eq!(requests(&recent(&store, now, 1)), ["вопрос"]);
    assert_eq!(past_day(&store, now).len(), 32);
}

/// A zone where summer time starts at midnight of 1 April and ends at midnight of 1 October.
#[derive(Clone)]
struct Midnight;

impl TimeZone for Midnight {
    type Offset = FixedOffset;

    fn from_offset(_: &FixedOffset) -> Midnight {
        Midnight
    }

    fn offset_from_local_date(&self, _: &NaiveDate) -> MappedLocalTime<FixedOffset> {
        MappedLocalTime::None
    }

    fn offset_from_local_datetime(&self, local: &NaiveDateTime) -> MappedLocalTime<FixedOffset> {
        let hours = |hours: i32| FixedOffset::east_opt(hours * 3600).unwrap();
        match local.to_string().as_str() {
            "2026-04-01 00:00:00" | "2026-04-01 00:30:00" => MappedLocalTime::None,
            "2026-10-01 00:00:00" => MappedLocalTime::Ambiguous(hours(2), hours(3)),
            text if ("2026-04-01".."2026-10-01").contains(&text) => MappedLocalTime::Single(hours(3)),
            _ => MappedLocalTime::Single(hours(2)),
        }
    }

    fn offset_from_utc_date(&self, _: &NaiveDate) -> FixedOffset {
        FixedOffset::east_opt(7200).unwrap()
    }

    fn offset_from_utc_datetime(&self, _: &NaiveDateTime) -> FixedOffset {
        FixedOffset::east_opt(7200).unwrap()
    }
}

#[test]
fn a_day_starts_at_its_first_moment() {
    for (day, start) in [("2026-03-31", "2026-03-30T22:00:00Z"), ("2026-04-01", "2026-03-31T22:00:00Z"), ("2026-10-01", "2026-09-30T21:00:00Z")] {
        assert_eq!(day_start(day.parse().unwrap(), &Midnight), at(start), "{day}");
    }
}
