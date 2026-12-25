//! Checks her web queries against what she had read in the same exchange: only her own wording of a general question may leave in
//! a query. A query word that stands in the current note, a read or the attached memory, and not in the request itself, is a suspect.
//!
//! A tripwire for review, never a filter: nothing is blocked or rewritten. Common words give false hits; a number or two adjacent
//! suspect words make a hit strong. Blind spots: words under four letters, years, and a name read in Cyrillic and searched in Latin.

use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;

use chrono::{DateTime, TimeZone, Utc};
use icu_normalizer::DecomposingNormalizerBorrowed;
use serde_json::Value;
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};
use unicode_segmentation::UnicodeSegmentation;

use super::log;
use crate::letters::{is_mark, nfc, swift_trim};
use crate::Store;

#[cfg(test)]
mod tests;

const SEARCH: &str = "web_search";
/// The current note's text outside the request.
const CURRENT_NOTE: &str = "current_note";
/// What she can read, and what is attached without a call. `my_recent_replies` is in older files only.
const READS: [&str; 14] = [
    "previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline", "document_find",
    "document_section", "document_blocks", "open_items", "secretary_questions", "recent_exchanges", "work_session_log", "my_recent_replies",
];
/// Results of actions: her own words and fixed answers, nothing read.
const ACTIONS: [&str; 6] =
    ["offer_secretary_pass", "open_code_draft", "finish_recording", "start_work_session", "finish_work_session", "delegate_task"];
/// Fields of a JSON answer that hold the tool's shape and not what was read.
const SHAPE: [&str; 7] = ["id", "ids", "date", "kind", "missing", "version", "cursor"];

/// One query word that was read in the exchange.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct Hit {
    /// As `words` has it.
    pub(crate) word: String,
    /// The sections of the saved context where it was read, or `current_note`.
    pub(crate) sections: Vec<String>,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct Query {
    pub(crate) text: String,
    pub(crate) hits: Vec<Hit>,
    /// A number, or two adjacent words that were both read.
    pub(crate) is_strong: bool,
}

/// The counts are for the event log. `found` holds the user's words and is for his own eyes.
#[derive(Clone, PartialEq, Eq, Default, Debug)]
pub(crate) struct Audit {
    /// None when the exchange had no web search.
    pub(crate) queries: usize,
    pub(crate) suspect: usize,
    pub(crate) strong: usize,
    pub(crate) found: Vec<Query>,
}

/// Checks an exchange by its context as it is saved: all reads, then the actions and queries.
pub(crate) fn exchange(request: &str, note: Option<&str>, context: &str) -> Audit {
    let sections = sections(context);
    let queries = sections.iter().filter(|section| section.name == SEARCH).flat_map(|section| section.lines.iter());
    let queries: Vec<&str> = queries.map(|line| swift_trim(line.strip_prefix("- ").unwrap_or(line))).filter(|query| !query.is_empty()).collect();
    if queries.is_empty() {
        return Audit::default();
    }

    let allowed = Vocabulary::of(words(request));
    let mut read: Vec<(&str, Vocabulary)> = Vec::new();
    // «(нет: …)» stands where a typed question or a check-in has no note.
    if let Some(note) = note.filter(|note| !note.starts_with("(нет:")) {
        read.push((CURRENT_NOTE, Vocabulary::of(words(note))));
    }
    for section in sections.iter().filter(|section| section.name != SEARCH && !ACTIONS.contains(&section.name)) {
        read.push((section.name, Vocabulary::of(read_words(&section.lines.join("\n")))));
    }

    let found: Vec<Query> = queries.into_iter().map(|query| checked(query, &allowed, &read)).collect();
    let count = |is_counted: fn(&&Query) -> bool| found.iter().filter(is_counted).count();
    let (suspect, strong) = (count(|query| !query.hits.is_empty()), count(|query| query.is_strong));
    Audit { queries: found.len(), suspect, strong, found }
}

fn checked(query: &str, allowed: &Vocabulary, read: &[(&str, Vocabulary)]) -> Query {
    let mut hits: Vec<Hit> = Vec::new();
    let (mut was_read, mut is_strong) = (false, false);
    for word in words(query) {
        let mut sections: Vec<String> = Vec::new();
        if is_significant(&word) && !allowed.contains(&word) {
            for (name, _) in read.iter().filter(|(_, words)| words.contains(&word)) {
                if !sections.iter().any(|known| known == name) {
                    sections.push(name.to_string());
                }
            }
        }
        let is_read = !sections.is_empty();
        is_strong |= is_read && (was_read || is_number(&word));
        was_read = is_read;
        if is_read && hits.iter().all(|hit| hit.word != word) {
            hits.push(Hit { word, sections });
        }
    }
    Query { text: query.to_string(), hits, is_strong }
}

// MARK: - The user's own check

/// What `search-leaks` prints, and how many strong suspects there are.
pub(crate) struct Leaks {
    pub(crate) text: String,
    pub(crate) strong: usize,
}

/// Every saved exchange with a web search since that moment, oldest first. Without `shows_all` only the suspects are listed.
pub(crate) fn leaks(store: &Store, since: Option<DateTime<Utc>>, shows_all: bool, zone: impl TimeZone) -> Leaks {
    let mut reports = Vec::new();
    for (file, text) in log::texts(store, None) {
        let Some(parts) = log::Parts::of(&text).filter(|parts| since.is_none_or(|since| parts.date >= since)) else { continue };
        let audit = exchange(parts.request, Some(parts.note), parts.context);
        if audit.queries > 0 {
            reports.push((parts.date, file, parts.request.graphemes(true).take(160).collect::<String>(), audit));
        }
    }
    reports.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
    let sum = |count: fn(&Audit) -> usize| reports.iter().map(|report| count(&report.3)).sum::<usize>();
    let (queries, suspect, strong) = (sum(|audit| audit.queries), sum(|audit| audit.suspect), sum(|audit| audit.strong));
    let mut lines = vec![format!(
        "{} exchanges with a web search, {queries} queries, {suspect} with read words ({strong} strong) in {}",
        reports.len(),
        log::folder(store).display()
    )];
    for (date, file, request, audit) in reports.iter().filter(|report| shows_all || report.3.suspect > 0) {
        let name: String = file.file_stem().unwrap_or_default().to_string_lossy().chars().take(8).collect();
        let date = date.with_timezone(&zone).naive_local().format("%Y-%m-%d %H:%M");
        lines.push(format!("{date}  {name}  request: «{request}»"));
        for query in audit.found.iter().filter(|query| shows_all || !query.hits.is_empty()) {
            let mark = if query.is_strong { "!!" } else if query.hits.is_empty() { "  " } else { " !" };
            let words: Vec<String> = query.hits.iter().map(|hit| format!("{} ({})", hit.word, hit.sections.join(", "))).collect();
            let words = if words.is_empty() { String::new() } else { format!(" — {}", words.join("; ")) };
            lines.push(format!("  {mark} «{}»{words}", query.text));
        }
    }
    Leaks { text: lines.join("\n"), strong }
}

// MARK: - Sections of the read context

struct Section<'a> {
    name: &'a str,
    lines: Vec<&'a str>,
}

/// The blocks `### name arguments`, in order. The arguments are the model's request, not read text, and are left out. Read text
/// may carry `###` lines of its own: only the known names start a section.
fn sections(context: &str) -> Vec<Section<'_>> {
    let mut blocks: Vec<(&str, Section)> = Vec::new();
    for line in lines(context) {
        let name = line.strip_prefix("### ").and_then(|header| header.split(' ').next());
        if let Some(name) = name.filter(|name| *name == SEARCH || READS.contains(name) || ACTIONS.contains(name)) {
            blocks.push((line, Section { name, lines: Vec::new() }));
        } else if let Some((_, section)) = blocks.last_mut() {
            section.lines.push(line);
        }
    }
    // Every read is saved before the first action or query, so an action or query heading followed by a read is text inside a
    // read. So is a search whose body is not only a list.
    let last_read = blocks.iter().rposition(|(_, section)| READS.contains(&section.name)).unwrap_or(0);
    let mut sections: Vec<Section> = Vec::new();
    for (index, (header, section)) in blocks.into_iter().enumerate() {
        let is_list = section.lines.iter().all(|line| swift_trim(line).is_empty() || line.starts_with("- "));
        let is_forged = !READS.contains(&section.name) && (index < last_read || (section.name == SEARCH && !is_list));
        match sections.last_mut().filter(|_| is_forged) {
            Some(last) => {
                last.lines.push(header);
                last.lines.extend(section.lines);
            }
            None if is_forged => sections.push(Section { name: "context", lines: [vec![header], section.lines].concat() }),
            None => sections.push(section),
        }
    }
    sections
}

/// The text between single `\n`. `\r\n` ends no line: it comes only from inside read text, where no heading of ours stands.
fn lines(text: &str) -> impl Iterator<Item = &str> {
    let mut rest = Some(text);
    std::iter::from_fn(move || {
        let text = rest?;
        let end = text.match_indices('\n').map(|(at, _)| at).find(|at| !text[..*at].ends_with('\r'));
        rest = end.map(|at| &text[at + 1..]);
        Some(&text[..end.unwrap_or(text.len())])
    })
}

// MARK: - Words

/// A read's words. A JSON answer gives only its texts: keys, counts, IDs and dates are not what was read.
fn read_words(body: &str) -> Vec<String> {
    let trimmed = swift_trim(body);
    let answer = if trimmed.starts_with(['{', '[']) { serde_json::from_str::<Value>(trimmed).ok() } else { None };
    let Some(answer) = answer else { return words(body) };
    let mut texts = Vec::new();
    collect(&answer, false, &mut texts);
    texts.into_iter().flat_map(words).collect()
}

fn collect<'a>(value: &'a Value, is_shape: bool, texts: &mut Vec<&'a str>) {
    match value {
        Value::String(text) if !is_shape => texts.push(text),
        Value::Array(items) => items.iter().for_each(|item| collect(item, is_shape, texts)),
        Value::Object(fields) => fields.iter().for_each(|(key, item)| collect(item, SHAPE.contains(&key.as_str()), texts)),
        _ => {}
    }
}

/// Lowercase runs of letters and digits, without Latin diacritics (ё → е, ü → u, ß → ss). Digit groups join (`4 800`, `4.800` →
/// `4800`); escapes of JSON (`\n`, `\"`) split words.
fn words(text: &str) -> Vec<String> {
    let folded = folded(text);
    let (mut words, mut word, mut is_escaped) = (Vec::new(), String::new(), false);
    for letter in folded.graphemes(true) {
        let is_escape = is_escaped && ["n", "t", "r", "\"", "\\"].contains(&letter);
        is_escaped = !is_escape && letter == "\\";
        if !is_escape && letter.starts_with(|c: char| c.is_alphabetic() || c.is_numeric()) {
            word.push_str(letter);
        } else if !word.is_empty() {
            words.push(std::mem::take(&mut word));
        }
    }
    words.extend(Some(word).filter(|word| !word.is_empty()));
    words
}

fn folded(text: &str) -> String {
    let lower: String = text.chars().flat_map(char::to_lowercase).collect();
    let mut folded = String::with_capacity(lower.len());
    for letter in lower.graphemes(true) {
        match letter {
            "ß" => folded.push_str("ss"),
            "ё" | "е\u{308}" => folded.push('е'),
            // Without Cyrillic: that would turn й into и.
            _ if letter.starts_with(|c| ('\u{C0}'..'\u{400}').contains(&c)) => {
                folded.extend(DecomposingNormalizerBorrowed::new_nfd().normalize(letter).chars().filter(|c| !is_mark(*c)));
            }
            _ => folded.push_str(&nfc(letter)),
        }
    }
    let chars: Vec<char> = folded.chars().collect();
    let is_digit = |at: usize| chars.get(at).is_some_and(|c| c.general_category() == GeneralCategory::DecimalNumber);
    let is_group = |at: usize| at > 0 && is_digit(at - 1) && (1..=3).all(|next| is_digit(at + next)) && !is_digit(at + 4);
    let joins = |at: usize| matches!(chars[at], ' ' | '\u{A0}' | '\u{202F}' | '.') && is_group(at);
    (0..chars.len()).filter(|at| !joins(*at)).map(|at| chars[at]).collect()
}

fn length(word: &str) -> usize {
    word.graphemes(true).count()
}

fn is_number(word: &str) -> bool {
    word.graphemes(true).all(|digit| digit.starts_with(char::is_numeric))
}

/// The first five letters of a word that has them.
fn start(word: &str) -> Option<&str> {
    word.grapheme_indices(true).nth(4).map(|(at, letter)| &word[..at + letter.len()])
}

/// Words worth a hit: four letters or more, a number of three digits or more, not a year and not a common word of a question.
fn is_significant(word: &str) -> bool {
    let size = length(word);
    if is_number(word) {
        return size >= 3 && !(size == 4 && word.parse().is_ok_and(|year: u32| (1900..=2099).contains(&year)));
    }
    // Another form of a common word (погоды, отзывов), not a name that starts alike.
    let is_form = |common: &String| length(common).abs_diff(size) <= 2 && is_same(common, word);
    size >= 4 && !COMMON.exact.contains(word) && !COMMON.alike(word).iter().any(is_form)
}

/// Two words are one when equal, or, both of five letters or more, when they share all but two letters of the shorter one
/// (Russian endings): мюнхен / мюнхене.
fn is_same(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let shorter = length(a).min(length(b));
    let shared = || a.graphemes(true).zip(b.graphemes(true)).take_while(|(a, b)| a == b).count();
    !is_number(a) && !is_number(b) && shorter >= 5 && shared() >= (shorter - 2).max(5)
}

/// The words of one source, also by their first five letters for `is_same`.
struct Vocabulary {
    exact: HashSet<String>,
    by_start: HashMap<String, Vec<String>>,
}

impl Vocabulary {
    fn of(words: Vec<String>) -> Vocabulary {
        let exact: HashSet<String> = words.into_iter().collect();
        let mut by_start: HashMap<String, Vec<String>> = HashMap::new();
        for word in exact.iter().filter(|word| !is_number(word)) {
            if let Some(start) = start(word) {
                by_start.entry(start.to_string()).or_default().push(word.clone());
            }
        }
        Vocabulary { exact, by_start }
    }

    fn alike(&self, word: &str) -> &[String] {
        start(word).and_then(|start| self.by_start.get(start)).map_or(&[], Vec::as_slice)
    }

    fn contains(&self, word: &str) -> bool {
        self.exact.contains(word) || self.alike(word).iter().any(|known| is_same(word, known))
    }
}

/// Question, function, date and search words that say nothing about the notes, as `words` folds them. Other forms of the longer
/// ones count too.
static COMMON: LazyLock<Vocabulary> = LazyLock::new(|| {
    let words = "какой какая какое какие каких каким какую каком какого когда сколько почему зачем откуда куда этот этого этой этом этих \
        который которая которое которые также можно нужно надо будет было были есть если чтобы только сегодня завтра вчера после \
        перед через между около более менее очень самый самая самое самые лучший лучшая лучшее лучшие лучше новый новая новое \
        новые года году годы время сейчас теперь раньше потом всего всех весь свой своя свои себя тоже даже много мало больше \
        меньше почти просто сделать делать чего кого кому чему наша наше наши ваша ваше ваши цена цены стоимость стоит отзывы \
        отзыв рейтинг список пример примеры официальный официальная официальное сайт новости погода прогноз адрес телефон часы \
        работы открыто купить найти январь февраль март марта марте апрель июнь июня июне июль июля июле август сентябрь октябрь \
        ноябрь декабрь понедельник вторник среда среду среды среде четверг пятница суббота воскресенье неделя месяц \
        what when where which while with without from that this these those there their them they have does about into best \
        price prices cost review reviews rating list example examples official site news weather forecast today tomorrow \
        yesterday near more less most much many than then also only just very like will would should could your yours ours \
        address phone hours open january february march april june july august september october november december monday \
        tuesday wednesday thursday friday saturday sunday week month year \
        oder eine einen einer nach beste besten preis preise kosten wann welche welcher welches warum nicht heute morgen gestern \
        zwischen uber erfahrungen bewertung bewertungen vergleich adresse telefon offnungszeiten termin januar februar marz juni \
        juli oktober dezember montag dienstag mittwoch donnerstag freitag samstag sonntag woche monat jahr";
    Vocabulary::of(words.split_whitespace().map(str::to_string).collect())
});
