//! A topic may open with a status line, `**Состояние на 5 ноября:** …`. When an edit changes the topic, the
//! line is written anew as a whole, never added to. The model writes its text and the date is set here: it
//! is the day of the newest note that the text cites, not the day of the pass.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::ops::Range;

use chrono::Datelike;
use serde::Serialize;
use serde_json::{json, Value};

use crate::document::{context_ids, is_definition, open_numbers, sorted, LINE_ENDS};
use crate::earlier_passes::heading_path;
use crate::letters::{nfc, swift_trim};
use crate::open_items::placeholders;
use crate::packet::{first, is_longer};
use crate::prepare::text;
use crate::reply::StatusUpdate;
use crate::sent_packet::Packet;
use crate::splice::{Edit, Kind};

/// Of a line without its label.
const LENGTH: usize = 800;
/// As they stand after a day's number.
pub(crate) const MONTHS: [&str; 12] =
    ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря"];

#[derive(Debug, Serialize)]
pub struct Outcome {
    block: String,
    heading: String,
    accepted: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
    /// As it was written: `Состояние на 10 ноября:`.
    #[serde(skip_serializing_if = "Option::is_none")]
    label: Option<String>,
    /// The old line.
    #[serde(skip_serializing_if = "Option::is_none")]
    deleted: Option<String>,
}

#[cfg(target_os = "macos")]
impl Outcome {
    /// The block and why it stays as it was.
    pub(crate) fn kept(&self) -> Option<(&str, &str)> {
        (!self.accepted).then(|| (self.block.as_str(), self.reason.as_deref().unwrap_or_default()))
    }
}

/// An accepted edit: the place it names and its text.
pub(crate) struct Accepted<'a> {
    pub(crate) target: usize,
    pub(crate) text: &'a str,
}

#[derive(Default)]
pub(crate) struct Lines {
    pub(crate) edits: Vec<Edit>,
    pub(crate) outcomes: Vec<Outcome>,
    /// Lines of changed topics that stay as they were.
    pub(crate) needed: Vec<usize>,
}

/// Each line is checked on its own. A refused one stays as it was and takes no edit with it.
/// `named` are the sources of the accepted edits; `rewritten` are the blocks where they change a phrase.
pub(crate) fn resolve(
    packet: &Packet, updates: &[StatusUpdate], accepted: &[Accepted], named: &BTreeSet<String>, rewritten: &HashSet<usize>,
) -> Lines {
    let mut open: Vec<usize> = Vec::new();
    for edit in accepted.iter().filter(|edit| !is_edition(&packet.document.all[edit.target].text)) {
        // An edit of the line itself is its update.
        open.extend(line_of(packet, edit.target).filter(|line| !open.contains(line) && !rewritten.contains(line)));
    }
    let (mut lines, mut seen) = (Lines::default(), HashSet::new());
    for update in updates {
        let place = packet.document.place(&update.block);
        let topic = place.and_then(|at| topic(packet, at));
        let heading = topic.and_then(|topic| packet.document.parsed[topic.start].as_ref()).map(|heading| heading.line.clone());
        let mut outcome = Outcome {
            block: update.block.clone(), heading: heading.unwrap_or_default(), accepted: false, reason: None, label: None, deleted: None,
        };
        let line = place.filter(|at| open.contains(at)).ok_or_else(|| format!("{} is not the status line of a topic this reply edited", update.block));
        let is_first = |at| if seen.insert(at) { Ok(at) } else { Err("a second update of the same status line".into()) };
        match line.and_then(is_first).and_then(|at| Ok((at, rewrite(packet, at, &update.text, accepted, named)?))) {
            Ok((at, (label, text))) => {
                outcome.accepted = true;
                outcome.label = Some(label);
                outcome.deleted = Some(packet.document.all[at].text.clone());
                lines.edits.push(Edit { block: at, kind: Kind::Whole, text });
            }
            Err(reason) => outcome.reason = Some(first(&reason, 300).to_string()),
        }
        lines.outcomes.push(outcome);
    }
    lines.needed = open.into_iter().filter(|at| !lines.edits.iter().any(|edit| edit.block == *at)).collect();
    lines
}

/// The label and the whole line.
fn rewrite(packet: &Packet, at: usize, new: &str, accepted: &[Accepted], named: &BTreeSet<String>) -> Result<(String, String), String> {
    let old = &packet.document.all[at].text;
    let label = Label::of(old).ok_or("the line has no label")?;
    let new = swift_trim(new);
    let body = Label::of(new).map_or(new, |own| own.body);
    if body.is_empty() || is_longer(body, LENGTH) {
        return Err(format!("status text is empty or longer than {LENGTH} characters"));
    }
    // CR LF is one character, so CR LF LF is no blank line.
    if body.replace("\r\n", "\r").contains("\n\n") || body.contains('\0') || is_definition(body) {
        return Err("status text must be one paragraph without citation definitions".into());
    }
    let (numbers, kept) = (open_numbers(old), open_numbers(body));
    if placeholders(body) > 0 || kept.iter().any(|number| !numbers.contains(number)) {
        return Err("a status line does not open or number items".into());
    }

    let topic = topic(packet, at).unwrap_or(at..at + 1);
    let others = topic.filter(|other| *other != at).map(|other| packet.document.all[other].text.as_str());
    let others: Vec<&str> = others.chain(accepted.iter().map(|edit| edit.text)).collect();
    let (before, after) = (ids(old), ids(body));
    let elsewhere: BTreeSet<String> = others.iter().flat_map(|text| context_ids(text)).collect();
    // The line sums the topic up and is no evidence itself.
    let mut new = after.difference(&before);
    if let Some(id) = new.clone().find(|id| !elsewhere.contains(*id)) {
        return Err(format!("cites {id}, which the topic does not cite"));
    }
    if let Some(id) = new.find(|id| packet.has(id) && !named.contains(*id)) {
        return Err(format!("cites {id} without an accepted edit that names it"));
    }
    if let Some(id) = before.difference(&after).find(|id| !elsewhere.contains(*id)) {
        return Err(format!("drops {id}, which the topic cites nowhere else"));
    }
    // The line is often the only way to a page.
    let (kept_links, links) = (links(body), others.iter().flat_map(|text| links(text)).collect::<BTreeSet<_>>());
    if let Some(link) = self::links(old).iter().find(|link| !kept_links.contains(*link) && !links.contains(*link)) {
        return Err(format!("drops the link {link}, which the topic has nowhere else"));
    }

    let written = match label.dated {
        None => label.inner.to_string(),
        Some(Dated { kind, suffix, end }) => {
            let date = newest(packet, &after).ok_or("cites no source with a known date; the host cannot date the line")?;
            format!("{kind} {date}{suffix}{end}")
        }
    };
    let markers: String = numbers.iter().filter(|number| !kept.contains(number)).map(|number| format!(" **[D{number}]**")).collect();
    let line = format!("**{written}** {body}{markers}");
    Ok((written, line))
}

fn ids(text: &str) -> BTreeSet<String> {
    context_ids(text).into_iter().collect()
}

/// `10 ноября`, with the year when it is not the pass's.
fn newest(packet: &Packet, cited: &BTreeSet<String>) -> Option<String> {
    let mut dates: HashMap<&str, &str> = HashMap::new();
    for row in packet.all_rows() {
        if let (Some(id), Some(date)) = (text(row, "source_id"), text(row, "recorded_at_local")) {
            dates.entry(id).or_insert(first(date, 10));
        }
    }
    let newest = cited.iter().filter_map(|id| dates.get(id.as_str())).max()?;
    let parts: Vec<usize> = newest.split('-').filter_map(|part| part.parse().ok()).collect();
    let [year, month @ 1..=12, day @ 1..=31] = parts[..] else { return None };
    let year = if i32::try_from(year) == Ok(packet.created.year()) { String::new() } else { format!(" {year}") };
    Some(format!("{day} {}{year}", MONTHS[month - 1]))
}

/// The service line that says what the last edit changed.
pub(crate) fn is_edition(block: &str) -> bool {
    nfc(swift_trim(block)).starts_with("**Редакция:")
}

/// The blocks under the nearest heading of the first three levels, with its deeper headings, up to the
/// citation definitions.
fn topic(packet: &Packet, at: usize) -> Option<Range<usize>> {
    let depth = |at: usize| packet.document.parsed[at].as_ref().map_or(9, |heading| heading.depth);
    let head = (0..=at).rev().find(|at| depth(*at) <= 3)?;
    let rest = head + 1..packet.document.all.len();
    Some(head..head + 1 + rest.take_while(|at| depth(*at) > depth(head) && !packet.document.definitions[*at]).count())
}

/// The status line stands before the topic's first subheading.
fn line_of(packet: &Packet, at: usize) -> Option<usize> {
    packet.document.own_text(topic(packet, at)?.start).find(|at| Label::of(&packet.document.all[*at].text).is_some())
}

struct Label<'a> {
    /// `Состояние на 5 ноября (план):`
    inner: &'a str,
    /// `None` for one without a date, as `Итог периода:`. It stays as it is.
    dated: Option<Dated<'a>>,
    body: &'a str,
}

struct Dated<'a> {
    kind: &'a str,
    /// ` (план)`
    suffix: &'a str,
    /// A colon or a full stop.
    end: &'a str,
}

impl Label<'_> {
    fn of(block: &str) -> Option<Label<'_>> {
        let text = swift_trim(block).strip_prefix("**")?;
        let (inner, body) = text.split_once("**")?;
        let is_status = text.starts_with("Состояние на ") || text.starts_with("Итог");
        let is_one_line = !inner.replace("\r\n", "\r").contains('\n');
        (is_status && is_one_line).then(|| Label { inner, dated: Dated::of(inner), body: swift_trim(body) })
    }
}

impl Dated<'_> {
    fn of(inner: &str) -> Option<Dated<'_>> {
        let kind = ["Состояние на", "Итог на"].into_iter().find(|kind| inner.starts_with(kind))?;
        let (kind, rest) = inner.split_at(kind.len());
        let rest = rest.strip_prefix(' ')?;
        let (rest, end) = rest.split_at(rest.strip_suffix([':', '.'])?.len());
        // The last brackets, with something before them.
        let brackets = rest.strip_suffix(')').and_then(|open| {
            let from = open.rfind(')').map_or(rest.chars().next()?.len_utf8(), |at| at + 1);
            Some(from + open.get(from..)?.find(" (")?)
        });
        let (date, suffix) = rest.split_at(brackets.unwrap_or(rest.len()));
        (!date.is_empty() && !date.contains(LINE_ENDS)).then_some(Dated { kind, suffix, end })
    }
}

/// Where Markdown links lead, and the names of `<a id="…">` anchors.
fn links(text: &str) -> BTreeSet<String> {
    let targets = text.split("](").skip(1).filter_map(|after| {
        let (target, _) = after.split_once(')')?;
        (!target.contains(char::is_whitespace)).then_some(target)
    });
    let anchors = text.split("<a").skip(1).filter_map(|after| {
        let name = after.trim_start();
        (name.len() < after.len()).then(|| name.strip_prefix("id=\"")?.split_once('"')).flatten().map(|(name, _)| name)
    });
    targets.chain(anchors).filter(|link| !link.is_empty()).map(|link| nfc(link).into_owned()).collect()
}

/// What the model gets to write the lines from: each with the paragraphs just added to its topic, and no sources.
pub(crate) fn prompt(packet: &Packet, needed: &[usize], accepted: &[Accepted]) -> String {
    let lines = needed.iter().filter_map(|at| {
        let topic = topic(packet, *at)?;
        let new: Vec<&str> = accepted.iter().filter(|edit| topic.contains(&edit.target)).map(|edit| swift_trim(edit.text)).collect();
        let block = &packet.document.all[*at];
        Some(json!({"block":block.id, "topic":heading_path(&packet.document, topic.start), "current_status":swift_trim(&block.text), "new_paragraphs":new}))
    });
    sorted(&json!({"task":"status_refresh", "status_lines":lines.collect::<Value>()}))
}

#[cfg(test)]
mod tests {
    use super::Label;

    #[test]
    fn only_a_bold_start_is_a_status_line() {
        assert!(Label::of("**Состояние на 5 ноября:** счёт оплачен [S1].").is_some());
        assert!(Label::of("Состояние на 5 ноября: счёт **не** оплачен [S1].").is_none());
        assert!(Label::of("Итог: **не** решено [S1].").is_none());
    }
}
