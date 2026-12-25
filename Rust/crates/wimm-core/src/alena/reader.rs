//! What Алёна reads of the user's notes and of the personal document to answer one question.
//!
//! She gets short lists with IDs first and then reads the few items that she needs in full. Every answer is data for the
//! model; one that begins with `error:` or `not_found:` says what to do next and does not end the exchange. The notes, the
//! document and the queue of questions stay as they were when the reader was opened.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use chrono::{DateTime, Days, FixedOffset, Local, LocalResult, NaiveDate, NaiveDateTime, Offset, TimeDelta, TimeZone, Utc};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

use super::log::{self, day_start, Reply};
use super::message::{clipped, exchange_lines};
use super::questions::open_questions;
use super::text::past_weekday;
use crate::document::{integer, sorted, Snapshot};
use crate::evidence::read_note;
use crate::identity::iso8601;
use crate::letters::{swift_trim, without_bom};
use crate::library::Note;
use crate::marks::note_lines;
use crate::recall::{SearchSnapshot, Window};
use crate::store::Store;

/// Any answer: the model pays for every byte.
const MAX_BYTES: usize = 64_000;
const HEADINGS: usize = 100;
const SECTION_BYTES: usize = 16_000;
const FIND_BYTES: usize = 16_000;
const MAX_BLOCKS: usize = 20;
const MAX_QUERIES: usize = 6;
const OPEN_ITEMS: usize = 80;
const OPEN_ITEM_PREVIEW: usize = 200;
const OPEN_ITEMS_BYTES: usize = 36_000;
/// A list of a period holds a whole day in one or two reads; a search by words stays short.
const PERIOD_NOTES: usize = 50;
const FOUND_NOTES: usize = 10;
const LAST_HOUR_NOTES: usize = 20;
const NOTE_PREVIEW: usize = 240;
const LISTING_BYTES: usize = 24_000;
const NOTE_PAGE: usize = 12_000;
const QUESTIONS: usize = 10;
const QUESTION_LENGTH: usize = 600;
const SESSION_BYTES: usize = 24_000;
const SESSION_NOTES: usize = 500;
const SESSION_REPLIES: usize = 15;
/// How many exchanges of the past day she remembers.
const REMEMBERED: usize = 5;

const NO_DOCUMENT: &str = "not_found: no personal document is open";
const PAGED: &str = r#""offset":{"type":"integer","minimum":0}"#;

/// A file, or the text that the app holds.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Document {
    Path(PathBuf),
    Text(String),
}

impl Document {
    /// `None` for a file that cannot be read.
    fn text(&self) -> Option<String> {
        let text = match self {
            Document::Path(path) => std::fs::read_to_string(path).ok()?,
            Document::Text(text) => text.clone(),
        };
        Some(without_bom(&text).to_string())
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Open {
    /// An empty one, or a file that cannot be read, means that there is none.
    pub(crate) document: Document,
    /// The secretary's `review_queue.md`.
    pub(crate) queue: Option<Document>,
    /// When the note that asks was begun, by its file name.
    pub(crate) source_date: Option<DateTime<Utc>>,
    pub(crate) as_of: DateTime<Utc>,
}

/// A read tool as the model is told of it.
pub(crate) struct ToolText {
    pub(crate) name: &'static str,
    pub(crate) description: &'static str,
    /// A JSON schema.
    pub(crate) parameters: String,
}

/// Why a tool has no result.
enum Miss {
    /// What the model is told instead.
    Told(String),
    /// The notes cannot be read; the code of the failure.
    Unread(&'static str),
}

impl From<&str> for Miss {
    fn from(text: &str) -> Miss {
        Miss::Told(text.to_string())
    }
}

impl From<String> for Miss {
    fn from(text: String) -> Miss {
        Miss::Told(text)
    }
}

/// The notes, or the code of the failure to list them.
pub(crate) type Notes = Result<Arc<SearchSnapshot>, &'static str>;

/// A note as she reads it, and its length in characters.
type Rendered = Arc<(String, usize)>;

pub(crate) struct Reader {
    store: Store,
    notes: Mutex<Notes>,
    document: Option<Arc<Snapshot>>,
    queue: Option<String>,
    /// The moment of the question: only notes before it are read.
    asked: DateTime<Utc>,
    as_of: DateTime<Utc>,
    rendered: Mutex<HashMap<String, Rendered>>,
    evidence: Mutex<Vec<String>>,
}

impl Reader {
    /// `notes` without the note that asks.
    pub(crate) fn open(store: &Store, notes: Notes, open: &Open) -> Reader {
        Reader {
            store: store.clone(),
            notes: Mutex::new(notes),
            document: open.document.text().filter(|text| !text.is_empty()).map(|text| parsed(&text)),
            queue: open.queue.as_ref().and_then(Document::text),
            asked: open.source_date.unwrap_or(open.as_of),
            as_of: open.as_of,
            rendered: Mutex::default(),
            evidence: Mutex::default(),
        }
    }

    /// Notes once listed stay as they are for the whole question. A failure does not: the next read may find them.
    pub(crate) fn look_again(&self, list: impl FnOnce() -> Notes) {
        if self.listed().is_err() {
            let notes = list();
            let mut known = lock(&self.notes);
            if known.is_err() {
                *known = notes;
            }
        }
    }

    pub(crate) fn listed(&self) -> Notes {
        lock(&self.notes).clone()
    }

    /// The questions of the secretary are offered only when there is a queue to read them from.
    pub(crate) fn tools(&self) -> Vec<ToolText> {
        let mut tools = tools();
        tools.retain(|tool| tool.name != "secretary_questions" || self.queue.is_some());
        tools
    }

    /// Everything that was read, for the saved exchange. Refusals are not in it.
    pub(crate) fn transcript(&self) -> String {
        lock(&self.evidence).join("\n\n")
    }

    /// First pages of the three reads that most questions begin with, so that the model spends no round on them.
    /// With `require_notes` a failure to read the notes is an error with its code: a read made ahead of the question must
    /// not hand it a failure that may be over by then.
    pub(crate) fn preload(&self, require_notes: bool) -> Result<String, String> {
        let notes = self.answer("notes_today", "{}");
        if let (true, Err(Miss::Unread(code))) = (require_notes, &notes) {
            return Err(code.to_string());
        }
        let outline = self.read("document_outline", "{}");
        let items = self.read("open_items", "{}");
        let today = self.told("notes_today", "{}", notes);
        Ok(format!("document_outline:\n{outline}\n\nopen_items:\n{items}\n\nnotes_today:\n{today}"))
    }

    /// Notes that cannot be read are an answer too: the document tools still work.
    pub(crate) fn read(&self, name: &str, arguments: &str) -> String {
        self.told(name, arguments, self.answer(name, arguments))
    }

    /// The notes of the day that a question names («в прошлый четверг»). An outcome such as «я туда ходил» often holds
    /// neither the place nor the day, so a search by words would miss it.
    /// `today` is the day that she is told, which can be the one after a read made ahead.
    pub(crate) fn past_day(&self, query: &str, today: NaiveDate) -> Option<String> {
        let day = past_weekday(query, today)?;
        let arguments = format!(r#"{{"since":"{day}","until":"{day}"}}"#);
        let page = self.read("search_notes", &arguments);
        Some(format!("search_notes {arguments}:\n{page}"))
    }

    /// Her memory: the last exchanges of the past day, the oldest first. A typed line is no note, so it survives only
    /// here. Everything from `excluding_since` on is left out: the log of a work session has it.
    pub(crate) fn recent_exchanges(&self, excluding_since: Option<DateTime<Utc>>) -> Option<String> {
        // Left out before the count: a long session must not push the memory out.
        let is_before = |reply: &Reply| excluding_since.is_none_or(|since| reply.date < since);
        let all = log::recent(&self.store, self.as_of, usize::MAX).into_iter();
        let replies: Vec<Reply> = all.filter(is_before).take(REMEMBERED).collect();
        if replies.is_empty() {
            return None;
        }
        let lines = exchange_lines(&replies, &Local);
        self.keep("recent_exchanges", &lines);
        Some(lines)
    }

    /// Everything of a work session so far: its notes in full, the oldest first, then what the two said.
    pub(crate) fn session_log(&self, since: DateTime<Utc>) -> String {
        self.session(since, SESSION_BYTES)
    }

    /// When the notes outgrow `limit` the newest are kept whole and the rest are counted. The replies have as much again.
    fn session(&self, since: DateTime<Utc>, limit: usize) -> String {
        let clock = |date: DateTime<Local>| date.format("%H:%M").to_string();
        let mut parts = Vec::new();
        match self.listed() {
            Ok(notes) => {
                let page = notes.recent(&self.window(Some(since), self.asked), false, 0, SESSION_NOTES);
                let line = |note: &Arc<Note>| format!("{} [N:{}] {}", clock(note.date), note.id, swift_trim(&note.text));
                let mut lines = fitting(page.items.iter().map(line), limit);
                if lines.len() < page.items.len() {
                    let left = page.items.len() - lines.len();
                    parts.push(format!("(ещё {left} более ранних записей не поместились: search_notes с since)"));
                }
                lines.reverse();
                parts.extend(lines);
            }
            Err(code) => parts.push(format!(
                "(заметки этой работы сейчас не читаются: {code}; скажи об этом и не догадывайся, что в них)"
            )),
        }
        let line = |reply: &Reply| {
            let (request, answer) = (clipped(&reply.request), clipped(&reply.answer));
            format!("{} он: «{request}» ты: «{answer}»", clock(reply.date.with_timezone(&Local)))
        };
        // What she said on her own in the silence belongs to the log, though not to her memory.
        let mut replies = log::past_day(&self.store, self.as_of);
        replies.retain(|reply| reply.date >= since);
        let said = fitting(replies.iter().take(SESSION_REPLIES).map(line), limit);
        if !said.is_empty() {
            parts.push("Твои реплики в этой работе, от новых к старым:".into());
            parts.extend(said);
        }
        let result = parts.join("\n");
        self.keep("work_session_log", &result);
        result
    }

    /// The answer in words, kept for the saved exchange when it is a result.
    fn told(&self, name: &str, arguments: &str, answer: Result<String, Miss>) -> String {
        match answer {
            Ok(result) => {
                self.keep(&format!("{name} {arguments}"), &result);
                result
            }
            Err(Miss::Told(text)) => text,
            Err(Miss::Unread(code)) => format!(
                "error: the user's notes cannot be read right now ({code}); say so and do not guess what they contain; \
                 the document tools still work"
            ),
        }
    }

    fn keep(&self, title: &str, result: &str) {
        lock(&self.evidence).push(format!("### {title}\n\n{result}"));
    }

    fn answer(&self, name: &str, arguments: &str) -> Result<String, Miss> {
        let Ok(args) = serde_json::from_str::<Map<String, Value>>(arguments) else {
            return Err("error: arguments must be a JSON object".into());
        };
        let offset = integer(args.get("offset")).unwrap_or(0);
        let Ok(offset) = usize::try_from(offset) else { return Err("error: offset must be nonnegative".into()) };
        let result = match name {
            "document_outline" => {
                let document = self.document.as_deref().ok_or(NO_DOCUMENT)?;
                let headings = document.headings(usize::MAX);
                let shown = headings.iter().skip(offset).take(HEADINGS).map(|at| document.heading(*at));
                page(shown, offset, headings.len(), usize::MAX)
            }
            "document_section" => {
                let id = text(&args, "id").ok_or("error: id required (a heading ID from document_outline)")?;
                sorted(&camel(self.document().section(id, offset, SECTION_BYTES).0))
            }
            "document_blocks" => self.blocks(&args)?,
            "document_find" => {
                let queries = strings(&args, "queries").or_else(|| Some(vec![text(&args, "query")?.to_string()]));
                let queries: Vec<String> = queries.unwrap_or_default().iter()
                    .map(|query| swift_trim(query).to_string()).filter(|query| !query.is_empty()).collect();
                if queries.is_empty() || queries.len() > MAX_QUERIES {
                    return Err("error: supply 1–6 non-empty queries".into());
                }
                sorted(&camel(self.document.as_deref().ok_or(NO_DOCUMENT)?.find(&queries, FIND_BYTES)))
            }
            "open_items" => {
                let items = self.document.as_deref().ok_or(NO_DOCUMENT)?.open_items();
                if items.is_empty() {
                    return Err("not_found: the document has no open matters marked [D…]".into());
                }
                let shown = items.iter().skip(offset).take(OPEN_ITEMS).map(|item| {
                    let preview = start(item["text"].as_str().unwrap_or_default(), OPEN_ITEM_PREVIEW);
                    let path = item["path"].as_str().unwrap_or_default();
                    json!({"number":item["number"], "id":item["id"], "path":path, "preview":preview})
                });
                page(shown, offset, items.len(), OPEN_ITEMS_BYTES)
            }
            "search_notes" => self.search(&args, offset)?,
            "notes_today" => {
                let midnight = day_start(self.asked.with_timezone(&Local).date_naive(), &Local);
                // Just after midnight the last hour counts as today.
                self.listing(midnight.min(self.as_of - TimeDelta::hours(1)), offset, PERIOD_NOTES)?
            }
            "notes_last_hour" => self.listing(self.asked - TimeDelta::hours(1), offset, LAST_HOUR_NOTES)?,
            "previous_note" => self.note(None, offset)?,
            "read_note" => self.note(Some(text(&args, "id").ok_or("error: id required")?), offset)?,
            "secretary_questions" => {
                let queue = self.queue.as_deref().ok_or("not_found: the secretary's question queue is not available")?;
                let questions = open_questions(queue);
                let shown = questions.iter().skip(offset).take(QUESTIONS).map(|question| {
                    let mut item = json!({"number":question.number, "text":start(&question.text, QUESTION_LENGTH)});
                    if !question.options.is_empty() {
                        item["options"] = question.options.iter().map(|(key, label)| format!("{key}) {label}")).collect();
                    }
                    if let Some(key) = &question.recommend {
                        item["recommend"] = json!(key);
                    }
                    item
                });
                page(shown, offset, questions.len(), usize::MAX)
            }
            _ => return Err("error: unavailable read tool".into()),
        };
        if result.len() > MAX_BYTES {
            return Err("error: read exceeds 64000 bytes; request individual blocks or a smaller page".into());
        }
        Ok(result)
    }

    /// Without a document, one that has nothing in it.
    fn document(&self) -> Arc<Snapshot> {
        self.document.clone().unwrap_or_else(|| Arc::new(Snapshot::new("")))
    }

    fn blocks(&self, args: &Map<String, Value>) -> Result<String, Miss> {
        let ids = strings(args, "ids").filter(|ids| (1..=MAX_BLOCKS).contains(&ids.len()));
        let read = self.document().blocks(&ids.ok_or("error: supply 1–20 block IDs")?);
        let texts = read["blocks"].as_array().into_iter().flatten().filter_map(|block| block["text"].as_str());
        if texts.map(str::len).sum::<usize>() > MAX_BYTES {
            return Err("error: requested blocks exceed 64000 bytes; request fewer IDs".into());
        }
        Ok(sorted(&read))
    }

    fn notes(&self) -> Result<Arc<SearchSnapshot>, Miss> {
        self.listed().map_err(Miss::Unread)
    }

    /// `until` is not in it, and nothing is later than the question.
    fn window(&self, since: Option<DateTime<Utc>>, until: DateTime<Utc>) -> Window {
        Window { since: since.map(to_millisecond), until: Some(to_millisecond(until.min(self.asked))), updated_since: None }
    }

    fn listing(&self, since: DateTime<Utc>, offset: usize, limit: usize) -> Result<String, Miss> {
        let found = self.notes()?.recent(&self.window(Some(since), self.asked), true, offset, limit);
        Ok(page(found.items.iter().map(|note| listed(note, &note.text)), offset, found.total, LISTING_BYTES))
    }

    fn search(&self, args: &Map<String, Value>, offset: usize) -> Result<String, Miss> {
        let query = swift_trim(text(args, "query").unwrap_or_default());
        let date = |key| text(args, key).map(swift_trim).filter(|date| !date.is_empty());
        let unread = |date: &str| format!("error: cannot read date {date}; use YYYY-MM-DD");
        let bound = |key, is_end| date(key).map(|date| moment(&Local, date, is_end).ok_or_else(|| unread(date))).transpose();
        let (since, until) = (bound("since", false)?, bound("until", true)?);
        if query.is_empty() && since.is_none() && until.is_none() {
            return Err("error: give query words, or since/until to list a period".into());
        }
        let limit = if query.is_empty() { PERIOD_NOTES } else { FOUND_NOTES };
        if offset > i64::MAX as usize - limit - 1 {
            return Err("error: offset is too large".into());
        }
        let (notes, window) = (self.notes()?, self.window(since, until.unwrap_or(self.asked)));
        let (items, total): (Vec<Value>, usize) = if query.is_empty() {
            let found = notes.recent(&window, true, offset, limit);
            (found.items.iter().map(|note| listed(note, &note.text)).collect(), found.total)
        } else {
            let found = notes.search(query, &window, offset, limit).ok_or(Miss::Unread("internal"))?;
            (found.items.iter().map(|hit| listed(&hit.note, &hit.snippet)).collect(), found.total)
        };
        if items.is_empty() && offset == 0 {
            let what = if query.is_empty() { "this period" } else { "all of these words" };
            return Err(format!("not_found: no note matches {what}; try fewer or other words, or a wider period").into());
        }
        Ok(page(items.into_iter(), offset, total, LISTING_BYTES))
    }

    /// Without `id` the note right before the question, silent ones included.
    fn note(&self, id: Option<&str>, offset: usize) -> Result<String, Miss> {
        let notes = self.notes()?;
        let note = notes.read(id, to_millisecond(self.asked)).ok_or(
            "not_found: no matching prior note; use an ID exactly as notes_today, notes_last_hour or search_notes returned it",
        )?;
        let rendered = self.rendered(note);
        let (text, total) = (&rendered.0, rendered.1);
        let text = start(&text[start(text, offset).len()..], NOTE_PAGE);
        let mut read = json!({"id":note.id, "date":iso8601(note.date), "text":text, "totalCharacters":total});
        let next = offset.saturating_add(text.graphemes(true).count());
        if next < total {
            read["nextOffset"] = json!(next);
        }
        Ok(sorted(&read))
    }

    /// The pages of one note must fit together, so its files are read once.
    fn rendered(&self, note: &Note) -> Rendered {
        let mut rendered = lock(&self.rendered);
        let read = || {
            let text = read_note(note, true, note_lines(&self.store, note));
            // The first line is the ID, which stands beside the text.
            let text = text.split_once('\n').map_or("", |(_, rest)| rest).to_string();
            let total = text.graphemes(true).count();
            Arc::new((text, total))
        };
        rendered.entry(note.id.clone()).or_insert_with(read).clone()
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

// MARK: - The document

/// The document of the last question. The next one is mostly about the same version, and to parse it and to prepare its
/// search takes longer than any read.
static LAST: Mutex<Option<([u8; 32], Arc<Snapshot>)>> = Mutex::new(None);

fn parsed(text: &str) -> Arc<Snapshot> {
    let digest: [u8; 32] = Sha256::digest(text.as_bytes()).into();
    let mut last = lock(&LAST);
    match &*last {
        Some((known, document)) if *known == digest => document.clone(),
        _ => last.insert((digest, Arc::new(Snapshot::new(text)))).1.clone(),
    }
}

/// Frees the memory of the last document. A reader still open keeps its own.
pub(crate) fn forget_document() {
    *lock(&LAST) = None;
}

/// `total_blocks` → `totalBlocks`: the prompt and the saved exchanges know these names.
fn camel(value: Value) -> Value {
    let name = |key: String| {
        let mut words = key.split('_');
        let first = words.next().unwrap_or_default().to_string();
        words.fold(first, |name, word| name + &word[..1].to_uppercase() + &word[1..])
    };
    match value {
        Value::Object(fields) => fields.into_iter().map(|(key, value)| (name(key), camel(value))).collect(),
        Value::Array(items) => items.into_iter().map(camel).collect(),
        other => other,
    }
}

// MARK: - Pages

/// One page of a list: whole items within `limit` bytes, at least one, and where the next page begins.
fn page(items: impl Iterator<Item = Value>, offset: usize, total: usize, limit: usize) -> String {
    // The frame around the items, and a comma after each.
    let mut bytes = 128;
    let mut shown = Vec::new();
    for item in items {
        let item = sorted(&item);
        bytes += item.len() + 1;
        if !shown.is_empty() && bytes > limit {
            break;
        }
        shown.push(item);
    }
    let next = offset.saturating_add(shown.len());
    let next = if next < total { format!(r#""nextOffset":{next},"#) } else { String::new() };
    format!(r#"{{"items":[{}],{next}"total":{total}}}"#, shown.join(","))
}

/// The first lines that fit `limit` bytes, at least one.
fn fitting(lines: impl Iterator<Item = String>, limit: usize) -> Vec<String> {
    let mut bytes = 0;
    let mut kept = Vec::new();
    for line in lines {
        bytes += line.len();
        if !kept.is_empty() && bytes > limit {
            break;
        }
        kept.push(line);
    }
    kept
}

fn listed(note: &Note, text: &str) -> Value {
    let preview: String = text.chars().take(NOTE_PREVIEW).collect();
    let mut item = json!({"id":note.id, "date":iso8601(note.date), "kind":note.kind.as_str(), "preview":preview});
    if let Some(speech) = &note.speech {
        item["speech"] = json!(speech);
    }
    item
}

/// The first `count` characters as the user sees them: an emoji or a letter with its marks is never cut in half.
fn start(text: &str, count: usize) -> &str {
    if text.len() <= count {
        return text;
    }
    text.grapheme_indices(true).nth(count).map_or(text, |(end, _)| &text[..end])
}

// MARK: - Arguments

fn text<'a>(args: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str)
}

/// A list of nothing but texts.
fn strings(args: &Map<String, Value>, key: &str) -> Option<Vec<String>> {
    args.get(key)?.as_array()?.iter().map(|item| item.as_str().map(str::to_string)).collect()
}

// MARK: - Dates

/// The next whole millisecond: a bound must not take in a note that is a moment older.
fn to_millisecond(date: DateTime<Utc>) -> DateTime<Local> {
    let part = i64::from(date.timestamp_subsec_nanos() % 1_000_000);
    let missing = if part > 0 { 1_000_000 - part } else { 0 };
    (date + TimeDelta::nanoseconds(missing)).with_timezone(&Local)
}

/// What the model may write for a date: a day, which as an end counts whole, `YYYY-MM-DDTHH:MM[:SS]` or
/// `YYYY-MM-DD HH:MM` in the user's time, or a time to the second with its zone.
fn moment<Tz: TimeZone>(zone: &Tz, text: &str, is_end: bool) -> Option<DateTime<Utc>> {
    let mut rest = text;
    let is_mark = |c: char| matches!(c, '-' | '/' | '.');
    let year = number(&mut rest, 4..=4)?;
    rest = rest.strip_prefix(is_mark)?;
    let month = number(&mut rest, 1..=2)?;
    rest = rest.strip_prefix(is_mark)?;
    let day = number(&mut rest, 1..=2).filter(|day| (1..=31).contains(day))?;
    // The 31st of a shorter month is a day of the next one: models end every month with it.
    let date = NaiveDate::from_ymd_opt(i32::try_from(year).ok()?, month, 1)?.checked_add_days(Days::new(u64::from(day) - 1))?;
    if rest.is_empty() {
        return Some(if is_end { day_start(date.succ_opt()?, zone) - TimeDelta::milliseconds(1) } else { day_start(date, zone) });
    }
    let after_t = rest.strip_prefix('T');
    rest = match after_t {
        Some(time) => time,
        None => rest.strip_prefix(char::is_whitespace)?.trim_start(),
    };
    let hour = number(&mut rest, 1..=2).filter(|hour| *hour <= 24)?;
    rest = rest.strip_prefix(':')?;
    let minute = number(&mut rest, 1..=2).filter(|minute| *minute < 60)?;
    let mut second = None;
    if let Some(seconds) = rest.strip_prefix(':').filter(|_| after_t.is_some()) {
        rest = seconds;
        second = Some(number(&mut rest, 1..=2).filter(|second| *second < 60)?);
    }
    let seconds = i64::from(hour * 3_600 + minute * 60 + second.unwrap_or(0));
    let time = date.and_hms_opt(0, 0, 0)?.checked_add_signed(TimeDelta::seconds(seconds))?;
    if rest.is_empty() {
        return in_zone(zone, time);
    }
    second?;
    let mut fraction = TimeDelta::zero();
    if let Some(digits) = rest.strip_prefix('.') {
        let count = digits.bytes().take_while(u8::is_ascii_digit).count();
        let thousandths: i64 = format!("{:0<3}", &digits[..count]).get(..3)?.parse().ok()?;
        fraction = TimeDelta::milliseconds(thousandths);
        rest = digits.get(count..).filter(|_| count > 0)?;
    }
    Some((time.checked_sub_offset(utc_offset(rest)?)? + fraction).and_utc())
}

/// `Z`, `+02:00`, `+0200` or `+2`. What follows is only a name for it: `+01:00[Europe/Berlin]`.
fn utc_offset(text: &str) -> Option<FixedOffset> {
    if text.starts_with(['Z', 'z']) {
        return FixedOffset::east_opt(0);
    }
    let sign = if text.starts_with('-') { -1 } else { 1 };
    let mut rest = text.strip_prefix(['+', '-'])?;
    let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
    let mut hours = number(&mut rest, 1..=4)?;
    let mut minutes = 0;
    if digits > 2 {
        (hours, minutes) = (hours / 100, hours % 100);
    } else if let Some(after) = rest.strip_prefix(':') {
        rest = after;
        minutes = number(&mut rest, 2..=2)?;
    }
    let is_time = hours < 24 && minutes < 60;
    FixedOffset::east_opt(sign * i32::try_from(hours * 3_600 + minutes * 60).ok()?).filter(|_| is_time)
}

/// Takes the digits at the start of `rest`, as many as `count` allows.
fn number(rest: &mut &str, count: std::ops::RangeInclusive<usize>) -> Option<u32> {
    let (digits, after) = rest.split_at(rest.bytes().take_while(u8::is_ascii_digit).count());
    *rest = after;
    digits.parse().ok().filter(|_| count.contains(&digits.len()))
}

/// The hour that repeats when summer time ends is read as its second pass, as in the names of the notes. A time that the
/// clock skips in spring counts on from the hour before it.
fn in_zone<Tz: TimeZone>(zone: &Tz, time: NaiveDateTime) -> Option<DateTime<Utc>> {
    match zone.from_local_datetime(&time) {
        LocalResult::Single(date) => Some(date.to_utc()),
        LocalResult::Ambiguous(one, other) => Some(one.to_utc().max(other.to_utc())),
        LocalResult::None => {
            let before = zone.offset_from_local_datetime(&time.checked_sub_days(Days::new(1))?).earliest()?;
            Some(time.checked_sub_offset(before.fix())?.and_utc())
        }
    }
}

// MARK: - Tools

/// The names, the texts and the order do not change with the question: the provider keeps them between requests.
fn tools() -> Vec<ToolText> {
    let tool = |name, description, properties: &str, required: &str| ToolText {
        name,
        description,
        parameters: format!(r#"{{"type":"object","properties":{{{properties}}},"required":[{required}]}}"#),
    };
    let with_id = format!(r#""id":{{"type":"string"}},{PAGED}"#);
    let search = format!(
        r#""query":{{"type":"string"}},"since":{{"type":"string","description":"YYYY-MM-DD or ISO date-time, local time; inclusive"}},"until":{{"type":"string","description":"YYYY-MM-DD (whole day included) or ISO date-time"}},{PAGED}"#
    );
    vec![
        tool(
            "previous_note",
            "Read the note recorded immediately before the current one, with all labeled text variants. Use first when the user says «предыдущая запись», «до этого», «как я сказал». Does not skip silent notes. Page with offset (characters).",
            PAGED, "",
        ),
        tool(
            "notes_today",
            "List notes captured today (covering at least the last hour around midnight) before this question, newest first, excluding the current note. Previews only: read the ones you need with read_note. Page with offset (notes).",
            PAGED, "",
        ),
        tool(
            "notes_last_hour",
            "List notes captured in the hour before this question, newest first, excluding the current note. Previews only: read the ones you need with read_note. Page with offset (notes).",
            PAGED, "",
        ),
        tool(
            "search_notes",
            "Search the user's whole note library (voice, text, imports) by words, optionally within dates; or list a period's notes by leaving query empty («что я записал вчера»). Use rare words: names, places, amounts, not whole questions; every word must occur in a note. Russian word endings are matched loosely. Returns IDs, dates and snippets; read evidence with read_note. Page with offset (hits).",
            &search, "",
        ),
        tool(
            "read_note",
            "Read one note in full by an ID from notes_today, notes_last_hour, search_notes or previous_note. All text variants have provenance labels; live/local/cloud can disagree. Page with offset (characters).",
            &with_id, r#""id""#,
        ),
        tool(
            "document_outline",
            "Read the personal document's headings and block IDs. Page with offset (headings).",
            PAGED, "",
        ),
        tool(
            "document_find",
            "Search the personal document for one or several topics in one call (names, places, amounts, literal phrases). Returns matching blocks with IDs and the heading path above each. Prefer this over guessing a section from the outline.",
            r#""queries":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":6}"#, r#""queries""#,
        ),
        tool(
            "document_section",
            "Read a section and its subsections using an exact heading ID from document_outline. Page with offset (blocks) and nextOffset.",
            &with_id, r#""id""#,
        ),
        tool(
            "document_blocks",
            "Read exact document block IDs returned by section/outline/find/open_items. No guessing IDs.",
            r#""ids":{"type":"array","items":{"type":"string"},"maxItems":20}"#, r#""ids""#,
        ),
        tool(
            "open_items",
            "List the open matters of the personal document: every paragraph the secretary marked **[D12]**, in document order. Each item has the number, the block ID, the headings above it and the start of the paragraph; read whole paragraphs with document_blocks. The list is complete but only as fresh as the secretary's last pass: what happened since is in the notes. Use for «что мне делать», «что осталось», «что горит». Page with offset (items).",
            PAGED, "",
        ),
        tool(
            "secretary_questions",
            "List the open questions the secretary is waiting for the user to answer (numbers Q…, text, answer options). Use when the user asks what the secretary asked or what is waiting for an answer. Page with offset (questions).",
            PAGED, "",
        ),
    ]
}

#[cfg(test)]
mod tests;
