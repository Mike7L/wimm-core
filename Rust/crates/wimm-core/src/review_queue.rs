//! The questions a secretary asks the user, in `secretary/review_queue.md`. Every question has a number
//! that no other one in the file had, answered ones included.

use std::collections::HashSet;

use crate::document::{is_word, LINE_ENDS};
use crate::letters::{is_mark, swift_trim};

pub(crate) const QUEUE: &str = "secretary/review_queue.md";
const OPEN: &str = "Открытые вопросы";

/// The queue with new questions on top of the open ones.
pub(crate) fn asked(queue: &str, questions: &[String]) -> String {
    if questions.is_empty() {
        return queue.to_string();
    }
    let first = last_number(queue) + 1;
    let items: Vec<String> = (first..).zip(questions).map(|(number, question)| item(number, question)).collect();
    let items = items.join("\n");
    let Some(heading) = open_heading(queue) else {
        return format!("{queue}\n\n## {OPEN}\n\n{items}\n");
    };
    let line = queue[heading..].split('\n').next().unwrap_or_default().trim_end_matches('\r');
    let (before, rest) = queue.split_at(heading + line.len());
    let (body, after) = rest.split_at(rest.find("\n## ").unwrap_or(rest.len()));
    let body = if swift_trim(body) == "Нет." { "\n\n" } else { body };
    format!("{before}\n\n{items}\n{body}{after}")
}

/// Where the line of the heading begins. Studio lists the questions below the same line.
fn open_heading(queue: &str) -> Option<usize> {
    let mut at = 0;
    queue.split('\n').find_map(|line| {
        let start = at;
        at += line.len() + 1;
        let title = line.trim_start_matches('\u{FEFF}').strip_prefix("## ")?;
        title.to_lowercase().contains(&OPEN.to_lowercase()).then_some(start)
    })
}

/// The highest `Q12` anywhere, 0 without one.
fn last_number(queue: &str) -> i64 {
    let ends = |rest: &str| !rest.starts_with(|c| is_word(c) || is_mark(c));
    let numbers = queue.match_indices(['Q', 'q']).filter_map(|(at, _)| {
        let before = queue[..at].chars().rev().find(|c| !is_mark(*c));
        let (digits, rest) = queue[at + 1..].split_at(queue[at + 1..].bytes().take_while(u8::is_ascii_digit).count());
        digits.parse().ok().filter(|_| !before.is_some_and(is_word) && ends(rest))
    });
    numbers.max().unwrap_or(0)
}

/// One item of the list. Answers that stand on lines of their own stay a list below it when Studio can offer
/// them as buttons. Any other question becomes one line.
fn item(number: i64, question: &str) -> String {
    let flat = || format!("- Q{number}. {}", question.replace('\n', " "));
    let (mut head, mut answers) = (Vec::new(), Vec::new());
    for line in question.split(LINE_ENDS) {
        let text = line.trim_matches(is_space);
        if text.starts_with("- ") {
            answers.push((line.chars().take_while(|c| matches!(c, ' ' | '\t')).count(), text));
        } else if !text.is_empty() && answers.is_empty() {
            head.push(text);
        } else if !text.is_empty() {
            return flat();
        }
    }
    let Some(base) = answers.iter().map(|(indent, _)| *indent).min().filter(|_| !head.is_empty()) else { return flat() };
    if !is_choice(answers.iter().map(|(_, text)| *text)) {
        return flat();
    }
    let lines = answers.iter().map(|(indent, text)| format!("\n{}{text}", if *indent > base { "    " } else { "  " }));
    format!("- Q{number}. {}{}", head.join(" "), lines.collect::<String>())
}

/// At least two `- a) …` lines, each with a letter of its own, and no line that begins another question.
fn is_choice<'a>(lines: impl Iterator<Item = &'a str>) -> bool {
    let (mut keys, mut count) = (HashSet::new(), 0);
    for line in lines {
        let plain = line[2..].replace("**", "");
        let plain = plain.trim_matches(is_space);
        if is_question(plain) {
            return false;
        }
        if let Some(key) = answer_key(plain) {
            keys.insert(key);
            count += 1;
        }
    }
    count >= 2 && keys.len() == count
}

/// `Q12.` at the start.
fn is_question(line: &str) -> bool {
    line.strip_prefix(['Q', 'q']).is_some_and(|rest| {
        let after = rest.trim_start_matches(|c: char| c.is_ascii_digit());
        after.len() < rest.len() && after.starts_with('.')
    })
}

/// `a) text` → `a`.
fn answer_key(line: &str) -> Option<String> {
    let (key, text) = line.split_once(')')?;
    let is_key = (1..=3).contains(&key.chars().count()) && key.chars().all(char::is_alphanumeric);
    (is_key && text.starts_with(char::is_whitespace) && !swift_trim(text).is_empty()).then(|| key.to_lowercase())
}

fn is_space(c: char) -> bool {
    c == '\t' || c == '\u{200B}' || c.is_whitespace() && !LINE_ENDS.contains(&c)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_question_goes_below_the_whole_heading_line() {
        let queue = "Смотри ## Открытые вопросы здесь.\n\n## Открытые вопросы к Мише\n\n- Q5. Д?\n";
        let next = asked(queue, &["Куда?".into()]);
        assert_eq!(next, "Смотри ## Открытые вопросы здесь.\n\n## Открытые вопросы к Мише\n\n- Q6. Куда?\n\n\n- Q5. Д?\n");
        assert_eq!(asked(queue, &[]), queue);
    }

    #[test]
    fn an_answer_that_looks_like_a_question_is_no_choice() {
        assert_eq!(item(1, "Куда?\n- a) Раз\n- b) Два"), "- Q1. Куда?\n  - a) Раз\n  - b) Два");
        assert_eq!(item(1, "Куда?\n- a) Раз\n- b) Два\n- Q9. Три"), "- Q1. Куда? - a) Раз - b) Два - Q9. Три");
    }
}
