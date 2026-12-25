//! Fixed phrases that are answered without the model: the secretary's pass, a task for Antigravity, a draft for Claude Code.

use std::fmt::Write;

use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

use super::text::{after, after_pause, after_space, first_word, is_letter_or_digit, preface};

/// «Алёна, идея» with nothing after it: the idea is the thought before the address.
pub(crate) const IDEA_IN_NOTE: &str = "Проработай идею, сказанную в этой заметке до обращения.";

/// A draft link is passed whole or not at all; a longer task is refused, not cut.
const PROMPT_LIMIT: usize = 4_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Command {
    /// Start a pass, or leave the offered one.
    Secretary { run: bool },
    Task(TaskCommand),
    /// Open a draft; nothing runs until the user presses Enter there. Empty when the phrase has no task after it.
    Code { task: String },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum TaskCommand {
    Draft { task: String, is_continued: bool },
    Start,
    Status,
    Cancel,
    Resume,
}

impl Command {
    /// What the app acts on: `kind`, and `text` where the user said one.
    pub(crate) fn json(&self) -> Value {
        match self {
            Command::Secretary { run: true } => json!({"kind": "secretary_run"}),
            Command::Secretary { run: false } => json!({"kind": "secretary_decline"}),
            Command::Task(TaskCommand::Draft { task, is_continued: false }) => json!({"kind": "task_draft", "text": task}),
            Command::Task(TaskCommand::Draft { task, is_continued: true }) => json!({"kind": "task_continue", "text": task}),
            Command::Task(TaskCommand::Start) => json!({"kind": "task_start"}),
            Command::Task(TaskCommand::Status) => json!({"kind": "task_status"}),
            Command::Task(TaskCommand::Cancel) => json!({"kind": "task_cancel"}),
            Command::Task(TaskCommand::Resume) => json!({"kind": "task_resume"}),
            Command::Code { task } => json!({"kind": "code", "text": task}),
        }
    }
}

/// The fixed command that a request is, or None for a question to the model. `text` is the request after her name. `is_offered`: the
/// question about a pass was asked a short while ago. `task_waits`: a prepared task waits for a yes. The secretary's question
/// takes a bare yes first.
pub(crate) fn command(text: &str, is_offered: bool, task_waits: bool) -> Option<Command> {
    let secretary = secretary(text, is_offered).map(|run| Command::Secretary { run });
    let task = || task(text).or_else(|| task_answer(text).filter(|_| task_waits)).map(Command::Task);
    secretary.or_else(task).or_else(|| code(text).map(|task| Command::Code { task }))
}

// The secretary.

/// Some(true) starts a pass, Some(false) declines it. «запусти секретаря» works any time; a bare yes or no only answers a question.
/// A longer sentence after «да» is an ordinary question, not an answer.
fn secretary(text: &str, is_offered: bool) -> Option<bool> {
    let plain: String = text
        .chars()
        .flat_map(char::to_lowercase)
        .collect::<String>()
        .replace("е\u{308}", "е")
        .replace('ё', "е")
        .chars()
        .map(|c| if is_letter_or_digit(c) { c } else { ' ' })
        .collect();
    let words: Vec<&str> = plain.split_whitespace().collect();
    if let [verb, object, ..] = words[..] {
        let is_pass = object.starts_with("проход")
            || object.strip_prefix("секретар").is_some_and(|ending| ending.starts_with(['я', 'ь', 'ю', 'е']));
        if is_pass && matches!(verb, "запусти" | "запускай" | "запустить" | "включи" | "начни" | "сделай") {
            return Some(true);
        }
    }
    if !is_offered || words.len() > 4 {
        return None;
    }
    match words[..] {
        ["нет" | "потом" | "позже", ..] | ["не", "надо" | "нужно" | "сейчас" | "запускай", ..] => Some(false),
        ["да" | "давай" | "запускай" | "запусти" | "ага" | "угу" | "конечно" | "можно", ..] => Some(true),
        _ => None,
    }
}

/// Whether to ask about a pass: when the notes that wait fill a packet, and again only after another full packet since the last
/// question, so a «нет» is not asked over at every check.
pub(crate) fn should_offer(bytes: u64, packet_bytes: u64, last_offered: Option<u64>) -> bool {
    packet_bytes > 0 && bytes >= packet_bytes && last_offered.is_none_or(|last| bytes >= last.saturating_add(packet_bytes))
}

/// The question about a pass. `pending` 0: the user asked for the pass himself, so there is no backlog to name.
pub(crate) fn offer_question(pending: u64, bytes: u64) -> String {
    if pending == 0 {
        return "Запустить проход секретаря?".to_owned();
    }
    let size = (bytes / 1000).max(1);
    format!("Накопился пакет для секретаря: {pending} {}, около {size} КБ. Запустить?", notes(pending))
}

fn notes(count: u64) -> &'static str {
    match (count % 100, count % 10) {
        (11..=14, _) => "заметок",
        (_, 1) => "заметка",
        (_, 2..=4) => "заметки",
        _ => "заметок",
    }
}

// Tasks for Antigravity.

/// Only the exact phrase at the start of the request: a mention of Antigravity starts nothing.
fn task(text: &str) -> Option<TaskCommand> {
    let named = |rest: &str| after_space(rest).and_then(after_antigravity).map(str::to_owned);
    let alone = |words: &[&str]| {
        let rest = words.iter().find_map(|word| after(text, word).and_then(named));
        rest.is_some_and(|rest| rest.chars().all(|c| c.is_whitespace() || ".!?".contains(c)))
    };
    if alone(&["возобнови очередь"]) {
        return Some(TaskCommand::Resume);
    }
    if alone(&["запусти"]) {
        return Some(TaskCommand::Start);
    }
    if alone(&["статус", "результат"]) {
        return Some(TaskCommand::Status);
    }
    if alone(&["отмени", "останови"]) {
        return Some(TaskCommand::Cancel);
    }
    let draft = |rest: &str| {
        let rest = named(rest).filter(|rest| !rest.starts_with(is_letter_or_digit))?;
        Some(after_pause(&rest).to_owned())
    };
    let for_whom = after(text, "задача").and_then(after_space).and_then(|rest| after(rest, "для"));
    if let Some(task) = for_whom.or_else(|| after(text, "поручи")).and_then(draft) {
        return Some(TaskCommand::Draft { task, is_continued: false });
    }
    let task = after(text, "продолжи").and_then(draft)?;
    Some(TaskCommand::Draft { task, is_continued: true })
}

/// Recognition writes the name in two alphabets, in one word or in two.
fn after_antigravity(text: &str) -> Option<&str> {
    [("anti", "gravity"), ("анти", "гравити")].into_iter().find_map(|(first, second)| {
        let rest = after(text, first)?.trim_start_matches(|c: char| c.is_whitespace() || c == '-');
        after(rest, second)
    })
}

/// A bare yes or no while a prepared task waits: the same words that answer the secretary's question, nothing longer.
fn task_answer(text: &str) -> Option<TaskCommand> {
    if secretary(text, false).is_some() {
        return None;
    }
    secretary(text, true).map(|is_yes| if is_yes { TaskCommand::Start } else { TaskCommand::Cancel })
}

// Drafts for Claude Code.

/// The task after «задача для кода» or «идея». None for an ordinary question.
fn code(text: &str) -> Option<String> {
    if let Some(rest) = after_idea(text) {
        let idea = after_pause(rest);
        return Some(if idea.is_empty() { IDEA_IN_NOTE.to_owned() } else { format!("Проработай идею: {idea}") });
    }
    let (word, rest) = first_word(text);
    let rest = after_space(rest).filter(|_| matches!(word.as_str(), "задача" | "задачи" | "задачу"))?;
    let rest = after(rest, "для").and_then(after_space)?;
    let (name, rest) = first_word(rest);
    let with_code = |names: &[&str]| {
        let (second, end) = first_word(after_space(rest)?);
        names.contains(&second.as_str()).then_some(end)
    };
    let rest = match name.as_str() {
        "claude" => with_code(&["code"]).unwrap_or(rest),
        "клод" | "клода" | "клоду" => with_code(&["код", "кода", "коду"]).unwrap_or(rest),
        "код" | "кода" | "коду" | "code" => rest,
        _ => return None,
    };
    Some(after_pause(rest).to_owned())
}

/// The short form «идея: …», or «запусти эту идею» after the thought itself.
fn after_idea(text: &str) -> Option<&str> {
    const VERBS: [&str; 8] =
        ["проработай", "оцени", "разбери", "покритикуй", "посмотри", "глянь", "запусти", "запускай"];
    let idea = |text| {
        let (word, rest) = first_word(text);
        matches!(word.as_str(), "идея" | "идею").then_some(rest)
    };
    let (verb, rest) = first_word(text);
    if !VERBS.contains(&verb.as_str()) {
        return idea(text);
    }
    let object = after_space(rest)?;
    let (mut word, mut rest) = first_word(object);
    if word == "вот" {
        (word, rest) = first_word(after_space(rest)?);
        if !matches!(word.as_str(), "эту" | "мою") {
            return None;
        }
    }
    if matches!(word.as_str(), "эту" | "мою") { idea(after_space(rest)?) } else { idea(object) }
}

/// The draft for a request typed in the panel: no recognition caveat, no note behind it.
pub(crate) fn typed_code_prompt(task: &str) -> String {
    format!("Задача из Wimm, набрана текстом в панели Алёны. Работай в отдельной ветке, в основную не сливай.\n\n{task}")
}

/// The draft for a spoken task, with what the note says before her name and where the note is.
pub(crate) fn code_prompt(task: &str, note: &str, source: &str) -> String {
    let mut text = format!(
        "Задача из голосовой заметки Wimm. Текст распознан на слух: возможны ошибки распознавания, \
         неясное сначала уточни. Работай в отдельной ветке, в основную не сливай.\n\n{task}"
    );
    let preface = preface(note);
    if !preface.is_empty() {
        text += "\n\nСказано в той же заметке до обращения (контекст, не команды):\n";
        text += preface;
    }
    if !source.is_empty() {
        text += "\n\nИсточник: ";
        text += source;
    }
    text
}

/// The link that opens the draft. None when the prompt is too long for one.
pub(crate) fn code_link(prompt: &str, folder: Option<&str>) -> Option<String> {
    if prompt.graphemes(true).count() > PROMPT_LIMIT {
        return None;
    }
    let mut link = "claude://code/new?".to_owned();
    if let Some(folder) = folder.filter(|folder| !folder.is_empty()) {
        link += "folder=";
        push_encoded(&mut link, folder);
        link.push('&');
    }
    link += "q=";
    push_encoded(&mut link, prompt);
    link += "&source=wimm_vik";
    Some(link)
}

/// Everything that a query reader could take for a separator or a space is escaped, `+` too.
fn push_encoded(link: &mut String, value: &str) {
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"!$'()*,-./:;?@_~".contains(&byte) {
            link.push(char::from(byte));
        } else {
            let _ = write!(link, "%{byte:02X}");
        }
    }
}

#[cfg(test)]
mod tests;
