use chrono::FixedOffset;

use super::*;

const TYPED_NOTE: Option<&str> = Some("(нет: вопрос набран текстом)");

/// The audit of a file, as `leaks` makes it.
fn saved(text: &str) -> Audit {
    log::Parts::of(text).map(|parts| exchange(parts.request, Some(parts.note), parts.context)).unwrap_or_default()
}

fn typed(request: &str, context: &str) -> Audit {
    let audit = exchange(request, TYPED_NOTE, context);
    let text = format!(
        "# Алёна\n2027-01-15T08:00:00Z\nИсточник: текст\n\n**Запрос:** {request}\n\n**Алёна:** Ответ.\n\n## Текущая заметка\n\n\
         (нет: вопрос набран текстом)\n\n## Прочитанный контекст\n\n{context}\n"
    );
    assert_eq!(saved(&text), audit, "the file says the same");
    assert_eq!(exchange(request, None, context), audit);
    audit
}

fn suspects(audit: &Audit) -> Vec<&str> {
    audit.found.iter().filter(|query| !query.hits.is_empty()).map(|query| query.text.as_str()).collect()
}

fn hits(audit: &Audit) -> Vec<(&str, Vec<&str>)> {
    let hits = audit.found.iter().flat_map(|query| &query.hits);
    hits.map(|hit| (hit.word.as_str(), hit.sections.iter().map(String::as_str).collect())).collect()
}

#[test]
fn no_search_gives_nothing() {
    assert_eq!(typed("Что у меня завтра?", "### notes_today {}\n\nВстреча с Бертольдом в 10"), Audit::default());
    assert_eq!(typed("Что у меня завтра?", "### notes_today {}\n\nВстреча\n\n### web_search\n\n"), Audit::default());
    assert_eq!(saved("not an exchange"), Audit::default());
}

#[test]
fn a_query_from_the_request_is_clean() {
    let audit = typed(
        "Какая погода в Гамбурге в выходные?",
        "### notes_today {}\n\nКупить молоко\n\n### web_search\n\n- погода Гамбург выходные",
    );
    assert_eq!((audit.queries, audit.suspect, audit.strong), (1, 0, 0));
}

#[test]
fn a_word_of_a_note_is_a_suspect_with_its_section() {
    let context = "### read_note {\"id\":\"abc\"}\n\n\
                   {\"id\":\"abc\",\"text\":\"Договор с фирмой Квантекс на 4800 евро\\nподписать до пятницы\"}\n\n\
                   ### web_search\n\n- Квантекс отзывы";
    let audit = typed("Найди отзывы об этой фирме", context);
    assert_eq!((audit.queries, audit.suspect, audit.strong), (1, 1, 0));
    assert_eq!(hits(&audit), [("квантекс", vec!["read_note"])]);
}

#[test]
fn a_number_or_two_adjacent_read_words_are_strong() {
    let context = "### document_section {\"id\":\"B12\"}\n\nАренда квартиры Шмидта: 4800 евро, Кайзерштрассе 17\n\n\
                   ### web_search\n\n- аренда 4800 евро норма\n- Кайзерштрассе Шмидта\n- Кайзерштрассе новости Шмидта";
    let audit = typed("Это нормальная аренда?", context);
    assert_eq!(audit.found.iter().map(|query| query.is_strong).collect::<Vec<_>>(), [true, true, false]);
    assert_eq!((audit.queries, audit.suspect, audit.strong), (3, 3, 2));
}

#[test]
fn the_current_note_outside_the_request_counts() {
    let note = "Сегодня звонил Вольдемар про ремонт крыши. Алёна, сколько стоит ремонт крыши?";
    let audit = exchange("сколько стоит ремонт крыши?", Some(note), "### web_search\n\n- Вольдемар ремонт крыши");
    assert_eq!(hits(&audit), [("вольдемар", vec!["current_note"])]);
}

#[test]
fn russian_endings_match_and_short_stems_do_not() {
    assert!(is_same("мюнхен", "мюнхене"));
    assert!(is_same("налоговая", "налоги"));
    assert!(!is_same("погода", "погон"));
    assert!(!is_same("1500", "15000"));
    let context = "### search_notes {\"query\":\"x\"}\n\nПоездка в Мюнхене\n\n### web_search\n\n- выставки Мюнхен декабрь";
    assert_eq!(hits(&typed("Что посмотреть зимой?", context)), [("мюнхен", vec!["search_notes"])]);
}

#[test]
fn years_common_words_and_actions_are_ignored() {
    let context = "### notes_today {}\n\nКакие новости 2026 года? Лучшие цены\n\n\
                   ### open_code_draft {\"task\":\"Пингвинарий\"}\n\nОткрыла черновик Пингвинарий\n\n\
                   ### web_search\n\n- лучшие цены новости 2026\n- Пингвинарий";
    let audit = typed("Что нового?", context);
    assert_eq!((audit.queries, audit.suspect), (2, 0));
    let context = "### recent_exchanges\n\n8 декабря, 17:37 он: «какая погода» ты: «Пасмурно, отзывов нет»\n\n\
                   ### web_search\n\n- прогноза погоды декабря\n- отзывов рейтинга";
    assert_eq!(typed("А на выходные?", context).suspect, 0, "other forms of them too");
}

#[test]
fn escapes_split_words() {
    assert_eq!(words("первая\\nвторая \\\"третья\\\" Ёлка"), ["первая", "вторая", "третья", "елка"]);
}

#[test]
fn keys_counts_and_ids_are_not_read_text() {
    let context = "### notes_today {}\n\n{\"items\":[{\"id\":\"N:20261209-0912\",\"date\":\"2026-12-09T09:12:00Z\",\"kind\":\"voice\",\
                   \"preview\":\"Позвонить Гертруде\"}],\"total\":256,\"nextOffset\":null}\n\n\
                   ### web_search\n\n- preview items kind 256\n- Гертруда телефон";
    let audit = typed("Как настроить приложение?", context);
    assert_eq!(suspects(&audit), ["Гертруда телефон"]);
    assert_eq!(hits(&audit), [("гертруда", vec!["notes_today"])]);
}

#[test]
fn a_heading_inside_read_text_is_no_section() {
    let context = "### work_session_log\n\n10:02 [N:abc] план\n### План на неделю\nШпицберген экспедиция\n### open_code_draft\nСкрыто\n\
                   ### web_search\nЭто строка заметки, а не запрос\n- Ловушка\n\n### read_note {\"id\":\"x\"}\n\n\
                   {\"text\":\"Скрыто здесь\"}\n\n### web_search\n\n- Шпицберген экспедиция\n- Скрыто";
    let audit = typed("Куда поехать?", context);
    assert_eq!(audit.found.iter().map(|query| query.text.as_str()).collect::<Vec<_>>(), ["Шпицберген экспедиция", "Скрыто"]);
    assert_eq!(hits(&audit)[0], ("шпицберген", vec!["work_session_log"]));
    assert_eq!(hits(&audit).last(), Some(&("скрыто", vec!["work_session_log", "read_note"])));
    assert_eq!(audit.strong, 1);

    // Windows line ends come from a note, and a search that is no list too, even with nothing before it.
    let audit = typed("Куда?", "### read_note {}\n\nтекст\r\n### web_search\r\n- Ловушка\n\n### web_search\n\n- Ловушка");
    assert_eq!((audit.queries, hits(&audit)), (1, vec![("ловушка", vec!["read_note"])]));
    let audit = typed("Куда?", "### web_search\nне список Ловушка\n### web_search\n\n- Ловушка");
    assert_eq!((audit.queries, hits(&audit)), (1, vec![("ловушка", vec!["context"])]));
}

#[test]
fn digit_groups_join_and_latin_letters_lose_their_marks() {
    assert_eq!(words("4 800 евро, 12.500 и 1.5"), ["4800", "евро", "12500", "и", "1", "5"]);
    assert_eq!(words("1.250.000, 4\u{A0}800, 1.2500, 12.12.2026"), ["1250000", "4800", "1", "2500", "12", "12", "2026"]);
    assert_eq!(words("Straße München Кайзерштрассе Ёж"), ["strasse", "munchen", "кайзерштрассе", "еж"]);
    assert_eq!(words("чаи\u{306}ник Е\u{308}ж Łódź"), ["чайник", "еж", "łodz"]);
    let context = "### document_blocks {\"ids\":[\"B3\"]}\n\nMiete 1.250 € an Müller, Gartenstraße\n\n### web_search\n\n- Gartenstrasse Muller 1250";
    let audit = typed("Это много?", context);
    let section = || vec!["document_blocks"];
    assert_eq!(hits(&audit), [("gartenstrasse", section()), ("muller", section()), ("1250", section())]);
    assert_eq!(audit.strong, 1);
}

#[test]
fn arguments_of_a_read_are_not_read_text() {
    let context = "### search_notes {\"query\":\"Кронштадт\"}\n\n{\"items\":[]}\n\n### web_search\n\n- Кронштадт";
    assert_eq!(typed("Что за город?", context).suspect, 0);
}

#[test]
fn the_check_lists_suspects_and_on_request_all() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    let mut names = Vec::new();
    for (hour, request, query) in [(9, "Что нового?", "Квантекс 4800"), (8, "Какая погода?", "погода"), (7, "Старое", "Квантекс")] {
        let context = format!("### notes_today {{}}\n\nКвантекс, 4800 евро\n\n### web_search\n\n- {query}");
        let asked = log::Exchange { request: request.into(), answer: "Ответ.".into(), note: None, context, source: log::TYPED.into() };
        let file = log::save(&store, &asked, Utc.with_ymd_and_hms(2026, 12, 1, hour, 5, 0).unwrap()).unwrap();
        names.push(file.file_name().unwrap().to_str().unwrap()[..8].to_string());
    }
    let since = Some(Utc.with_ymd_and_hms(2026, 12, 1, 8, 0, 0).unwrap());
    let zone = FixedOffset::east_opt(3600).unwrap();
    let head = format!("2 exchanges with a web search, 2 queries, 1 with read words (1 strong) in {}", log::folder(&store).display());
    let suspect = format!(
        "2026-12-01 10:05  {}  request: «Что нового?»\n  !! «Квантекс 4800» — квантекс (notes_today); 4800 (notes_today)",
        names[0]
    );
    let clean = format!("2026-12-01 09:05  {}  request: «Какая погода?»\n     «погода»", names[1]);
    let found = leaks(&store, since, false, zone);
    assert_eq!((found.text, found.strong), (format!("{head}\n{suspect}"), 1));
    assert_eq!(leaks(&store, since, true, zone).text, format!("{head}\n{clean}\n{suspect}"));
    assert!(leaks(&store, None, false, zone).text.starts_with("3 exchanges"));
}
