//! The comments on a document: `secretary/threads.jsonl`, one record a line, only added to. Swift's
//! `DocumentCommentStore` writes it, and so do agents.
use std::collections::HashMap;

use serde::Deserialize;

use crate::letters::nfc;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
struct Record {
    id: String,
    kind: Kind,
    /// The document's path in the workspace.
    doc: String,
    author: String,
    #[serde(rename = "at")]
    _at: String,
    reply_to: Option<String>,
    status: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Comment,
    Reaction,
    Reply,
    Status,
}

#[derive(Clone, Copy, PartialEq)]
enum Status {
    Open,
    Answered,
    Settled,
}

/// Whether a comment on the document waits for an answer. A line that is no record is passed over.
pub(crate) fn has_open(file: &[u8], document: &str) -> bool {
    let mut threads: HashMap<String, Status> = HashMap::new();
    let document = nfc(document);
    let records = file.split(|byte| *byte == b'\n').filter_map(|line| serde_json::from_slice::<Record>(line).ok());
    for record in records.filter(|record| nfc(&record.doc) == document) {
        let status = record.status.as_deref().and_then(|status| match status {
            "open" => Some(Status::Open),
            "answered" => Some(Status::Answered),
            "applied" | "resolved" | "dropped" => Some(Status::Settled),
            _ => None,
        });
        if matches!(record.kind, Kind::Comment | Kind::Reaction) {
            threads.entry(record.id).or_insert(status.unwrap_or(Status::Open));
            continue;
        }
        let Some(thread) = record.reply_to.and_then(|id| threads.get_mut(&id)) else { continue };
        let is_reopened = matches!(record.kind, Kind::Reply) && record.author == "owner" && *thread == Status::Answered;
        *thread = status.unwrap_or(if is_reopened { Status::Open } else { *thread });
    }
    threads.values().any(|status| *status == Status::Open)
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
