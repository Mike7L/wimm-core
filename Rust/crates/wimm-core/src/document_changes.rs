//! What the secretary and agents left behind in the files that they write anyway: the paragraphs that are not as they
//! were in an earlier copy of the document, those copies, and the journal of the passes. Nothing here writes.

mod questions;

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, NaiveDateTime, TimeZone, Utc};
use serde::Serialize;
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

pub(crate) use self::questions::{open, places, Asked, Question};
use crate::document_blocks::{hex, is_long, words, Document, Kind};
use crate::letters::{nfc, swift_trim};

#[derive(Debug, Default, PartialEq, Serialize)]
pub(crate) struct Changes {
    changes: Vec<Change>,
    removals: Vec<Removal>,
}

#[derive(Debug, PartialEq, Serialize)]
struct Change {
    block: usize,
    kind: &'static str,
    /// The paragraph that this one most likely replaced.
    #[serde(skip_serializing_if = "Option::is_none")]
    previous: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    section: Option<String>,
    text: String,
    /// A paragraph is ticked as read under it.
    hash: String,
}

#[derive(Debug, PartialEq, Serialize)]
struct Removal {
    text: String,
    /// The heading that it stood under, when the document still has it.
    #[serde(skip_serializing_if = "Option::is_none")]
    near: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    section: Option<String>,
    hash: String,
}

struct Vanished<'a> {
    text: &'a str,
    section: Option<&'a str>,
    words: HashSet<String>,
}

/// A paragraph that stands anywhere in the earlier text is no change, so one that only moved is quiet. A new one is an
/// edited one when a paragraph of the same section is gone that shares enough words with it.
pub(crate) fn changes(earlier: &str, document: &Document) -> Changes {
    let earlier = Document::new(earlier);
    let (old, new) = (visible(&earlier), visible(document));
    let (old_texts, new_texts): (HashSet<_>, HashSet<_>) = (old.iter().map(|(_, text)| text).collect(), new.iter().map(|(_, text)| text).collect());
    let title = |document: &Document<'_>, block: usize| document.section(block).map(|(_, title)| title.to_string());
    let gone = old.iter().filter(|(_, text)| !new_texts.contains(text)).map(|(block, _)| {
        let text = earlier.blocks[*block].text;
        Vanished { text, section: earlier.section(*block).map(|(_, title)| title), words: long_words(text) }
    });
    let mut gone: Vec<Vanished> = gone.collect();

    let mut found = Changes::default();
    for (id, _) in new.iter().filter(|(_, text)| !old_texts.contains(text)) {
        let (block, section, own) = (&document.blocks[*id], title(document, *id), long_words(document.blocks[*id].text));
        let mut best: Option<(usize, f64)> = None;
        for (at, candidate) in gone.iter().enumerate() {
            if !block.is_heading() && candidate.section.map(nfc) != section.as_deref().map(nfc) {
                continue;
            }
            let likeness = likeness(&own, &candidate.words);
            if likeness >= 0.35 && best.is_none_or(|(_, best)| likeness > best) {
                best = Some((at, likeness));
            }
        }
        let previous = best.map(|(at, _)| gone.remove(at).text.to_string());
        let kind = if previous.is_some() { "edited" } else { "added" };
        found.changes.push(Change { block: *id, kind, previous, section, text: block.text.into(), hash: hash(block.text) });
    }
    let mut headings = HashMap::new();
    for (id, block) in document.blocks.iter().enumerate().filter(|(_, block)| block.is_heading()) {
        headings.entry(nfc(block.title())).or_insert(id);
    }
    let removal = |gone: Vanished| Removal {
        near: gone.section.and_then(|section| headings.get(&nfc(section)).copied()),
        section: gone.section.map(String::from),
        hash: hash(gone.text),
        text: gone.text.into(),
    };
    found.removals = gone.into_iter().map(removal).collect();
    found
}

/// The blocks that are shown, each with its text as it is compared.
fn visible(document: &Document) -> Vec<(usize, String)> {
    let blocks = document.blocks.iter().enumerate().filter(|(_, block)| block.kind != Kind::Hidden);
    blocks.map(|(id, block)| (id, nfc(&comparable(block.text)).into_owned())).collect()
}

fn long_words(text: &str) -> HashSet<String> {
    words(text).into_iter().filter(|word| is_long(word)).collect()
}

fn likeness(a: &HashSet<String>, b: &HashSet<String>) -> f64 {
    let shared = a.intersection(b).count();
    if shared == 0 { 0.0 } else { shared as f64 / (a.len() + b.len() - shared) as f64 }
}

/// `**[D12]**` and `**[Q58]**` are bookkeeping: one more or less is no change of the text. `inboxApi.ts` of the web panel
/// compares the same way.
fn comparable(text: &str) -> String {
    let text = without(text, &['D'], 0, |c| matches!(c, ' ' | '\t'));
    normalized(&without(&text, &['?', 'Q'], 1, char::is_whitespace))
}

/// The text without `**[`, one of the letters, at least so many digits and `]**`, and without the blanks before it.
fn without(text: &str, letters: &[char], digits: usize, is_blank: fn(char) -> bool) -> String {
    let (mut kept, mut rest) = (String::with_capacity(text.len()), text);
    while let Some(at) = rest.find("**[") {
        let (before, marker) = rest.split_at(at);
        kept.push_str(before);
        let number = marker[3..].strip_prefix(letters);
        let after = number.map(|number| (number, number.trim_start_matches(|c: char| c.is_ascii_digit())));
        match after.filter(|(number, after)| number.len() - after.len() >= digits).and_then(|(_, after)| after.strip_prefix("]**")) {
            Some(after) => {
                kept.truncate(kept.trim_end_matches(is_blank).len());
                rest = after;
            }
            None => {
                kept.push('*');
                rest = &marker[1..];
            }
        }
    }
    kept + rest
}

/// One space between words.
fn normalized(text: &str) -> String {
    // A mark after a space belongs to the space.
    let spaced: String = text.graphemes(true).map(|c| if c.starts_with(char::is_whitespace) { " " } else { c }).collect();
    spaced.split(' ').filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ")
}

fn hash(text: &str) -> String {
    hex(&Sha256::digest(normalized(text))[..12])
}

#[derive(Debug, PartialEq, Serialize)]
pub(crate) struct Copy {
    file: PathBuf,
    /// In milliseconds.
    date: i64,
}

/// The copies made before every secretary's run, `.backups/me.*before-secretary*` beside the document, newest first.
/// The name has the time of the run, in the zone where it is read; the file's own date is older.
pub(crate) fn copies(document: &Path, zone: &impl TimeZone) -> Vec<Copy> {
    let stem = format!("{}.", document.file_stem().unwrap_or_default().to_string_lossy());
    let folder = document.parent().unwrap_or(Path::new("/")).join(".backups");
    let mut copies: Vec<(i64, String, PathBuf)> = Vec::new();
    for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !nfc(&name).starts_with(&*nfc(&stem)) || !name.contains("before-secretary") || name.contains(".sources.") {
            continue;
        }
        let modified = || Some(DateTime::<Utc>::from(entry.metadata().ok()?.modified().ok()?).timestamp_millis());
        if let Some(date) = copied_at(&name, zone).or_else(modified) {
            copies.push((date, name, entry.path()));
        }
    }
    // `…_2` is the later one of a second.
    copies.sort_by(|a, b| (b.0, &b.1).cmp(&(a.0, &a.1)));
    copies.into_iter().map(|(date, _, file)| Copy { file, date }).collect()
}

/// `2026-11-01-221705`, or `20261030-manual-codex-1743` in older names.
fn copied_at(name: &str, zone: &impl TimeZone) -> Option<i64> {
    let starts = || name.char_indices().map(|(at, _)| &name[at..]);
    let date = |digits: &str, format: &str| {
        let local = NaiveDateTime::parse_from_str(digits, format).ok()?;
        Some(zone.from_local_datetime(&local).earliest()?.timestamp_millis())
    };
    let new = starts().find_map(|rest| shaped(rest, "0000-00-00-000000"));
    let old = || {
        starts().find_map(|rest| {
            let day = shaped(rest, "00000000-")?;
            let mut time = &rest[day.len()..];
            while let Some((_, after)) = time.split_once('-').filter(|(word, _)| !word.is_empty() && word.bytes().all(|c| c.is_ascii_lowercase())) {
                time = after;
            }
            let minute = shaped(time, "0000").filter(|_| !time[4..].starts_with(|c: char| c.is_ascii_digit()))?;
            Some(format!("{day}{minute}"))
        })
    };
    new.and_then(|new| date(new, "%Y-%m-%d-%H%M%S")).or_else(|| date(&old()?, "%Y%m%d-%H%M"))
}

/// The beginning of the text when it has a digit for every `0` of the shape and its other characters.
fn shaped<'a>(text: &'a str, shape: &str) -> Option<&'a str> {
    let fits = |(c, shape): (u8, u8)| if shape == b'0' { c.is_ascii_digit() } else { c == shape };
    text.get(..shape.len()).filter(|start| start.bytes().zip(shape.bytes()).all(fits))
}

#[derive(Debug, PartialEq, Serialize)]
pub(crate) struct Pass {
    date: String,
    label: String,
    summary: String,
    /// The folder in `secretary/runs`.
    #[serde(skip_serializing_if = "Option::is_none")]
    run: Option<String>,
}

/// The entries of `change_log.md`, newest first: a paragraph each, `date · what · [sources ·] summary`.
pub(crate) fn passes(journal: &str, limit: usize) -> Vec<Pass> {
    let entries = journal.split("\n\n").filter_map(|entry| {
        let entry = swift_trim(entry);
        shaped(entry, "0000-00-00")?;
        let mut parts = entry.split(" · ");
        let (date, what, mut rest) = (parts.next()?, parts.next()?, parts.collect::<Vec<_>>());
        if rest.len() > 1 && is_list_of_sources(rest[0]) {
            rest.remove(0);
        }
        let is_hex = |c: u8| c.is_ascii_digit() || (b'a'..=b'f').contains(&c);
        let run = entry.char_indices().find_map(|(at, _)| {
            let time = shaped(&entry[at..], "00000000-000000-")?;
            entry.get(at..at + time.len() + 4).filter(|run| run.bytes().skip(time.len()).all(is_hex))
        });
        let summary = rest.join(" · ");
        let (label, summary) = if summary.is_empty() { ("", what.to_string()) } else { (what, summary) };
        let date = date.graphemes(true).take(16).collect::<String>().replace('T', " ");
        Some(Pass { date, label: label.into(), summary, run: run.map(String::from) })
    });
    let mut entries: Vec<Pass> = entries.collect();
    entries.reverse();
    entries.truncate(limit);
    entries
}

/// `S12, S14–S20`: the reader wants the words after it.
fn is_list_of_sources(part: &str) -> bool {
    !part.is_empty() && part.chars().all(|c| c.is_ascii_digit() || "S, –—-".contains(c))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::FixedOffset;

    const BEFORE: &str = "# Дневник\n\n## Работа\n\nПётр работал в кафе у моря до конца сезона.\n\nСтарый абзац, который потом убрали целиком.\n\n## Семья\n\nМама живёт в Бремене.\n";

    #[test]
    fn a_paragraph_is_new_edited_or_gone() {
        let after = "# Дневник\n\n## Работа\n\nПётр работал в кафе у моря до конца октября.\n\n## Семья\n\nМама живёт в Бремене.\n\nНовый абзац про бабушку.\n";
        let Changes { changes, removals } = changes(BEFORE, &Document::new(after));
        let of = |change: &Change| (change.block, change.kind, change.section.clone().unwrap(), change.previous.is_some());
        assert_eq!(changes.iter().map(of).collect::<Vec<_>>(), [(2, "edited", "Работа".into(), true), (5, "added", "Семья".into(), false)]);
        assert_eq!((removals.len(), removals[0].near, removals[0].text.as_str()), (1, Some(1), "Старый абзац, который потом убрали целиком."));
        assert_eq!(removals[0].hash, hash("Старый  абзац, который\nпотом убрали целиком. "));
    }

    #[test]
    fn a_moved_paragraph_and_a_marker_are_no_changes() {
        let moved = "## Семья\n\nМама живёт в Бремене.\n\n# Дневник\n\n## Работа\n\nСтарый абзац, который потом убрали целиком. **[D]** **[Q4]**\n\nПётр работал в кафе у моря до конца сезона.\n**[?3]**\n";
        assert_eq!(changes(BEFORE, &Document::new(moved)), Changes::default());
        assert_eq!(comparable("а \t**[D12]****[D]** **[Q]** ***[D1]**"), "а **[Q]** *");
    }

    #[test]
    fn copies_are_listed_newest_first_by_the_time_in_their_names() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join(".backups");
        fs::create_dir(&folder).unwrap();
        let names = ["me.2026-11-01-221706-before-secretary.md", "me.2026-11-01-221705-before-secretary_2.md", "me.2026-11-01-221705-before-secretary.md",
                     "me.md.20261030-manual-codex-1743-before-secretary"];
        for name in names.iter().chain(&["me.sources.2026-11-01-221705-before-secretary.json", "you.2026-11-01-221705-before-secretary.md", "me.old.md"]) {
            fs::write(folder.join(name), "Маяк").unwrap();
        }
        let zone = FixedOffset::east_opt(3600).unwrap();
        let found = copies(&dir.path().join("me.md"), &zone);
        assert_eq!(found.iter().map(|copy| copy.file.file_name().unwrap().to_str().unwrap()).collect::<Vec<_>>(), names);
        assert_eq!((found[2].date, found[3].date), (1_793_567_825_000, 1_793_378_580_000));
        assert_eq!(copies(Path::new("/нет/me.md"), &zone), []);
    }

    #[test]
    fn a_journal_entry_is_a_pass() {
        let journal = "# Журнал\n\n2026-10-31T18:42:17+01:00 · 20261031-184217-1f66 · packet · S7209, S4878 · Задач: 1.\n\n2026-11-02 · ручной проход · S7240–S7266 · Внесено: отпуск · жильё.\n\n2026-11-03 · Одно слово\n\n2026-11-04\n";
        let pass = |date: &str, label: &str, summary: &str, run: Option<&str>| Pass { date: date.into(), label: label.into(), summary: summary.into(), run: run.map(String::from) };
        let expected = [
            pass("2026-11-03", "", "Одно слово", None), pass("2026-11-02", "ручной проход", "Внесено: отпуск · жильё.", None),
            pass("2026-10-31 18:42", "20261031-184217-1f66", "packet · S7209, S4878 · Задач: 1.", Some("20261031-184217-1f66")),
        ];
        assert_eq!(passes(journal, 30), expected);
        assert_eq!(passes(journal, 1).len(), 1);
    }
}
