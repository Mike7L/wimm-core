//! Open matters: a paragraph that ends with `**[D12]**` describes one. The secretary opens one with the
//! placeholder `**[D]**` and closes one by its number; the numbers are given and taken out here.
//! Closed numbers are listed in the review queue under «Закрытые дела».

use std::collections::{BTreeSet, HashSet};

use crate::document::{is_word, open_numbers};
use crate::letters::is_mark;

const JOURNAL: &str = "## Закрытые дела";
const PLACEHOLDER: &str = "**[D]**";

pub(crate) fn placeholders(text: &str) -> usize {
    text.matches(PLACEHOLDER).count()
}

/// `D12` or `12` → 12.
pub(crate) fn number(item: &str) -> Option<i64> {
    let item = trimmed(item);
    let digits = item.strip_prefix(['D', 'd']).unwrap_or(item);
    digits.parse().ok().filter(|_| digits.bytes().all(|byte| byte.is_ascii_digit()))
}

/// Without the spaces around it. Line ends stay, unlike in `swift_trim`.
fn trimmed(text: &str) -> &str {
    text.trim_matches(|c: char| c == '\t' || c == '\u{200B}' || c.is_whitespace() && !c.is_control() && !matches!(c, '\u{2028}' | '\u{2029}'))
}

/// `- D12 · …` lines of the queue's journal.
fn closed_numbers(queue: &str) -> HashSet<i64> {
    if !queue.contains(JOURNAL) {
        return HashSet::new();
    }
    let mut is_journal = false;
    let lines = queue.split('\n').filter_map(|line| {
        if line.starts_with("## ") {
            is_journal = trimmed(line).to_lowercase() == JOURNAL.to_lowercase();
            return None;
        }
        let blank = [' ', '\t'];
        let item = line.trim_start_matches(blank).strip_prefix('-').filter(|item| is_journal && item.starts_with(blank))?;
        let rest = item.trim_start_matches(blank).strip_prefix('D')?;
        let (number, after) = rest.split_at(rest.bytes().take_while(u8::is_ascii_digit).count());
        number.parse().ok().filter(|_| !after.starts_with(|c| is_word(c) || is_mark(c)))
    });
    lines.collect()
}

pub(crate) struct Settled {
    pub(crate) document: String,
    /// Numbers given to placeholders, top down.
    pub(crate) opened: Vec<i64>,
    pub(crate) closed: Vec<i64>,
    /// Numbers whose marker is gone though nothing closed them.
    pub(crate) vanished: Vec<i64>,
}

/// Takes the closed markers out of the edited document and gives every placeholder the next number.
/// `before` is the document without the edits: they may have taken a closed marker out already.
pub(crate) fn settle(edited: &str, before: &str, queue: &str, closing: &[i64]) -> Settled {
    let present: BTreeSet<i64> = open_numbers(edited).into_iter().collect();
    let earlier: BTreeSet<i64> = open_numbers(before).into_iter().collect();
    let journal = closed_numbers(queue);
    let last = present.iter().chain(&earlier).chain(&journal).copied().max().unwrap_or(0);

    let is_open = |number: &i64| present.contains(number) || earlier.contains(number) && !journal.contains(number);
    let closed: Vec<i64> = closing.iter().copied().filter(is_open).collect();
    let is_known = |number: &i64| present.contains(number) || journal.contains(number) || closed.contains(number);
    let vanished = (1..=last).filter(|number| !is_known(number)).collect();

    let mut document = edited.to_string();
    for number in closed.iter().filter(|number| present.contains(number)) {
        document = without(&document, &format!("**[D{number}]**"));
    }
    let opened: Vec<i64> = (last + 1..).take(placeholders(&document)).collect();
    for number in &opened {
        document = document.replacen(PLACEHOLDER, &format!("**[D{number}]**"), 1);
    }
    Settled { document, opened, closed, vanished }
}

/// The text without a marker and the spaces before it.
fn without(text: &str, marker: &str) -> String {
    let mut parts = text.split(marker).peekable();
    let mut kept = String::with_capacity(text.len());
    while let Some(part) = parts.next() {
        kept.push_str(if parts.peek().is_some() { part.trim_end_matches([' ', '\t']) } else { part });
    }
    kept
}
