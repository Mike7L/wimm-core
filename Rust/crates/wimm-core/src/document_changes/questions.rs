//! The questions in `secretary/review_queue.md`, as the windows show them, and the paragraphs they are about:
//!
//! ```text
//! - **Q58. Работа.** Куда поставить абзац про клуб? [S12]
//!   - a) Оставить в «Работе»
//!     - плюс: рядом с датами
//!   - b) Перенести в «Друзья»
//!   - Рекомендую: b — там уже есть вся история клуба.
//!
//! ```
//! `inboxApi.ts` of the web panel reads the same list.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use serde::{Deserialize, Serialize};
use unicode_properties::{GeneralCategoryGroup, UnicodeGeneralCategory};

use crate::document::{is_word, LINE_ENDS};
use crate::document_blocks::{lowered, Document, Kind};
use crate::letters::{is_mark, nfc};
use crate::open_items::trimmed;

#[derive(Debug, Default, PartialEq, Serialize)]
pub(crate) struct Question {
    pub(crate) number: i64,
    text: String,
    sources: Vec<String>,
    /// At least two, or none: then the answer is written.
    #[serde(skip_serializing_if = "Option::is_none")]
    options: Option<Vec<Choice>>,
    /// The key of the option that the secretary advises.
    #[serde(skip_serializing_if = "Option::is_none")]
    recommend: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    why: Option<String>,
}

#[derive(Debug, PartialEq, Serialize)]
struct Choice {
    key: String,
    label: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pros: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    cons: Vec<String>,
}

/// A question that is no longer in the queue: the window keeps those the user answered.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    number: i64,
    sources: Vec<String>,
}

/// An item of the list while its lines are read.
#[derive(Default)]
struct Draft {
    text: String,
    indent: usize,
    options: Vec<Choice>,
    recommend: Option<String>,
    why: Option<String>,
    goes_on: Part,
}

/// What a line without a dash of its own goes on with.
#[derive(Default)]
enum Part {
    #[default]
    Text,
    Choice,
    Why,
    Nothing,
}

/// The open questions, the highest number first.
pub(crate) fn open(queue: &str) -> Vec<Question> {
    let (mut is_open, mut drafts) = (false, Vec::<Draft>::new());
    for line in queue.split(LINE_ENDS) {
        if line.starts_with("## ") {
            is_open = nfc(&lowered(line)).contains("открытые вопросы");
            continue;
        }
        let text = trimmed(line);
        if !is_open || text.is_empty() {
            continue;
        }
        let last = drafts.last_mut();
        if let Some(item) = text.strip_prefix("- ") {
            let indent = line.bytes().take_while(|byte| matches!(byte, b' ' | b'\t')).count();
            match last.filter(|last| !last.text.is_empty() && indent > last.indent && !is_question(&plain(item))) {
                Some(last) => last.absorb(&plain(item)),
                None => drafts.push(Draft { text: item.into(), indent, ..Draft::default() }),
            }
        } else if let Some(last) = last.filter(|_| line.starts_with(' ')) {
            last.go_on(text);
        } else {
            // Words between the items end the one before.
            drafts.push(Draft::default());
        }
    }
    let mut seen = HashSet::new();
    let mut questions: Vec<Question> = drafts.into_iter().filter_map(Draft::finished).filter(|question| seen.insert(question.number)).collect();
    questions.sort_by_key(|question| std::cmp::Reverse(question.number));
    questions
}

impl Draft {
    fn absorb(&mut self, line: &str) {
        let after = |words: &[&str]| named(line, words).filter(|rest| !rest.is_empty()).map(|rest| trimmed(rest).to_string());
        let sign = |signs: &[char]| line.strip_prefix(signs).map(str::trim_start).filter(|rest| !rest.is_empty()).map(|rest| trimmed(rest).to_string());
        if let Some((key, why)) = advice(line) {
            (self.recommend, self.why, self.goes_on) = (Some(key), why, Part::Why);
        } else if let Some(why) = after(&["почему", "причина", "why"]) {
            (self.why, self.goes_on) = (Some(why), Part::Why);
        } else if let Some((key, label)) = choice(line) {
            self.options.push(Choice { key, label, pros: Vec::new(), cons: Vec::new() });
            self.goes_on = Part::Choice;
        } else {
            self.goes_on = Part::Nothing;
            let Some(last) = self.options.last_mut() else { return };
            if let Some(pro) = after(&["плюс", "за", "pro"]).or_else(|| sign(&['+'])) {
                last.pros.push(pro);
            } else if let Some(con) = after(&["минус", "против", "con"]).or_else(|| sign(&['−', '–'])) {
                last.cons.push(con);
            }
        }
    }

    fn go_on(&mut self, line: &str) {
        let (text, line) = match self.goes_on {
            Part::Text => (&mut self.text, line.to_string()),
            Part::Choice => match self.options.last_mut() {
                Some(last) => (&mut last.label, plain(line)),
                None => return,
            },
            Part::Why => match &mut self.why {
                Some(why) => (why, plain(line)),
                None => return self.why = Some(plain(line)),
            },
            Part::Nothing => return,
        };
        text.push(' ');
        text.push_str(&line);
    }

    /// `None` for an item without a number.
    fn finished(self) -> Option<Question> {
        let text = self.text.replace("**", "");
        let (number, text) = numbered(&text)?;
        let number: i64 = number.parse().ok()?;
        // Its number written twice is a slip.
        let text = numbered(text).filter(|(again, _)| *again == number.to_string()).map_or(text, |(_, text)| text);
        let keys: HashSet<_> = self.options.iter().map(|option| nfc(&option.key)).collect();
        let is_choice = self.options.len() >= 2 && keys.len() == self.options.len();
        let recommend = self.recommend.filter(|key| is_choice && keys.contains(&nfc(key)));
        let why = self.why.filter(|_| recommend.is_some());
        Some(Question { number, text: trimmed(text).into(), sources: sources(text), options: is_choice.then_some(self.options), recommend, why })
    }
}

/// `Q58. text` → `58`, `text`.
fn numbered(text: &str) -> Option<(&str, &str)> {
    let rest = text.strip_prefix('Q')?;
    let (number, rest) = rest.split_at(rest.bytes().take_while(u8::is_ascii_digit).count());
    Some((number, rest.strip_prefix('.')?.trim_start())).filter(|_| !number.is_empty())
}

fn is_question(line: &str) -> bool {
    numbered(line).is_some() || line.strip_prefix('q').is_some_and(|rest| numbered(&format!("Q{rest}")).is_some())
}

/// The words `S12` of a text, each once.
fn sources(text: &str) -> Vec<String> {
    let mut found = Vec::new();
    for (at, _) in text.match_indices(['S', 's']) {
        let digits = text[at + 1..].bytes().take_while(u8::is_ascii_digit).count();
        let (source, after) = text[at..].split_at(1 + digits);
        let before = text[..at].chars().rev().find(|c| !is_mark(*c));
        let is_whole = !before.is_some_and(is_word) && !after.starts_with(|c| is_word(c) || is_mark(c));
        if digits > 0 && is_whole && !found.iter().any(|found| found == source) {
            found.push(source.to_string());
        }
    }
    found
}

fn plain(line: &str) -> String {
    trimmed(&line.replace("**", "")).into()
}

/// What stands after one of the words and a colon, in capitals or not.
fn named<'a>(line: &'a str, words: &[&str]) -> Option<&'a str> {
    let (word, rest) = line.split_once(':')?;
    let word = lowered(word.trim_end());
    words.contains(&word.as_str()).then(|| rest.trim_start())
}

/// `b — because` after `Рекомендую:`.
fn advice(line: &str) -> Option<(String, Option<String>)> {
    let (key, rest) = key(named(line, &["рекомендую", "рекомендация", "recommend"])?)?;
    let rest = rest.strip_prefix(')').unwrap_or(rest);
    let why = rest.trim_start();
    if why.len() == rest.len() && !rest.is_empty() && !why.starts_with(BREAKS) {
        return None;
    }
    let why = trimmed(why.strip_prefix(BREAKS).unwrap_or(why));
    Some((key, Some(why.to_string()).filter(|why| !why.is_empty())))
}

const BREAKS: [char; 6] = ['—', '–', ':', '.', ',', '-'];

/// `a) text`
fn choice(line: &str) -> Option<(String, String)> {
    let (key, rest) = key(line)?;
    let label = rest.strip_prefix(')').filter(|rest| rest.starts_with(char::is_whitespace))?.trim_start();
    (!label.is_empty()).then(|| (key, trimmed(label).into()))
}

/// One to three letters or digits at the start, in small letters.
fn key(text: &str) -> Option<(String, &str)> {
    let is_part = |c: char| matches!(c.general_category_group(), GeneralCategoryGroup::Letter | GeneralCategoryGroup::Number);
    let rest = text.trim_start_matches(is_part);
    let key = &text[..text.len() - rest.len()];
    (1..=3).contains(&key.chars().count()).then(|| (lowered(key), rest))
}

/// The paragraph that each question is about: the one that carries its `[Q58]`, else the only one that cites its
/// sources. A question that several paragraphs could mean has none.
pub(crate) fn places<'a>(document: &Document, questions: impl Iterator<Item = (i64, &'a [String])>) -> BTreeMap<i64, usize> {
    let (mut marked, mut citing) = (HashMap::<i64, BTreeSet<usize>>::new(), HashMap::<String, BTreeSet<usize>>::new());
    let mut talk = None;
    for (id, block) in document.blocks.iter().enumerate() {
        if let Kind::Heading(level) = block.kind {
            // A chapter that only talks about the text is not where a matter stands.
            talk = talk.filter(|talk| level > *talk);
            if nfc(block.title()).starts_with("Вопросы и наблюдения") {
                talk = Some(level);
            }
        }
        if block.kind != Kind::Body {
            continue;
        }
        for number in markers(block.text) {
            marked.entry(number).or_default().insert(id);
        }
        for (source, _) in document.sources(id).into_iter().filter(|_| talk.is_none()) {
            citing.entry(nfc(source).into_owned()).or_default().insert(id);
        }
    }
    let only = |blocks: &BTreeSet<usize>| blocks.first().copied().filter(|_| blocks.len() == 1);
    let place = |number: i64, sources: &[String]| {
        let cited = || sources.iter().filter_map(|source| citing.get(&*nfc(source))).flatten().copied().collect();
        marked.get(&number).and_then(only).or_else(|| only(&cited()))
    };
    questions.filter_map(|(number, sources)| Some((number, place(number, sources)?))).collect()
}

impl Question {
    pub(crate) fn asked(&self) -> (i64, &[String]) {
        (self.number, &self.sources)
    }
}

impl Asked {
    pub(crate) fn asked(&self) -> (i64, &[String]) {
        (self.number, &self.sources)
    }
}

/// The numbers of `[Q58]`.
fn markers(text: &str) -> impl Iterator<Item = i64> + '_ {
    text.match_indices("[Q").filter_map(|(at, _)| {
        let (number, rest) = text[at + 2..].split_at(text[at + 2..].bytes().take_while(u8::is_ascii_digit).count());
        number.parse().ok().filter(|_| rest.starts_with(']'))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_question_has_the_answers_written_below_it() {
        let queue = "## Открытые вопросы к Мише\n\n- **Q58. Работа.** Куда поставить абзац\n  про клуб? [S12], S12, вS13\n  - a) Оставить\n    в «Работе»\n    - Плюс: рядом с датами\n    - − глава длинная\n  - **B)** Перенести\n  - Рекомендую: b) — там история\n    клуба.\n";
        let expected = json!([{"number":58, "text":"Работа. Куда поставить абзац про клуб? [S12], S12, вS13", "sources":["S12"], "recommend":"b", "why":"там история клуба.",
            "options":[{"key":"a", "label":"Оставить в «Работе»", "pros":["рядом с датами"], "cons":["глава длинная"]}, {"key":"b", "label":"Перенести"}]}]);
        assert_eq!(json!(open(queue)), expected);
        // One answer is no choice, and nothing is advised without one.
        let single = open("## Открытые вопросы\n- Q1. Да?\n  - a) Да\n  - рекомендую: a\n");
        assert_eq!(json!(single), json!([{"number":1, "text":"Да?", "sources":[]}]));
    }

    #[test]
    fn only_open_questions_are_listed_and_each_once() {
        let queue = "# Очередь\n- Q9. Не здесь\n\n## Открытые вопросы\n\n- Q36. Раз?\n- Q31. Q31. Два?\n\nПо срочности.\n\n- Q40. Три?\n  - Q41. Четыре?\n- Q36. Снова?\n- без номера\n\n## Разрешено\n\n- Q22. Закрыто.\n";
        let found: Vec<_> = open(queue).into_iter().map(|question| (question.number, question.text)).collect();
        assert_eq!(found, [(41, "Четыре?".into()), (40, "Три?".into()), (36, "Раз?".into()), (31, "Два?".into())]);
    }

    #[test]
    fn a_question_stands_by_the_one_paragraph_it_means() {
        let text = "## Машина\n\nСняли с учёта. [S1] [S2]\n\nСтояла у дома. [S3] **[Q7]**\n\nБыла застрахована. [S3]\n\n## Вопросы и наблюдения для обсуждения\n\n- Что с ней? [S1] [S4]\n\n[S1]: a\n[S2]: b\n[S3]: c\n[S4]: d\n";
        let asked = |number: i64, sources: &[&str]| Asked { number, sources: sources.iter().map(|source| source.to_string()).collect() };
        let questions = [asked(1, &["S1", "S2"]), asked(2, &["S3"]), asked(3, &["S4"]), asked(4, &["S1", "S3"]), asked(7, &["S1"])];
        assert_eq!(places(&Document::new(text), questions.iter().map(Asked::asked)), BTreeMap::from([(1, 1), (7, 2)]));
    }
}
