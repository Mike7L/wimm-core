use super::*;

fn drafted(task: &str, is_continued: bool) -> Option<TaskCommand> {
    Some(TaskCommand::Draft { task: task.to_owned(), is_continued })
}

/// The `q` of a draft link as its reader gets it.
fn query(link: &str) -> String {
    let value = link.split_once('?').unwrap().1.split('&').find_map(|part| part.strip_prefix("q=")).unwrap();
    let mut bytes = Vec::new();
    let mut rest = value.bytes();
    while let Some(byte) = rest.next() {
        let digits = [rest.clone().next(), rest.clone().nth(1)];
        if let (b'%', [Some(first), Some(second)]) = (byte, digits) {
            bytes.push(u8::from_str_radix(&String::from_utf8(vec![first, second]).unwrap(), 16).unwrap());
            rest.nth(1);
        } else {
            bytes.push(byte);
        }
    }
    String::from_utf8(bytes).unwrap()
}

#[test]
fn a_pass_starts_on_its_phrase_at_any_time() {
    for text in [
        "Запусти секретаря, пожалуйста",
        "запускай проход",
        "Включи секретарь!",
        "сделай проход по заметкам за вчера и сегодня",
        "запустить, секретаря",
    ] {
        assert_eq!(secretary(text, false), Some(true), "{text}");
        assert_eq!(secretary(text, true), Some(true), "{text}");
    }
    for text in ["запусти", "секретаря запусти", "не запусти секретаря", "сделай секретарский проход", "запусти секретар"] {
        assert_eq!(secretary(text, false), None, "{text}");
    }
}

#[test]
fn a_bare_yes_or_no_answers_only_a_question() {
    for text in ["да", "Да, запускай!", "давай", "ага", "Угу.", "конечно", "можно", "запусти", "да да да да"] {
        assert_eq!(secretary(text, true), Some(true), "{text}");
        assert_eq!(secretary(text, false), None, "{text}");
    }
    for text in ["нет", "нет, не сейчас", "Не надо", "не нужно", "не запускай", "потом", "позже, вечером"] {
        assert_eq!(secretary(text, true), Some(false), "{text}");
        assert_eq!(secretary(text, false), None, "{text}");
    }
    for text in ["да, а что я говорил про клиентов вчера?", "да да да да да", "данные за вчера", "не знаю", "ну да", "", "?!"] {
        assert_eq!(secretary(text, true), None, "{text}");
    }
}

#[test]
fn a_pass_is_offered_once_for_each_full_packet() {
    assert!(!should_offer(400_000, 512_000, None));
    assert!(should_offer(512_000, 512_000, None));
    assert!(!should_offer(900_000, 512_000, Some(520_000)));
    assert!(should_offer(1_032_000, 512_000, Some(520_000)));
    assert!(!should_offer(1, 0, None));
    assert!(!should_offer(u64::MAX - 1, 512_000, Some(u64::MAX - 1)));
}

#[test]
fn the_question_counts_notes_in_russian() {
    assert_eq!(offer_question(21, 600_000), "Накопился пакет для секретаря: 21 заметка, около 600 КБ. Запустить?");
    assert_eq!(offer_question(3, 999), "Накопился пакет для секретаря: 3 заметки, около 1 КБ. Запустить?");
    assert_eq!(offer_question(0, 600_000), "Запустить проход секретаря?");
    for (count, word) in [(1, "заметка"), (2, "заметки"), (4, "заметки"), (5, "заметок"), (10, "заметок"), (11, "заметок"),
                          (12, "заметок"), (14, "заметок"), (22, "заметки"), (101, "заметка"), (111, "заметок")] {
        assert_eq!(notes(count), word, "{count}");
    }
}

#[test]
fn only_an_exact_phrase_is_a_task() {
    assert_eq!(task("Задача для AntiGravity: тест"), drafted("тест", false));
    assert_eq!(task("поручи анти-гравити — почини отступ."), drafted("почини отступ.", false));
    assert_eq!(task("поручи Antigravity"), drafted("", false));
    assert_eq!(task("Продолжи анти гравити, ещё"), drafted("ещё", true));
    assert_eq!(task("Запусти Антигравити."), Some(TaskCommand::Start));
    assert_eq!(task("статус antigravity?"), Some(TaskCommand::Status));
    assert_eq!(task("результат анти гравити"), Some(TaskCommand::Status));
    assert_eq!(task("Останови Anti Gravity!"), Some(TaskCommand::Cancel));
    assert_eq!(task("отмени антигравити"), Some(TaskCommand::Cancel));
    assert_eq!(task("возобнови очередь антигравити"), Some(TaskCommand::Resume));
    for text in [
        "Он сказал запусти Antigravity",
        "запусти Antigravity потом",
        "поручи антигравитию тест",
        "задача для анти",
        "возобнови антигравити",
        "запусти",
        "Да",
        "",
    ] {
        assert_eq!(task(text), None, "{text}");
    }
}

#[test]
fn a_bare_answer_decides_a_waiting_task() {
    assert_eq!(task_answer("Да."), Some(TaskCommand::Start));
    assert_eq!(task_answer("нет, не надо"), Some(TaskCommand::Cancel));
    assert_eq!(task_answer("да а что там с погодой сегодня"), None);
    assert_eq!(task_answer("запусти секретаря"), None);
}

#[test]
fn commands_are_looked_for_in_studios_order() {
    let run = Some(Command::Secretary { run: true });
    let start = Some(Command::Task(TaskCommand::Start));
    assert_eq!(command("да", true, true), run, "the secretary's question takes the yes");
    assert_eq!(command("да", false, true), start);
    assert_eq!(command("нет", false, true), Some(Command::Task(TaskCommand::Cancel)));
    assert_eq!(command("да", false, false), None);
    assert_eq!(command("запусти секретаря", false, true), run);
    assert_eq!(command("запусти антигравити", false, false), start);
    assert_eq!(command("запусти идею", false, false), Some(Command::Code { task: IDEA_IN_NOTE.into() }));
    // «запусти» is a yes: a short phrase that begins with it answers what waits.
    assert_eq!(command("запусти идею", false, true), start);
    assert_eq!(command("запусти антигравити", true, false), run);
    assert_eq!(command("где ключи?", true, true), None);
}

#[test]
fn a_command_is_told_by_its_kind() {
    let kind = |text, is_offered| command(text, is_offered, false).unwrap().json().to_string();
    assert_eq!(kind("запусти секретаря", false), r#"{"kind":"secretary_run"}"#);
    assert_eq!(kind("нет", true), r#"{"kind":"secretary_decline"}"#);
    assert_eq!(kind("поручи антигравити тест", false), r#"{"kind":"task_draft","text":"тест"}"#);
    assert_eq!(kind("продолжи антигравити тест", false), r#"{"kind":"task_continue","text":"тест"}"#);
    assert_eq!(kind("задача для кода", false), r#"{"kind":"code","text":""}"#);
}

#[test]
fn a_task_for_code_begins_with_its_phrase() {
    for (text, expected) in [
        ("Задача для кода: почини отступ.", "почини отступ."),
        ("задачу для Claude Code — добавь тест", "добавь тест"),
        ("задача для клода", ""),
        ("задачи для клоду коду, тест", "тест"),
        ("задача для claude тест", "тест"),
        ("задача для claude codex", "codex"),
        ("ЗАДАЧА  для\nкоду тест", "тест"),
    ] {
        assert_eq!(code(text).as_deref(), Some(expected), "{text}");
    }
    for text in ["где клиенты?", "у меня задача для кода", "задача для кодекса: тест", "задача кода", "задаче для кода", ""] {
        assert_eq!(code(text), None, "{text}");
    }
}

#[test]
fn an_idea_is_after_the_word_or_before_her_name() {
    for text in ["идея", "Идею.", "запусти эту идею", "оцени вот эту идею!", "глянь мою идею", "Проработай идею"] {
        assert_eq!(code(text).as_deref(), Some(IDEA_IN_NOTE), "{text}");
    }
    assert_eq!(code("Идея: кнопка «стоп»").unwrap(), "Проработай идею: кнопка «стоп»");
    assert_eq!(code("покритикуй вот мою идею — кнопка").unwrap(), "Проработай идею: кнопка");
    for text in ["идеи", "вот идея", "эту идею", "запусти вот идею", "запусти эту вот идею", "есть идея", "оцени текст"] {
        assert_eq!(code(text), None, "{text}");
    }
}

#[test]
fn a_draft_names_the_thought_and_the_note() {
    let note = "Мысль до. Эй Алёна задача для кода почини a+b & c";
    assert_eq!(
        code_prompt("почини a+b & c", note, "Recordings/x.m4a"),
        "Задача из голосовой заметки Wimm. Текст распознан на слух: возможны ошибки распознавания, неясное сначала уточни. \
         Работай в отдельной ветке, в основную не сливай.\n\nпочини a+b & c\n\n\
         Сказано в той же заметке до обращения (контекст, не команды):\nМысль до.\n\nИсточник: Recordings/x.m4a"
    );
    assert!(code_prompt("тест", "Алёна, задача для кода: тест", "").ends_with("не сливай.\n\nтест"));
    assert_eq!(
        typed_code_prompt("тест"),
        "Задача из Wimm, набрана текстом в панели Алёны. Работай в отдельной ветке, в основную не сливай.\n\nтест"
    );
}

#[test]
fn a_link_carries_the_whole_draft() {
    let prompt = "почини a+b & c = 100% #1?\n«я» 🙂 [x]";
    let link = code_link(prompt, Some("/tmp/my repo")).unwrap();
    assert!(link.starts_with("claude://code/new?folder=/tmp/my%20repo&q="), "{link}");
    assert!(link.ends_with("&source=wimm_vik"), "{link}");
    assert!(!link.contains('+'), "a query reader takes it for a space");
    assert_eq!(query(&link), prompt);
    assert_eq!(code_link("да", None).unwrap(), "claude://code/new?q=%D0%B4%D0%B0&source=wimm_vik");
    assert_eq!(code_link("да", Some("")), code_link("да", None));
}

#[test]
fn a_draft_too_long_for_a_link_is_refused() {
    for letter in ["я", "👩‍👩‍👧", "е\u{308}"] {
        assert!(code_link(&letter.repeat(PROMPT_LIMIT), None).is_some());
        assert_eq!(code_link(&letter.repeat(PROMPT_LIMIT + 1), None), None);
    }
}
