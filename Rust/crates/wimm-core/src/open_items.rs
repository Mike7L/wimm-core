//! Open matters: a paragraph that ends with `**[D12]**` describes one. The secretary opens one with the
//! placeholder `**[D]**` and closes one by its number; the numbers are given and taken out here.
//! Closed numbers are listed in the review queue under «Закрытые дела».

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::PathBuf;

use chrono::{DateTime, FixedOffset};
use serde::{Deserialize, Serialize};

use crate::document::{is_word, open_numbers, Snapshot};
use crate::letters::{is_mark, swift_trim};
use crate::prepare::{bytes, bytes_if_any, words};
use crate::review_queue::QUEUE;
use crate::workspace::{back_up, is_locked_for, replace, run_id, stamp, RunLock, Workspace};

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
pub(crate) fn trimmed(text: &str) -> &str {
    text.trim_matches(|c: char| c == '\t' || c == '\u{200B}' || c.is_whitespace() && !c.is_control() && !matches!(c, '\u{2028}' | '\u{2029}'))
}

/// `- D12 · …` lines of the queue's journal.
fn closed_numbers(queue: &str) -> HashSet<i64> {
    if !queue.contains(JOURNAL) {
        return HashSet::new();
    }
    let mut inside = false;
    let lines = queue.split('\n').filter_map(|line| {
        if line.starts_with("## ") {
            inside = is_journal(line);
            return None;
        }
        let blank = [' ', '\t'];
        let item = line.trim_start_matches(blank).strip_prefix('-').filter(|item| inside && item.starts_with(blank))?;
        let rest = item.trim_start_matches(blank).strip_prefix('D')?;
        let (number, after) = rest.split_at(rest.bytes().take_while(u8::is_ascii_digit).count());
        number.parse().ok().filter(|_| !after.starts_with(|c| is_word(c) || is_mark(c)))
    });
    lines.collect()
}

/// `wimm-cli secretary items --settle`, and what follows a run whose agent edits the document itself.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    document: PathBuf,
    /// The document before the run: tells where an erased marker stood.
    previous: Option<String>,
    /// The run whose lock the caller holds, and which has copied the document. Without one both are done here.
    run: Option<String>,
    pub(crate) utc_offset: i32,
}

#[cfg(target_os = "macos")]
impl Request {
    /// After `run`, whose lock is held.
    pub(crate) fn after(document: PathBuf, previous: String, run: String) -> Request {
        Request { document, previous: Some(previous), run: Some(run), utc_offset: 0 }
    }
}

#[derive(Debug, PartialEq, Serialize)]
pub struct Numbered {
    pub opened: Vec<i64>,
    pub vanished: Vec<i64>,
}

/// Gives every placeholder its number and puts erased markers into the queue's journal. Only a file that changes is
/// written, and none when either cannot be read.
pub fn number_document(asked: &Request, now: DateTime<FixedOffset>, tag: &str) -> Result<Numbered, String> {
    let workspace = Workspace::of(&asked.document)?;
    let _lock = match &asked.run {
        Some(run) if is_locked_for(&workspace.runs(), run) => None,
        Some(run) => return Err(format!("The workspace is not locked for the run {run}; nothing applied.")),
        None => Some(RunLock::acquire(&workspace.runs(), &format!("{}-items", run_id(now, tag)))?),
    };
    let queue_path = workspace.root.join(QUEUE);
    let (document, queue) = (bytes(&asked.document)?, bytes_if_any(&queue_path)?);
    let (document, queue) = (words(&asked.document, &document)?, words(&queue_path, &queue)?);
    let previous = asked.previous.as_deref().unwrap_or_default();
    let settled = settle(document, previous, queue, &[]);

    let (day, places) = (&stamp(now)[..10], places(previous));
    let lines: Vec<String> = settled.vanished.iter().map(|number| journal_line(*number, day, None, places.get(number))).collect();
    let is_numbered = settled.document != document;
    if is_numbered {
        if asked.run.is_none() {
            back_up(&asked.document, document.as_bytes(), &workspace.root, now)
                .map_err(|error| format!("The document could not be copied first ({error}); nothing applied."))?;
        }
        replace(&asked.document, settled.document.as_bytes()).map_err(|error| format!("The document was not written ({error}). Nothing applied."))?;
    }
    if !lines.is_empty() {
        let kept = if is_numbered { "The document was." } else { "Nothing applied." };
        replace(&queue_path, journaled(queue, &lines).as_bytes()).map_err(|error| format!("The review queue was not written ({error}). {kept}"))?;
    }
    Ok(Numbered { opened: settled.opened, vanished: settled.vanished })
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

/// Where each open matter stands: the headings above it, without the document's title.
pub(crate) fn places(document: &str) -> HashMap<i64, String> {
    if !document.contains("**[D") {
        return HashMap::new();
    }
    let document = Snapshot::new(document);
    let is_titled = document.headings(1).len() == 1;
    let mut places = HashMap::new();
    for item in document.open_items() {
        let Some(number) = item["number"].as_i64() else { continue };
        let path = item["path"].as_str().unwrap_or_default();
        let skipped = usize::from(is_titled && path.starts_with("# "));
        let headings = path.split(" › ").skip(skipped).map(|heading| trimmed(heading.trim_start_matches('#')));
        let headings: Vec<&str> = headings.filter(|heading| !heading.is_empty()).collect();
        places.entry(number).or_insert_with(|| headings.join(" › "));
    }
    places
}

/// The journal's line for a matter that is no longer open. One whose marker was erased by hand has no source.
pub(crate) fn journal_line(number: i64, day: &str, source: Option<&str>, place: Option<&String>) -> String {
    let place = place.filter(|place| !place.is_empty()).map_or("—", String::as_str);
    format!("- D{number} · {day} · {} · {place}", source.unwrap_or("без источника"))
}

/// The queue with new lines on top of its journal, which is made at the end when there is none.
pub(crate) fn journaled(queue: &str, entries: &[String]) -> String {
    if entries.is_empty() {
        return queue.to_string();
    }
    let mut lines: Vec<&str> = queue.split('\n').collect();
    let is_heading = |line: &&str| line.starts_with("## ") && is_journal(line);
    let Some(heading) = lines.iter().position(is_heading) else {
        let body = swift_trim(queue);
        let gap = if body.is_empty() { "" } else { "\n\n" };
        return format!("{body}{gap}{JOURNAL}\n\n{}\n", entries.join("\n"));
    };
    let first = lines[heading + 1..].iter().position(|line| !trimmed(line).is_empty()).map_or(lines.len(), |at| heading + 1 + at);
    // A list right below goes on. Anything else is set apart.
    let goes_on = lines.get(first).is_some_and(|line| trimmed(line).starts_with("- "));
    let added = std::iter::once("").chain(entries.iter().map(String::as_str)).chain((!goes_on).then_some(""));
    lines.splice(heading + 1..first, added);
    lines.join("\n")
}

fn is_journal(heading: &str) -> bool {
    trimmed(heading).to_lowercase() == JOURNAL.to_lowercase()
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
