//! Notes changed since a moment, page by page. Checked against the Swift server's frozen answers
//! in `tests/marks_parity.rs`.

use std::sync::Arc;

use chrono::{DateTime, Datelike, Local, SubsecRound};

use crate::evidence::iso;
use crate::fingerprint::ChangeKind;
use crate::library::Note;
use crate::marks::Marks;
use crate::recall::{entry, preview};
use crate::retranscription::Queue;

/// Where a page ended: the change time and id of its last note. Not an offset, so notes that
/// change while an agent pages through do not shift the pages under it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cursor {
    /// Microseconds since 1970, like `since`.
    updated: i64,
    id: String,
    /// The `since` of the walk, so that a page asked with the cursor alone keeps counting from it.
    since: Option<i64>,
}

impl Cursor {
    /// `<updated>.<since or ->.<id>`; Swift's first release wrote `<updated>.<id>`.
    pub fn parse(token: &str) -> Option<Cursor> {
        let (updated, rest) = token.split_once('.')?;
        let updated = updated.parse().ok()?;
        let since = |raw: &str| if raw == "-" { Some(None) } else { raw.parse().ok().map(Some) };
        let (since, id) = match rest.split_once('.') {
            Some((raw, id)) if !id.is_empty() => since(raw).map_or((None, rest), |since| (since, id)),
            _ => (None, rest),
        };
        (!id.is_empty()).then(|| Cursor { updated, id: id.to_string(), since })
    }

    pub fn token(&self) -> String {
        let since = self.since.map_or("-".to_string(), |since| since.to_string());
        format!("{}.{since}.{}", self.updated, self.id)
    }

    /// When the last note of the page changed. A year that four digits cannot hold is none.
    pub fn updated(&self) -> Option<DateTime<Local>> {
        let updated = DateTime::from_timestamp_micros(self.updated).filter(|date| (1..9999).contains(&date.year()));
        updated.map(|date| date.with_timezone(&Local))
    }

    pub fn since(&self) -> Option<DateTime<Local>> {
        self.since.and_then(DateTime::from_timestamp_micros).map(|date| date.with_timezone(&Local))
    }
}

fn micros(date: DateTime<Local>) -> i64 {
    let nanos = date.timestamp_subsec_nanos();
    date.timestamp() * 1_000_000 + i64::from((nanos + 500) / 1000)
}

#[derive(Debug, Default)]
pub struct Query {
    pub since: Option<DateTime<Local>>,
    pub after: Option<Cursor>,
    pub newest_first: bool,
    pub limit: usize,
    /// Leaves out marked notes whose text and analysis are as they were when marked.
    pub skip_unchanged_marked: bool,
    /// When not empty: a marked note counts only if one of these changed since `since`.
    pub marked_changes: Vec<ChangeKind>,
}

impl Query {
    fn includes(&self, note: &Note, marks: &Marks) -> bool {
        if self.since.is_some_and(|since| note.updated < since) {
            return false;
        }
        let Some(mark) = marks.of(note) else { return true };
        if self.skip_unchanged_marked && mark.changed(note).is_none() {
            return false;
        }
        match self.since {
            Some(since) if !self.marked_changes.is_empty() => {
                ChangeKind::since(note, since.to_utc()).iter().any(|kind| self.marked_changes.contains(kind))
            }
            _ => true,
        }
    }
}

pub struct Page {
    pub text: String,
    pub returned: usize,
    pub remaining: usize,
}

/// A page of changed notes, oldest change first unless `newest_first`. `as_of` is the moment
/// before the library was read, shown cut to the second: a change that lands during the read
/// belongs to the next pass. The list does not depend on the queue: an unreadable one costs one line.
pub fn render(
    notes: &[Arc<Note>], query: &Query, marks: &Marks, queue: &Result<Queue, String>, as_of: DateTime<Local>,
) -> Page {
    let mut all: Vec<(i64, &Arc<Note>)> = notes
        .iter()
        .filter(|note| query.includes(note, marks))
        .map(|note| (micros(note.updated), note))
        .collect();
    let total = all.len();
    if let Some(after) = &query.after {
        let end = (after.updated, after.id.as_str());
        all.retain(|(updated, note)| {
            let place = (*updated, note.id.as_str());
            if query.newest_first { place < end } else { place > end }
        });
    }
    all.sort_by(|a, b| (a.0, &a.1.id).cmp(&(b.0, &b.1.id)));
    if query.newest_first {
        all.reverse();
    }
    let page = &all[..all.len().min(query.limit)];
    let (returned, remaining) = (page.len(), all.len() - page.len());

    let since = query.since.map(micros);
    let next = match page.last() {
        Some((updated, note)) => Some(Cursor { updated: *updated, id: note.id.clone(), since }),
        None => query.after.clone().map(|after| Cursor { since, ..after }),
    };
    let mut out = format!(
        "total: {total}\nreturned: {returned}\nremaining: {remaining}\nas_of: {}\n",
        iso(as_of.trunc_subsecs(0))
    );
    if let Some(next) = next {
        out += &format!("next_cursor: {}\n", next.token());
    }
    if let Some(pass) = &marks.pass {
        out += &format!("{}\n", pass.line());
    }
    if let Err(error) = queue {
        out += &format!("retranscriptions: unknown ({error})\n");
    }
    if page.is_empty() {
        return Page { text: out + "\nNo changed notes.", returned, remaining };
    }
    let entries: Vec<String> = page
        .iter()
        .map(|(_, note)| {
            let kinds = query.since.map(|since| {
                let kinds: Vec<&str> =
                    ChangeKind::since(note, since.to_utc()).into_iter().map(ChangeKind::as_str).collect();
                format!("changes: {}", kinds.join(", "))
            });
            let mark = marks.of(note).map(|mark| mark.line(note));
            let request = queue.as_ref().ok().and_then(|queue| queue.line(note));
            let extra: Vec<String> = [kinds, mark, request].into_iter().flatten().collect();
            entry(note, true, &extra, &preview(note))
        })
        .collect();
    Page { text: format!("{out}\n{}", entries.join("\n\n")), returned, remaining }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn change_times_are_rounded_to_microseconds() {
        let time = |nanos| micros(DateTime::from_timestamp(17, nanos).unwrap().with_timezone(&Local));
        assert_eq!([time(1_499), time(1_500), time(999_999_999)], [17_000_001, 17_000_002, 18_000_000]);
    }

    #[test]
    fn a_cursor_survives_its_token() {
        for token in ["1796457600500000.-.0771EB26", "1796457600500000.1796457600000001.0771EB26"] {
            assert_eq!(Cursor::parse(token).unwrap().token(), token);
        }
        assert_eq!(Cursor::parse("17.0771EB26").unwrap().token(), "17.-.0771EB26");
        for token in ["", "17", "17.", "x.-.0771EB26", ".17.0771EB26"] {
            assert_eq!(Cursor::parse(token), None, "{token}");
        }
    }
}
