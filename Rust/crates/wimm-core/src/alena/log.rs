//! Her saved exchanges, `Conversation/vik/<UUID>.md`: one writer, and the readers of the panel's day and of her memory. A typed
//! line is no note, so without these files what the user told her is lost with the next question.

use std::path::PathBuf;
use std::{fs, io};

use chrono::{DateTime, Days, LocalResult, NaiveDate, TimeDelta, TimeZone, Utc};
use uuid::Uuid;

use crate::identity::iso8601;
use crate::sidecar::write_atomically;
use crate::Store;

#[cfg(test)]
mod tests;

/// The source of a question typed in the panel.
pub(crate) const TYPED: &str = "текст";
/// The source of a check-in in a work session: nobody asked, its request is only the silence label.
pub(crate) const CHECK_IN: &str = "работа вместе";

const NO_TYPED_NOTE: &str = "(нет: вопрос набран текстом)";
const NO_CHECK_IN_NOTE: &str = "(нет: Алёна заговорила сама после тишины)";
const ANSWER: &str = "\n\n**Алёна:** ";
const NOTE: &str = "\n\n## Текущая заметка";
const CONTEXT: &str = "\n\n## Прочитанный контекст\n";

/// How far back her memory reaches.
const MEMORY: TimeDelta = TimeDelta::hours(24);

pub(crate) struct Exchange {
    pub(crate) request: String,
    pub(crate) answer: String,
    /// The note the question was asked in.
    pub(crate) note: Option<String>,
    /// What was read, then what was done and searched: the audit relies on this order.
    pub(crate) context: String,
    /// The note's path in the library, `TYPED` or `CHECK_IN`.
    pub(crate) source: String,
}

impl Exchange {
    fn text(&self, now: DateTime<Utc>) -> String {
        let Exchange { request, answer, note, context, source } = self;
        let no_note = if source == CHECK_IN { NO_CHECK_IN_NOTE } else { NO_TYPED_NOTE };
        let (date, note) = (iso8601(now), note.as_deref().unwrap_or(no_note));
        format!("# Алёна\n{date}\nИсточник: {source}\n\n**Запрос:** {request}{ANSWER}{answer}{NOTE}\n\n{note}{CONTEXT}\n{context}\n")
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct Reply {
    pub(crate) file: PathBuf,
    pub(crate) date: DateTime<Utc>,
    pub(crate) request: String,
    pub(crate) answer: String,
    pub(crate) is_typed: bool,
    pub(crate) is_check_in: bool,
}

/// The parts of a saved exchange, as they stand in its text.
#[derive(PartialEq, Eq, Debug)]
pub(super) struct Parts<'a> {
    pub(super) date: DateTime<Utc>,
    pub(super) source: &'a str,
    pub(super) request: &'a str,
    pub(super) answer: &'a str,
    pub(super) note: &'a str,
    pub(super) context: &'a str,
}

impl<'a> Parts<'a> {
    /// `None` for a file of another shape.
    pub(super) fn of(text: &'a str) -> Option<Parts<'a>> {
        let mut lines = text.split('\n');
        if lines.next() != Some("# Алёна") {
            return None;
        }
        let date = DateTime::parse_from_rfc3339(lines.next()?).ok()?.with_timezone(&Utc);
        let source = lines.next().and_then(|line| line.strip_prefix("Источник: ")).unwrap_or_default();
        let (_, body) = text.split_once("\n**Запрос:** ")?;
        let mut said = body.find(ANSWER)?;
        let after = said + ANSWER.len();
        let mut end = body[after..].find(NOTE);
        // Only a typed request can hold a pasted exchange. Its own answer is then the last one before the line that every
        // typed exchange has in place of a note.
        if source == TYPED {
            end = body[after..].find(&format!("{NOTE}\n\n{NO_TYPED_NOTE}{CONTEXT}")).or(end);
            said = body[..end.map_or(body.len(), |end| after + end)].rfind(ANSWER)?;
        }
        let end = end.map_or(body.len(), |end| after + end);
        let rest = body[end..].strip_prefix(NOTE).unwrap_or_default();
        let (note, context) = rest.split_once(CONTEXT).unwrap_or((rest, ""));
        let note = note.strip_prefix("\n\n").unwrap_or(note);
        Some(Parts { date, source, request: &body[..said], answer: &body[said + ANSWER.len()..end], note, context })
    }
}

pub(super) fn folder(store: &Store) -> PathBuf {
    store.base_dir().join("Conversation/vik")
}

/// The files are never changed after this, so they need no lock.
pub(crate) fn save(store: &Store, exchange: &Exchange, now: DateTime<Utc>) -> io::Result<PathBuf> {
    let folder = folder(store);
    fs::create_dir_all(&folder)?;
    let file = folder.join(format!("{}.md", Uuid::new_v4().to_string().to_uppercase()));
    write_atomically(&file, exchange.text(now).as_bytes(), None)?;
    Ok(file)
}

/// The readable files, with their texts. A file last changed before `since` holds nothing later, so it is not opened.
pub(super) fn texts(store: &Store, since: Option<DateTime<Utc>>) -> impl Iterator<Item = (PathBuf, String)> {
    let is_wanted = move |entry: &fs::DirEntry| {
        let changed = || entry.metadata().and_then(|data| data.modified()).ok().map(DateTime::<Utc>::from);
        entry.path().extension().is_some_and(|ending| ending == "md") && since.is_none_or(|since| changed().is_some_and(|at| at >= since))
    };
    let entries = fs::read_dir(folder(store)).into_iter().flatten().flatten().filter(is_wanted);
    entries.filter_map(|entry| Some((entry.path(), fs::read_to_string(entry.path()).ok()?)))
}

/// The exchanges since that moment, in no order.
fn since(store: &Store, since: DateTime<Utc>) -> impl Iterator<Item = Reply> {
    let reply = move |(file, text): (PathBuf, String)| {
        let Parts { date, source, request, answer, .. } = Parts::of(&text).filter(|parts| parts.date >= since)?;
        let (is_typed, is_check_in) = (source == TYPED, source == CHECK_IN);
        Some(Reply { file, date, request: request.into(), answer: answer.into(), is_typed, is_check_in })
    };
    texts(store, Some(since)).filter_map(reply)
}

/// The day's exchanges, oldest first: what the panel shows.
pub(crate) fn replies(store: &Store, day: NaiveDate, zone: impl TimeZone) -> Vec<Reply> {
    let Some(next) = day.checked_add_days(Days::new(1)) else { return Vec::new() };
    let end = day_start(next, &zone);
    let mut replies: Vec<Reply> = since(store, day_start(day, &zone)).filter(|reply| reply.date < end).collect();
    replies.sort_by(|a, b| (a.date, &a.file).cmp(&(b.date, &b.file)));
    replies
}

/// The exchanges of the day before `now`, check-ins too, newest first.
pub(crate) fn past_day(store: &Store, now: DateTime<Utc>) -> Vec<Reply> {
    let mut replies: Vec<Reply> = since(store, now - MEMORY).filter(|reply| reply.date <= now).collect();
    replies.sort_by(|a, b| b.date.cmp(&a.date).then_with(|| a.file.cmp(&b.file)));
    replies
}

/// Her memory: the last exchanges of the day before `now`, newest first. Check-ins are left out before the limit, else a long
/// silence would push out what the user said.
pub(crate) fn recent(store: &Store, now: DateTime<Utc>, limit: usize) -> Vec<Reply> {
    past_day(store, now).into_iter().filter(|reply| !reply.is_check_in).take(limit).collect()
}

/// The first moment of a day. Where summer time starts at midnight, that is not 00:00.
pub(crate) fn day_start(day: NaiveDate, zone: &impl TimeZone) -> DateTime<Utc> {
    let midnight = day.and_time(chrono::NaiveTime::MIN);
    let first = (0..=48).find_map(|half_hours| match zone.from_local_datetime(&(midnight + TimeDelta::minutes(30 * half_hours))) {
        LocalResult::Single(date) => Some(date.to_utc()),
        LocalResult::Ambiguous(one, other) => Some(one.to_utc().min(other.to_utc())),
        LocalResult::None => None,
    });
    first.unwrap_or(midnight.and_utc())
}
