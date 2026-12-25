//! What a model is sent of a packet: plain text, which takes 8 to 43 % fewer tokens than the JSON that the host
//! keeps, checks and applies. A note's text stands in it as it was given, but for three things: links to other notes
//! are dropped, so is an earlier copy of the text with hardly a new word, and runs of empty lines become one.
use std::collections::{BTreeMap, HashSet};

use serde_json::{Map, Value};

use crate::document::sorted;
use crate::letters::{is_mark, swift_trim};

const FORMAT: &str = include_str!("packet_format.txt");
/// Service lines that the line of the source has already, or that a model does not need.
const DROPPED: [&str; 7] = ["date", "kind", "mark", "updated", "sync_updated", "refined", "text_scope"];
const EARLIER: &str = "refined (fallback copy)";
/// The part of an earlier copy's words that must be new.
const NOVELTY: f64 = 0.2;

/// The rules, after how the text is laid out.
pub(super) fn system(rules: &str) -> String {
    format!("{}\n\n{rules}", FORMAT.trim_end())
}

pub(super) fn render(packet: &str) -> Result<String, String> {
    let packet = object(packet)?;
    let list = |name: &str| packet.get(name).and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let words = |name: &str| packet.get(name).and_then(Value::as_str);
    let mut out: Vec<String> = Vec::new();
    if let Some(note) = words("host_note").filter(|note| !note.is_empty()) {
        out.extend([note.into(), String::new()]);
    }
    if let Some(at) = words("as_of") {
        out.extend([format!("Пакет на {}", minute(at)), String::new()]);
    }
    out.push("=== ОГЛАВЛЕНИЕ".into());
    let headings: HashSet<&str> = list("outline").iter().filter_map(|row| row["title"].as_str()).map(swift_trim).collect();
    out.extend(list("outline").iter().filter_map(|row| Some(format!("{} {}", row["id"].as_str()?, row["title"].as_str()?))));
    if packet.get("outline_truncated") == Some(&Value::Bool(true)) {
        out.push("(оглавление обрезано)".into());
    }
    out.push("\n=== БЛОКИ".into());
    out.extend(blocks(list("document_blocks"), &headings));
    if let Some(queue) = words("review_queue") {
        out.push(format!("\n=== ВОПРОСЫ\n{}", swift_trim(queue)));
    }
    if let Some(cards) = packet.get("voice_cards").and_then(Value::as_object).filter(|cards| !cards.is_empty()) {
        out.push("\n=== ГОЛОСА".into());
        let cards: BTreeMap<&String, &Value> = cards.iter().collect();
        out.extend(cards.into_iter().map(|(id, name)| format!("{id}: {}", name.as_str().map_or_else(|| name.to_string(), str::to_string))));
    }
    if !list("oversize_previews").is_empty() {
        out.push(format!("\n=== ЧАСТИЧНЫЕ ПРОСМОТРЫ (oversize_previews)\n{}", sorted(&packet["oversize_previews"])));
    }
    out.push("\n=== ЗАМЕТКИ".into());
    out.extend(list("sources").iter().filter_map(|row| Some(source(row["source"].as_str()?, row["full_text"].as_str()?))));
    Ok(out.join("\n") + "\n")
}

/// Only what a second round adds, for a session that has the packet.
pub(super) fn render_continuation(added: &str) -> Result<String, String> {
    let added = object(added)?;
    let words = |name: &str| added.get(name).and_then(Value::as_str);
    let mut out: Vec<String> = words("continuation").into_iter().chain(words("host_note").filter(|note| !note.is_empty())).map(str::to_string).collect();
    if let Some(more) = added.get("document_blocks").and_then(Value::as_array).filter(|more| !more.is_empty()) {
        out.push("\n=== БЛОКИ (добавлены)".into());
        out.extend(blocks(more, &HashSet::new()));
    }
    let others: BTreeMap<&String, &Value> = added.iter().filter(|(name, _)| !["continuation", "host_note", "document_blocks"].contains(&name.as_str())).collect();
    out.extend(others.into_iter().map(|(name, value)| format!("{name}: {}", sorted(value))));
    Ok(out.join("\n") + "\n")
}

fn object(text: &str) -> Result<Map<String, Value>, String> {
    serde_json::from_str(text).map_err(|_| "Packet input is not a JSON object.".into())
}

fn minute(date: &str) -> String {
    date.chars().take(16).collect::<String>().replace('T', " ")
}

fn blocks<'a>(blocks: &'a [Value], headings: &'a HashSet<&str>) -> impl Iterator<Item = String> + 'a {
    blocks.iter().filter_map(|block| {
        let (id, text) = (block["id"].as_str()?, swift_trim(block["text"].as_str()?));
        // The outline has it.
        (!headings.contains(text)).then(|| format!("§{id} {}", escaped(text)))
    })
}

fn source(id: &str, text: &str) -> String {
    let text = &text.replace("\r\n", "\n");
    let (header, parts) = split(text);
    let (mut date, mut kind) = (None, None);
    let mut lines = Vec::new();
    for line in header.split('\n').filter(|line| !line.trim().is_empty()) {
        match line.split_once(": ") {
            Some(("date", value)) => date = date.or(Some(value)),
            Some(("kind", value)) => kind = kind.or(Some(value)),
            _ => {}
        }
        if !DROPPED.contains(&line.split(':').next().unwrap_or(line)) {
            lines.push(line.to_string());
        }
    }
    let mut marker = format!("\n§{id} {}", minute(date.unwrap_or_default()));
    if let Some(kind) = kind.and_then(|kind| kind.split(' ').find(|word| !word.is_empty())).filter(|kind| *kind != "text") {
        marker += &format!(" {kind}");
    }
    lines.insert(0, marker);
    let mut seen: HashSet<String> = HashSet::new();
    for (label, text) in parts {
        let text = cleaned(text);
        if text.is_empty() {
            continue;
        }
        let words = words(&text);
        let text = escaped(&text);
        if label == EARLIER {
            let new = words.difference(&seen).count() as f64 / words.len().max(1) as f64;
            if new < NOVELTY {
                continue;
            }
            lines.push(format!("~ ранее:\n{text}"));
        } else if label == "primary document" {
            lines.push(text);
        } else {
            lines.push(format!("~ {label}:\n{text}"));
        }
        seen.extend(words);
    }
    lines.join("\n")
}

/// The note's header, and its parts under `--- label ---`, as the read tools show them.
fn split(text: &str) -> (&str, Vec<(&str, &str)>) {
    let (mut header, mut parts, mut open, mut from) = (text, Vec::new(), None, 0);
    while let Some(at) = text[from..].find("\n--- ").map(|at| from + at) {
        let label = &text[at + 5..];
        let line = label.split('\n').next().unwrap_or(label);
        let label = line.strip_suffix(" ---").filter(|label| !label.is_empty() && at + 5 + line.len() < text.len());
        let Some(label) = label else {
            from = at + 1;
            continue;
        };
        match open.take() {
            None => header = &text[..at],
            Some((label, start)) => parts.push((label, &text[start..at])),
        }
        from = at + 5 + line.len() + 1;
        open = Some((label, from));
    }
    parts.extend(open.map(|(label, start)| (label, &text[start..])));
    (header, parts)
}

fn cleaned(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find("[[Wimm_") {
        let name = &rest[at + 7..];
        let end = name.find(']').filter(|end| *end > 0 && name[*end..].starts_with("]]"));
        let end = end.map_or(at + 7, |end| at + 7 + end + 2);
        out.push_str(if end == at + 7 { &rest[..end] } else { &rest[..at] });
        rest = &rest[end..];
    }
    out.push_str(rest);
    let mut lines = out.split('\n').peekable();
    let (mut out, mut empty) = (String::with_capacity(text.len()), 0);
    while let Some(line) = lines.next() {
        let is_last = lines.peek().is_none();
        let line = if is_last { line } else { line.trim_end_matches([' ', '\t']) };
        empty = if line.is_empty() { empty + 1 } else { 0 };
        if empty < 2 || is_last {
            out.push_str(line);
            out.push_str(if is_last { "" } else { "\n" });
        }
    }
    swift_trim(&out).into()
}

/// A line of the user's that looks like the start of a source or a block gets a space before it.
fn escaped(text: &str) -> String {
    let is_end = |c: char| matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}' | '\u{2028}' | '\u{2029}');
    let mut out = String::with_capacity(text.len());
    for line in text.split_inclusive(is_end) {
        let number = line.strip_prefix('§').and_then(|line| line.strip_prefix(['S', 'b', 'P']));
        let after = number.map(|number| (number, number.trim_start_matches(char::is_numeric)));
        if after.is_some_and(|(number, after)| after.len() < number.len() && after.starts_with(' ')) {
            out.push(' ');
        }
        out.push_str(line);
    }
    out
}

fn words(text: &str) -> HashSet<String> {
    let is_part = |c: char| c.is_alphanumeric() || c == '_' || is_mark(c);
    text.to_lowercase().split(|c| !is_part(c)).filter(|word| !word.is_empty()).map(str::to_string).collect()
}
