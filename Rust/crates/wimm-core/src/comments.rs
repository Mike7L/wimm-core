//! The comments on a document: `secretary/threads.jsonl`, one record a line, only added to. `comment_store.rs` writes
//! it, and so do agents.
#[cfg(target_os = "macos")]
use std::collections::HashSet;
use std::ops::Deref;

use serde::{Deserialize, Serialize};

use crate::letters::nfc;

/// The fields stand in the order of the alphabet, as every writer of the file puts them.
#[derive(Clone, Deserialize, Serialize)]
pub(crate) struct Record {
    pub(crate) at: String,
    pub(crate) author: String,
    /// The document's path in the workspace.
    pub(crate) doc: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) heading: Option<String>,
    pub(crate) id: String,
    /// What the reaction asks for.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) intent: Option<String>,
    pub(crate) kind: Kind,
    /// What stood before and after the marked words.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) prefix: Option<String>,
    /// The marked words.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) quote: Option<String>,
    /// An emoji.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reaction: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reply_to: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) section: Option<String>,
    /// As written: a word that is no status changes nothing.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) status: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) suffix: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) text: Option<String>,
    /// Where a text came from that nobody typed: `voice:…#t=12.0-19.5`, `note:…`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) via: Option<String>,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Kind {
    Comment,
    Reaction,
    Reply,
    Status,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Status {
    Open,
    Answered,
    Applied,
    Resolved,
    Dropped,
}

impl Status {
    const ALL: [Status; 5] = [Status::Open, Status::Answered, Status::Applied, Status::Resolved, Status::Dropped];

    pub(crate) fn word(self) -> &'static str {
        match self {
            Status::Open => "open",
            Status::Answered => "answered",
            Status::Applied => "applied",
            Status::Resolved => "resolved",
            Status::Dropped => "dropped",
        }
    }

    fn of(word: &str) -> Option<Status> {
        Status::ALL.into_iter().find(|status| status.word() == word)
    }
}

/// A comment with what was said to it.
#[derive(Deserialize, Serialize)]
pub(crate) struct Thread {
    pub(crate) root: Record,
    pub(crate) replies: Vec<Record>,
    pub(crate) status: Status,
}

impl Thread {
    pub(crate) fn is_open(&self) -> bool {
        self.status == Status::Open
    }
}

impl Deref for Thread {
    type Target = Record;

    fn deref(&self) -> &Record {
        &self.root
    }
}

fn lines(file: &[u8]) -> impl Iterator<Item = &[u8]> {
    let file = file.strip_prefix("\u{FEFF}".as_bytes()).unwrap_or(file);
    file.split(|byte| *byte == b'\n').filter(|line| !line.iter().all(|byte| matches!(byte, b' ' | b'\r')))
}

/// A line that is no record is passed over.
fn records(file: &[u8]) -> impl Iterator<Item = Record> + '_ {
    lines(file).filter_map(|line| serde_json::from_slice(line).ok())
}

/// How many lines are passed over: one that an agent broke may hold somebody's words.
pub(crate) fn broken(file: &[u8]) -> usize {
    lines(file).count() - records(file).count()
}

/// Whether a comment on the document waits for an answer.
pub(crate) fn has_open(file: &[u8], document: &str) -> bool {
    threads(file, document).iter().any(Thread::is_open)
}

/// The comments on the document, oldest first.
pub(crate) fn threads(file: &[u8], document: &str) -> Vec<Thread> {
    let (mut threads, document) = (Vec::<Thread>::new(), nfc(document));
    for record in records(file).filter(|record| nfc(&record.doc) == document) {
        let status = record.status.as_deref().and_then(Status::of);
        if matches!(record.kind, Kind::Comment | Kind::Reaction) {
            if threads.iter().all(|thread| thread.id != record.id) {
                threads.push(Thread { root: record, replies: Vec::new(), status: status.unwrap_or(Status::Open) });
            }
            continue;
        }
        let Some(thread) = threads.iter_mut().find(|thread| record.reply_to.as_ref() == Some(&thread.root.id)) else { continue };
        let is_reopened = record.kind == Kind::Reply && record.author == "owner" && thread.status == Status::Answered;
        thread.status = status.unwrap_or(if is_reopened { Status::Open } else { thread.status });
        if record.kind == Kind::Reply {
            thread.replies.push(record);
        }
    }
    threads
}

/// The comments to which these lines say something.
#[cfg(target_os = "macos")]
pub(crate) fn answered(lines: &[u8]) -> HashSet<String> {
    records(lines).filter(|record| matches!(record.kind, Kind::Reply | Kind::Status)).filter_map(|record| record.reply_to).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_comment_is_open_until_it_is_answered_and_again_after_the_owner_replies() {
        let line = |kind: &str, more: &str| format!("{{\"id\":\"c1\",\"kind\":\"{kind}\",\"doc\":\"docs/me.md\",\"author\":\"owner\",\"at\":\"x\"{more}}}\n");
        let is_open = |lines: &[String]| has_open(lines.concat().as_bytes(), "docs/me.md");
        let asked = line("comment", ",\"via\":null,\"text\":\"?\"");
        let answered = line("reply", ",\"reply_to\":\"c1\",\"status\":\"answered\"");
        assert!(!is_open(&[]) && !has_open(asked.as_bytes(), "docs/other.md"));
        assert!(has_open(asked.replace("me.md", "\u{439}.md").as_bytes(), "docs/\u{438}\u{306}.md"));
        assert!(is_open(&[asked.clone()]) && is_open(&["{\n".into(), "\r\n".into(), asked.clone()]));
        assert!(!is_open(&[asked.clone(), answered.clone()]));
        assert!(is_open(&[asked.clone(), answered.clone(), line("reply", ",\"reply_to\":\"c1\"")]));
        let of_secretary = line("reply", ",\"reply_to\":\"c1\"").replace("owner", "secretary");
        assert!(!is_open(&[asked.clone(), answered.clone(), of_secretary]));
        for status in ["applied", "resolved", "dropped"] {
            let settled = line("status", &format!(",\"reply_to\":\"c1\",\"status\":\"{status}\""));
            assert!(!is_open(&[asked.clone(), settled.clone(), line("reply", ",\"reply_to\":\"c1\"")]));
            // The same comment twice is one, and a status without its comment is nobody's.
            assert!(!is_open(&[asked.clone(), settled.clone(), asked.clone()]) && is_open(&[settled, asked.clone()]));
        }
        assert!(is_open(&[asked, line("status", ",\"reply_to\":\"c1\",\"status\":\"later\"")]));
    }
}
