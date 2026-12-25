use super::*;

const ID: &str = "6EFDD3A2-1B2C-4D5E-8F90-0123456789AB";
/// «ё» and «й» as two characters each, as macOS writes them in names.
const TWO_PART_YO: &str = "е\u{308}";

fn day(text: &str) -> NaiveDate {
    text.parse().unwrap()
}

/// The sentences after each piece; the last piece ends the reply.
fn cut(pieces: &[&str]) -> Vec<Vec<String>> {
    let mut sentences = Sentences::default();
    let last = pieces.len() - 1;
    pieces.iter().enumerate().map(|(at, piece)| sentences.append(piece, at == last)).collect()
}

#[test]
fn her_name_in_every_spelling_opens_a_request() {
    for text in [
        "Эй, Алёна, ответь",
        "эйалёна ответь",
        "Думаю вслух. ЭЙ АЛЁНА: ответь",
        "Эй-алена! ответь",
        "Алёна, ответь",
        "Мысль до. Алена ответь",
        "Эй —\nАлёна\u{a0}… ответь",
        "«Алёна» — ответь",
    ] {
        let rest = extract(text).unwrap();
        assert_eq!(rest.trim_start_matches(['…', '»', ' ', '—']), "ответь", "{text}");
    }
    assert_eq!(extract("Эйалёна — приём").unwrap(), "приём");
    assert_eq!(extract("Эй, Алёна").unwrap(), "");
    assert_eq!(extract("Алёна").unwrap(), "");
    assert_eq!(extract("Алёна, спроси: Алёна, где ты?").unwrap(), "спроси: Алёна, где ты?", "the first address counts");
}

#[test]
fn another_form_of_her_name_is_no_address() {
    let two_part = format!("ал{TWO_PART_YO}на, ответь");
    for text in [
        "Алёной звали вчера",
        "Расскажи об Алёне",
        "Эй Алёнка, привет",
        "Алёнка, приём",
        "шейалёна ответь",
        "Обычная заметка",
        "Алёна2, ответь",
        "",
        &two_part,
    ] {
        assert_eq!(extract(text), None, "{text}");
        assert_eq!(preface(text), "", "{text}");
    }
}

#[test]
fn the_thought_before_the_address_is_kept() {
    assert_eq!(preface("Мысль до. Алёна, ответь"), "Мысль до.");
    assert_eq!(preface("Мысль до. Эй, Алёна, задача для кода: тест"), "Мысль до.");
    assert_eq!(preface(" \nАлёна, ответь"), "");
}

#[test]
fn a_typed_request_loses_only_a_leading_name() {
    assert_eq!(typed("Алёна, где заметка?"), "где заметка?");
    assert_eq!(typed(" Эй, Алена: запусти секретаря"), "запусти секретаря");
    assert_eq!(typed("Что Алёна умеет?"), "Что Алёна умеет?");
    assert_eq!(typed(" без имени "), " без имени ");
    assert_eq!(typed("Алёна"), "");
}

#[test]
fn the_closing_word_stands_alone_after_a_pause() {
    for text in ["Что вчера? Приём.", "Готово, приём", "готово! ПРИЕМ?!", "Запиши…\nприём…", "Готово. Приём\n"] {
        assert!(is_over(text), "{text}");
    }
    let two_part = format!("Готово. При{TWO_PART_YO}м");
    for text in [
        "приём",
        "Приём.",
        "записался на приём",
        "Готово.приём",
        "Готово. приёма",
        "Готово. Приём, запиши",
        " . приём",
        "Готово. Приём.\n\n",
        "",
        &two_part,
    ] {
        assert!(!is_over(text), "{text}");
    }
}

#[test]
fn a_stop_is_a_whole_word() {
    for text in ["Алёна, хватит!", "СТОП", "замолчи.", "ну всё,стоп"] {
        assert!(is_stop(text, Surface::Studio), "{text}");
        assert!(is_stop(text, Surface::Phone), "{text}");
    }
    for text in ["автостоп", "стопка", "стоп1", "хватить", ""] {
        assert!(!is_stop(text, Surface::Studio), "{text}");
        assert!(!is_stop(text, Surface::Phone), "{text}");
    }
}

#[test]
fn the_phone_takes_a_stop_only_as_a_short_turn() {
    let long = "а потом сказал стоп машина";
    assert!(is_stop(long, Surface::Studio));
    assert!(!is_stop(long, Surface::Phone));
    assert!(is_stop("ну всё, хватит", Surface::Phone));
    assert!(!is_stop("ну всё уже хватит", Surface::Phone));
}

#[test]
fn a_past_weekday_is_a_day_of_the_last_week() {
    // The day after the clocks went back.
    let monday = day("2026-10-26");
    for (phrase, expected) in [
        ("в прошлое воскресенье", "2026-10-25"),
        ("прошлую среду", "2026-10-21"),
        ("В прошлый понедельник", "2026-10-19"),
        ("в прошлой четверг", "2026-10-22"),
        ("что было в ПРОШЛУЮ, субботу?", "2026-10-24"),
        ("в прошлый раз, в прошлый вторник", "2026-10-20"),
    ] {
        assert_eq!(past_weekday(phrase, monday), Some(day(expected)), "{phrase}");
    }
    for phrase in ["В четверг пойду туда", "На прошлой неделе", "прошлый", "прошлая среда", "в прошлый мой четверг", ""] {
        assert_eq!(past_weekday(phrase, monday), None, "{phrase}");
    }
}

#[test]
fn every_weekday_is_found_from_every_day() {
    let names = ["понедельник", "вторник", "среду", "четверг", "пятницу", "субботу", "воскресенье"];
    for today in day("2026-12-28").iter_days().take(7) {
        for (number, name) in names.iter().enumerate() {
            let found = past_weekday(&format!("в прошлый {name}"), today).unwrap();
            assert_eq!(found.weekday().num_days_from_monday() as usize, number, "{today} {name}");
            assert!((1..=7).contains(&(today - found).num_days()), "{today} {name}");
        }
    }
}

#[test]
fn her_own_echo_is_not_a_cut_in() {
    let reply = "Твоя машина — Тойота RAV4 две тысячи десятого года.";
    let is = |text, skip| is_barge_in(text, reply, skip).is;
    assert!(!is("твоя машина тойота", 0));
    assert!(!is("машина ну", 0), "one foreign word may be a wrong hearing");
    assert!(!is("твою машину тойоту", 0), "the first four letters decide");
    assert!(!is("", 0));
    assert!(is("стоп", 0));
    assert!(is("Алёна", 0));
    assert!(is("подождите", 0));
    assert!(is("а какой пробег", 0));
    assert!(!is("а какой машина", 2), "the echo is not counted again");
    assert!(is(&format!("ал{TWO_PART_YO}на"), 0));
}

#[test]
fn words_known_as_echo_are_dropped() {
    let own = |text, skip| {
        let heard = is_barge_in(text, "", skip);
        (heard.own, heard.words)
    };
    assert_eq!(own("твоя машина, а какой пробег?", 2), ("а какой пробег?".into(), 5));
    assert_eq!(own(" а какой ", 0), ("а какой".into(), 2));
    assert_eq!(own("«а» какой", 0), ("«а» какой".into(), 2));
    assert_eq!(own("твоя машина", 5), (String::new(), 2));
    assert_eq!(own("твоя машина", 2), (String::new(), 2));
    assert_eq!(own("мо\u{301}й дом", 1), ("дом".into(), 2), "a stress mark does not split a word");
}

#[test]
fn only_the_heard_part_of_a_stopped_reply_is_kept() {
    let reply = "Нашла запись от вторника. Там про ключи от гаража.";
    assert_eq!(heard(reply, 25), "Нашла запись от вторника.");
    assert_eq!(heard(reply, 26), "Нашла запись от вторника.");
    assert_eq!(heard(reply, 0), "");
    assert_eq!(heard(reply, 10_000), reply);
    assert_eq!(heard("🙂 да", 2), "🙂");
    assert_eq!(heard("🙂 да", 4), "🙂 д");
    assert_eq!(heard("а🙂", 2), "а\u{fffd}", "half of an emoji breaks nothing");
}

#[test]
fn the_note_about_a_cut_in_says_what_was_heard() {
    assert_eq!(
        interruption_note("Нашла запись"),
        "[Пользователь остановил твой прошлый ответ. Он услышал только: «Нашла запись». Остальное до него не дошло.]"
    );
    assert_eq!(interruption_note(""), "[Пользователь остановил твой прошлый ответ до первых слов и его не слышал.]");
}

#[test]
fn brackets_and_formatting_are_not_spoken() {
    assert_eq!(spoken("Тойота RAV4 [N:ab12cd], сняли с учёта [b12]."), "Тойота RAV4, сняли с учёта.");
    assert_eq!(spoken("**Тойота** `x_y` # раз"), "Тойота xy  раз");
    assert_eq!(spoken("[] [а\nб] [в"), "[] [а\nб] [в");
    assert_eq!(spoken(&format!("а [{}]", "б".repeat(48))), "а");
    assert_eq!(spoken(&format!("а [{}]", "б".repeat(49))), format!("а [{}]", "б".repeat(49)));
}

#[test]
fn references_are_removed_with_the_space_before_them() {
    assert_eq!(without_citations(&format!("В Киле [N:{ID}, b12].")), "В Киле.");
    assert_eq!(without_citations(&format!("Так ты сказал ({ID}) вчера.")), "Так ты сказал вчера.");
    assert_eq!(without_citations(&format!("Запись {} тут", ID.to_lowercase())), "Запись тут");
    assert_eq!(without_citations("Да [b3] и [D2]."), "Да и.");
    assert_eq!(without_citations("Да\n[b3 ; D2,N:a-1]"), "Да");
    for text in ["[b3", "[b3,]", "[x]", "[B3]", "[заметка]", "[N:]", " конец ", ""] {
        assert_eq!(without_citations(text), text);
    }
    for text in [format!("x{ID}"), format!("{ID}0"), format!("_{ID}"), ID[1..].to_owned()] {
        assert_eq!(without_citations(&text), text);
    }
}

#[test]
fn a_question_or_an_offer_waits_for_an_answer() {
    for answer in [
        "Кому звонить?",
        "Если хочешь, я могу найти запись.",
        "Нашла две записи. если хочешь, покажу обе.",
        "Готово!\nЕсли хочешь, я проверю",
        "Записала [b12]. Если скажешь «да», я открою черновик.",
        "Если хочешь, на\u{438}\u{306}ду",
    ] {
        assert!(asks_the_user(answer), "{answer}");
    }
    for answer in [
        "Нашла две записи.",
        "Если хочешь есть, могу подождать.",
        "Если хочешь, позвони сам.",
        "Ты сказал, если хочешь, я могу",
        "Если хочешь, я могущественна.",
        "Если скажешь «», я открою.",
        "Если скажешь да, я открою.",
        "",
    ] {
        assert!(!asks_the_user(answer), "{answer}");
    }
}

#[test]
fn silence_is_the_agreed_word_alone() {
    for answer in ["", " \n", "ТИШИНА", "Тишина.", "«тишина»", "— тишина…", "..."] {
        assert!(is_silent(answer), "{answer}");
    }
    for answer in ["Тишина в доме?", "Как идёт справка?", "тишина тишина", "тишин"] {
        assert!(!is_silent(answer), "{answer}");
    }
}

#[test]
fn pieces_of_a_reply_become_sentences_once() {
    assert_eq!(
        cut(&["Версия 3.", "5 работает. След", "ующий ответ!\nЕщё", "", ""]),
        [vec![], vec!["Версия 3.5 работает."], vec!["Следующий ответ!"], vec![], vec!["Ещё"]]
    );
    let mut sentences = Sentences::default();
    assert_eq!(sentences.append("Ещё", true), ["Ещё"]);
    assert!(sentences.append("", true).is_empty());
    assert_eq!(cut(&["Раз.\n\n\nДва… Три?! Четыре"]), [["Раз.", "Два…", "Три?!", "Четыре"]]);
    assert_eq!(cut(&[" \n \n", "."]), [vec![], vec!["."]]);
}

#[test]
fn the_same_reply_gives_the_same_sentences_letter_by_letter() {
    let reply = "Да. Версия 3.5 работает, т.е. всё в порядке!\nСпроси ещё… Или нет?";
    let letters: Vec<String> = reply.chars().map(String::from).collect();
    let letters: Vec<&str> = letters.iter().map(String::as_str).collect();
    assert_eq!(cut(&letters).concat(), cut(&[reply]).concat());
}

#[test]
fn a_long_first_sentence_starts_at_its_first_pause() {
    assert_eq!(
        cut(&[
            "В заметке за последний час ты говорил, что встреча",
            " переносится на пятницу, после обеда. Второе, длинное",
            "",
        ]),
        [
            ["В заметке за последний час ты говорил,"],
            ["что встреча переносится на пятницу, после обеда."],
            ["Второе, длинное"]
        ]
    );
    assert_eq!(
        cut(&["Да, в заметке за последний час есть запись — о встрече в пятницу. "]),
        [["Да, в заметке за последний час есть запись —", "о встрече в пятницу."]]
    );
}

#[test]
fn a_short_clause_or_a_short_tail_keeps_the_first_sentence_whole() {
    assert_eq!(cut(&["Да, это так. "]), [["Да, это так."]]);
    assert_eq!(cut(&["Встреча переносится на следующую пятницу, вот. "]), [["Встреча переносится на следующую пятницу, вот."]]);
    // Exactly at the limits: 30 characters before the pause, 15 after it.
    let head = "а".repeat(30);
    assert_eq!(cut(&[&format!("{head}, {}. ", "б".repeat(15))])[0].len(), 2);
    assert_eq!(cut(&[&format!("{head}, {}. ", "б".repeat(14))])[0].len(), 1);
    assert_eq!(cut(&[&format!("{}, {}. ", &head[2..], "б".repeat(15))])[0].len(), 1);
}
