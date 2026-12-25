//! The file that holds the comments on a document. It is only added to: the user, the secretary and other agents write
//! into it, and a line that one of them broke stays as it is.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Component, Path, PathBuf};

use chrono::{DateTime, Datelike, FixedOffset};
use serde::Deserialize;
use uuid::Uuid;

use crate::comments::{broken, threads, Kind, Record, Status, Thread};
use crate::prepare::bytes_if_any;
use crate::session::{comments_file, name_in};
use crate::workspace::{stamp, Workspace};

pub(crate) struct Location {
    pub(crate) file: PathBuf,
    /// The document's name in its records.
    pub(crate) doc: String,
}

/// `secretary/threads.jsonl` of the workspace that the document is in, else `me.threads.jsonl` beside `me.md`. `None` for
/// a path that does not say by itself where the document is.
pub(crate) fn location(document: &Path) -> Option<Location> {
    if !document.is_absolute() || document.components().any(|part| part == Component::ParentDir) {
        return None;
    }
    // `docs//me.md` and `docs/./me.md` are `docs/me.md`: under another name its comments would not be found.
    let document = &document.components().collect::<PathBuf>();
    if let Ok(workspace) = Workspace::of(document) {
        return Some(Location { file: comments_file(&workspace), doc: name_in(&workspace, document) });
    }
    let name = |name: &std::ffi::OsStr| name.to_string_lossy().into_owned();
    let file = document.with_file_name(format!("{}.threads.jsonl", name(document.file_stem()?)));
    Some(Location { file, doc: name(document.file_name()?) })
}

pub(crate) struct Comments {
    pub(crate) threads: Vec<Thread>,
    /// Lines that are no records.
    pub(crate) broken: usize,
    /// Of the file as it was before it was read, in milliseconds, so that a later line is never missed.
    pub(crate) modified: Option<i64>,
}

/// None while there is no file. One that cannot be read is an error.
pub(crate) fn list(file: &Path, doc: &str) -> Result<Comments, String> {
    let modified = fs::metadata(file).and_then(|now| now.modified()).ok();
    let bytes = bytes_if_any(file)?;
    let modified = modified.map(|modified| DateTime::<chrono::Utc>::from(modified).timestamp_millis());
    Ok(Comments { threads: threads(&bytes, doc), broken: broken(&bytes), modified })
}

/// What the caller says of a new record. Its name and its time are given here.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct New {
    kind: Kind,
    author: String,
    text: Option<String>,
    section: Option<String>,
    heading: Option<String>,
    quote: Option<String>,
    prefix: Option<String>,
    suffix: Option<String>,
    reaction: Option<String>,
    intent: Option<String>,
    reply_to: Option<String>,
    status: Option<Status>,
    via: Option<String>,
}

impl New {
    /// A reply and a status say to what. Without it nobody would ever see them.
    pub(crate) fn is_complete(&self) -> bool {
        match self.kind {
            Kind::Comment | Kind::Reaction => self.reply_to.is_none(),
            Kind::Reply => self.reply_to.is_some(),
            Kind::Status => self.reply_to.is_some() && self.status.is_some(),
        }
    }
}

/// Adds one record as one line and returns it when it is on disk.
pub(crate) fn append(file: &Path, doc: &str, new: New, now: DateTime<FixedOffset>) -> Result<Record, String> {
    let failed = |error: io::Error| format!("The comment was not saved ({error}).");
    // The line stays for good, and nobody reads a year of five digits.
    let local = now.naive_utc().checked_add_offset(*now.offset());
    if !local.is_some_and(|local| (1..=9999).contains(&local.year())) {
        return Err("The comment was not saved (its time is not a date).".into());
    }
    fs::create_dir_all(file.parent().unwrap_or(Path::new("/"))).map_err(failed)?;
    // Whoever else adds a line meanwhile, this one goes after it.
    let mut file = File::options().read(true).append(true).create(true).open(file).map_err(failed)?;
    let mut held = Vec::new();
    file.read_to_end(&mut held).map_err(failed)?;

    let letter = match new.kind {
        Kind::Comment | Kind::Reaction => 'c',
        Kind::Reply => 'r',
        Kind::Status => 's',
    };
    let name = || format!("{letter}-{}-{}", now.format("%Y%m%d"), &Uuid::new_v4().simple().to_string()[..6]);
    // Of two comments with one name only the first is shown.
    let is_new = |name: &String| !held.windows(name.len()).any(|part| part == name.as_bytes());
    let id = std::iter::repeat_with(name).find(is_new).expect("a name that is not taken");
    let New { kind, author, text, section, heading, quote, prefix, suffix, reaction, intent, reply_to, status, via } = new;
    let status = status.map(|status| status.word().into());
    let (at, doc) = (stamp(now), doc.to_string());
    let record = Record { at, author, doc, heading, id, intent, kind, prefix, quote, reaction, reply_to, section, status, suffix, text, via };

    // A line that somebody did not end would swallow this one.
    let mut line = if held.last().is_none_or(|byte| *byte == b'\n') { Vec::new() } else { vec![b'\n'] };
    serde_json::to_writer(&mut line, &record).map_err(|error| failed(error.into()))?;
    line.push(b'\n');
    file.write_all(&line).and_then(|()| file.sync_all()).map_err(failed)?;
    Ok(record)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn add(file: &Path, new: Value) -> Record {
        let new: New = serde_json::from_value(new).unwrap();
        assert!(new.is_complete());
        append(file, "docs/me.md", new, DateTime::parse_from_rfc3339("2026-12-25T00:30:00.9+01:00").unwrap()).unwrap()
    }

    #[test]
    fn a_new_line_goes_after_what_is_there_and_changes_none_of_it() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("secretary/threads.jsonl");
        assert_eq!((list(&file, "docs/me.md").unwrap().threads.len(), file.exists()), (0, false));
        let root = add(&file, json!({"kind":"reaction", "author":"owner", "quote":"a/\"б\"", "prefix":"", "suffix":"\n", "reaction":"❓", "intent":"unclear"}));
        let first = fs::read_to_string(&file).unwrap();
        let id = &root.id;
        assert!(id.starts_with("c-20261225-") && id.len() == 17);
        assert_eq!(first, format!("{{\"at\":\"2026-12-25T00:30:00+01:00\",\"author\":\"owner\",\"doc\":\"docs/me.md\",\"id\":\"{id}\",\"intent\":\"unclear\",\
            \"kind\":\"reaction\",\"prefix\":\"\",\"quote\":\"a/\\\"б\\\"\",\"reaction\":\"❓\",\"suffix\":\"\\n\"}}\n"));

        let broken = format!("{first}{{not json");
        fs::write(&file, &broken).unwrap();
        let reply = add(&file, json!({"kind":"reply", "author":"secretary", "reply_to":id, "status":"applied", "text":"Да"}));
        let status = add(&file, json!({"kind":"status", "author":"owner", "reply_to":id, "status":"dropped"}));
        assert!(reply.id.starts_with("r-") && status.id.starts_with("s-"));
        let whole = fs::read_to_string(&file).unwrap();
        assert!(whole.starts_with(&format!("{broken}\n{{")) && whole.ends_with("}\n") && whole.lines().count() == 4);
        let found = list(&file, "docs/me.md").unwrap();
        assert_eq!((found.broken, found.threads.len(), found.threads[0].replies.len(), found.threads[0].status), (1, 1, 1, Status::Dropped));
        assert!(found.modified.is_some() && list(&file, "docs/other.md").unwrap().threads.is_empty());
    }

    #[test]
    fn a_file_that_cannot_be_read_is_an_error_and_not_written() {
        let dir = tempfile::tempdir().unwrap();
        assert!(list(dir.path(), "me.md").is_err());
        let new = serde_json::from_value(json!({"kind":"comment", "author":"owner"})).unwrap();
        assert!(append(dir.path(), "me.md", new, DateTime::default()).is_err());
    }

    #[test]
    fn comments_are_kept_in_the_workspace_or_beside_the_document() {
        let dir = tempfile::tempdir().unwrap();
        let at = |path: &str| location(&dir.path().join(path)).map(|found| (found.file.strip_prefix(dir.path()).unwrap().to_path_buf(), found.doc));
        assert_eq!(at("docs/me.x.md").unwrap(), ("docs/me.x.threads.jsonl".into(), "me.x.md".into()));
        fs::create_dir(dir.path().join("secretary")).unwrap();
        assert_eq!(at("docs/me.md").unwrap(), ("secretary/threads.jsonl".into(), "docs/me.md".into()));
        assert!(at("docs/../me.md").is_none() && location(Path::new("me.md")).is_none());
        // However the path is written, the comments are the same document's.
        for path in ["docs//me.md", "docs/./me.md", "./docs/me.md/"] {
            assert_eq!(at(path).unwrap(), ("secretary/threads.jsonl".into(), "docs/me.md".into()), "{path}");
        }
    }

    #[test]
    fn a_time_that_no_calendar_writes_is_refused_before_the_file_is_touched() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("threads.jsonl");
        let zone = FixedOffset::east_opt(3600).unwrap();
        for now in [DateTime::<chrono::Utc>::MAX_UTC, DateTime::<chrono::Utc>::MIN_UTC, DateTime::from_timestamp(253_402_300_799, 0).unwrap()] {
            let new = serde_json::from_value(json!({"kind":"comment", "author":"owner"})).unwrap();
            assert!(append(&file, "me.md", new, now.with_timezone(&zone)).is_err());
        }
        assert!(!file.exists());
    }

    #[test]
    fn many_writers_at_once_lose_no_line() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("threads.jsonl");
        fs::write(&file, "{somebody was cut off").unwrap();
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| (0..40).for_each(|n| drop(add(&file, json!({"kind":"comment", "author":"owner", "text":"ё".repeat(n * 300)})))));
            }
        });
        let found = list(&file, "docs/me.md").unwrap();
        assert_eq!((found.threads.len(), found.broken), (320, 1));
    }
}
