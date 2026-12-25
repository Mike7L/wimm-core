//! The operations of the document's window: the document, its comments, and what is new in both. They work on files that
//! the caller names, not on the library, and in private mode too, as the window does: whoever sends the text to a
//! model asks about private mode first.

use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, Local};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::comment_place::{place, ranges, Anchor};
use crate::comment_store::{self, New};
use crate::comments::Thread;
use crate::document_blocks::Document;
use crate::document_changes::{changes, copies, open, passes, places, Asked, Question};
use crate::document_write::{self, read, Refusal};
use crate::family::{fields, Fault};
use crate::letters::without_bom;

/// `{"file":"/…/me.md"}`, or `{"text":"…"}` for a text that the caller holds.
#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Source {
    File(PathBuf),
    Text(String),
}

impl Source {
    fn text(self) -> Result<String, String> {
        match self {
            Source::File(file) => read(&file),
            Source::Text(text) => Ok(without_bom(&text).into()),
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Blocks {
    document: Source,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Of {
    document: PathBuf,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Comments {
    file: PathBuf,
    doc: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Append {
    file: PathBuf,
    doc: String,
    record: New,
    now: i64,
    utc_offset: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Place {
    document: Source,
    threads: Vec<Thread>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ranges {
    text: String,
    anchors: Vec<Anchor>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Select {
    text: String,
    start: usize,
    length: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Changes {
    document: Source,
    earlier: Source,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Questions {
    document: Source,
    queue: Source,
    /// Answered ones that the window still shows.
    #[serde(default)]
    answered: Vec<Asked>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Passes {
    journal: Source,
    limit: usize,
}

/// Only a file of comments is added to, whatever path a caller has.
fn is_of_comments(file: &Path) -> bool {
    let name = file.file_name().unwrap_or_default().to_string_lossy();
    file.is_absolute() && (name == "threads.jsonl" || name.ends_with(".threads.jsonl"))
}

/// What could not be done is `{"refused":…}` in words. A write of the document answers with a word that programs know,
/// `changed_on_disk`, `block_not_found` or `io_error`, and has the words in `reason`.
///
/// iCloud and editors change the same files, and only Swift can ask them to wait. It holds an `NSFileCoordinator` access
/// around the whole call, and gives the path that the coordinator handed it:
/// - `document_save`, `document_replace_block`: `coordinate(writingItemAt: document, options: .forReplacing)`;
/// - `comments_append`: `coordinate(writingItemAt: file, options: [])` on the file that `comments_file` named;
/// - `comments_list`: `coordinate(readingItemAt: file, options: [])`, unless there is no file yet.
///
/// A coordinator that never ran its block (an agent in a sandbox cannot reach the service) is no reason to lose a comment:
/// the two operations on comments are then called without it. A write of the document is not.
pub(crate) fn answer(op: &str, request: Map<String, Value>) -> Result<Value, Fault> {
    let answer = match op {
        "document_blocks" => {
            let q: Blocks = fields(request)?;
            q.document.text().map(|text| Document::new(&text).view())
        }
        "document_save" => written(document_write::save(&fields(request)?)),
        "document_replace_block" => written(document_write::replace_block(&fields(request)?)),
        "comments_file" => {
            let q: Of = fields(request)?;
            let found = comment_store::location(&q.document).ok_or(Fault::Invalid)?;
            Ok(json!({"file":found.file, "doc":found.doc}))
        }
        "comments_list" => {
            let q: Comments = fields(request)?;
            comment_store::list(&q.file, &q.doc).map(|found| json!({"threads":found.threads, "skipped":found.broken, "modified":found.modified}))
        }
        "comments_append" => {
            let q: Append = fields(request)?;
            let zone = FixedOffset::east_opt(q.utc_offset).ok_or(Fault::Invalid)?;
            let now = DateTime::from_timestamp_millis(q.now).ok_or(Fault::Invalid)?.with_timezone(&zone);
            if !is_of_comments(&q.file) || !q.record.is_complete() {
                return Err(Fault::Invalid);
            }
            comment_store::append(&q.file, &q.doc, q.record, now).map(|record| json!({"record":record}))
        }
        "comments_place" => {
            let q: Place = fields(request)?;
            q.document.text().map(|text| {
                let placed = q.threads.iter().zip(place(&Document::new(&text), &q.threads));
                let blocks: Map<String, Value> = placed.filter_map(|(thread, block)| Some((thread.root.id.clone(), block?.into()))).collect();
                json!({"blocks":blocks})
            })
        }
        "comments_ranges" => {
            let q: Ranges = fields(request)?;
            Ok(json!({"ranges":ranges(&q.text, &q.anchors)}))
        }
        "comments_anchor" => {
            let q: Select = fields(request)?;
            let end = q.start.checked_add(q.length).ok_or(Fault::Invalid)?;
            Ok(json!({"anchor":Anchor::on(&q.text, q.start..end).ok_or(Fault::Invalid)?}))
        }
        "document_changes" => {
            let q: Changes = fields(request)?;
            q.earlier.text().and_then(|earlier| Ok(json!(changes(&earlier, &Document::new(&q.document.text()?)))))
        }
        "document_questions" => {
            let q: Questions = fields(request)?;
            q.queue.text().and_then(|queue| {
                let (questions, text) = (open(&queue), q.document.text()?);
                let asked = questions.iter().map(Question::asked).chain(q.answered.iter().map(Asked::asked));
                Ok(json!({"blocks":places(&Document::new(&text), asked), "questions":questions}))
            })
        }
        "document_passes" => {
            let q: Passes = fields(request)?;
            q.journal.text().map(|journal| json!({"passes":passes(&journal, q.limit)}))
        }
        "document_copies" => {
            let q: Of = fields(request)?;
            // Only the Mac has them, and a time zone's rules with them.
            Ok(json!({"copies":copies(&q.document, &Local)}))
        }
        _ => return Err(Fault::UnknownOp),
    };
    Ok(answer.unwrap_or_else(|reason| json!({"refused":reason})))
}

fn written(done: Result<String, Refusal>) -> Result<Value, String> {
    Ok(match done {
        Ok(sha256) => json!({"sha256":sha256}),
        Err(refusal) => json!({"refused":refusal.code(), "reason":refusal.reason()}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document_blocks::sha256;

    fn ask(op: &str, request: Value) -> Value {
        answer(op, request.as_object().unwrap().clone()).unwrap()
    }

    #[test]
    fn the_window_reads_comments_on_and_writes_a_document() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join("secretary")).unwrap();
        let file = dir.path().join("me.md");
        std::fs::write(&file, "# Дневник\n\nПётр работал в кафе 😀 у моря. [S1]\n\n[S1]: a.json\n").unwrap();
        let view = ask("document_blocks", json!({"document":{"file":file}}));
        assert_eq!(view["blocks"][1], json!({"id":1, "kind":"body", "start":11, "length":35, "under":0, "shown":"Пётр работал в кафе 😀 у моря.", "sources":[["S1", "a.json"]]}));

        let place = ask("comments_file", json!({"document":file}));
        assert_eq!(place, json!({"file":dir.path().join("secretary/threads.jsonl"), "doc":"me.md"}));
        let anchor = ask("comments_anchor", json!({"text":view["blocks"][1]["shown"], "start":13, "length":9}))["anchor"].clone();
        assert_eq!(anchor, json!({"quote":"в кафе 😀", "prefix":"Пётр работал ", "suffix":" у моря."}));
        assert_eq!(ask("comments_ranges", json!({"text":"Он в кафе 😀", "anchors":[anchor]})), json!({"ranges":[[3, 9]]}));

        let mut request = place.clone();
        request["now"] = json!(1_798_200_000_999_i64);
        request["utc_offset"] = json!(3600);
        request["record"] = json!({"kind":"comment", "author":"owner", "text":"В каком?", "quote":"в кафе 😀", "prefix":"Пётр работал ", "suffix":" у моря."});
        let record = ask("comments_append", request.clone())["record"].clone();
        assert_eq!((&record["at"], &record["doc"]), (&json!("2026-12-25T13:00:00+01:00"), &json!("me.md")));
        let listed = ask("comments_list", place);
        assert_eq!((&listed["threads"], &listed["skipped"]), (&json!([{"root":record, "replies":[], "status":"open"}]), &json!(0)));
        let id = record["id"].as_str().unwrap();
        assert_eq!(ask("comments_place", json!({"document":{"file":file}, "threads":listed["threads"]})), json!({"blocks":{id:1}}));
        // Never into the document itself, and no reply to nothing.
        for (field, value) in [("file", json!(file)), ("record", json!({"kind":"reply", "author":"owner", "text":"Да"}))] {
            let mut wrong = request.clone();
            wrong[field] = value;
            assert!(answer("comments_append", wrong.as_object().unwrap().clone()).is_err());
        }

        let old = "Пётр работал в кафе 😀 у моря. [S1]";
        let edit = json!({"file":file, "block":1, "text":"Пётр уехал.", "expected_sha256":view["sha256"], "expected_block_sha256":sha256(old)});
        let written = ask("document_replace_block", edit.clone());
        assert_eq!(written, json!({"sha256":sha256("# Дневник\n\nПётр уехал.\n\n[S1]: a.json\n")}));
        assert_eq!(ask("document_replace_block", edit)["refused"], "changed_on_disk");
        assert_eq!(ask("document_save", json!({"file":file, "text":"Всё", "expected_sha256":written["sha256"]})), json!({"sha256":sha256("Всё")}));
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "Всё");
    }

    #[test]
    fn a_file_that_cannot_be_read_is_refused_and_never_empty() {
        let dir = tempfile::tempdir().unwrap();
        let (text, missing) = (json!({"text":"Дом"}), json!({"file":dir.path().join("me.md")}));
        assert!(ask("document_blocks", json!({"document":missing}))["refused"].is_string());
        assert!(ask("document_changes", json!({"document":text, "earlier":missing}))["refused"].is_string());
        assert!(ask("document_questions", json!({"document":text, "queue":missing}))["refused"].is_string());
        assert!(ask("document_passes", json!({"journal":missing, "limit":3}))["refused"].is_string());
        assert_eq!(ask("document_changes", json!({"document":text, "earlier":text})), json!({"changes":[], "removals":[]}));
        let queue = json!({"text":"## Открытые вопросы\n- Q2. Да?\n"});
        let answered = json!([{"number":1, "sources":["S1"]}]);
        let found = ask("document_questions", json!({"document":{"text":"Дом [S1]\n\n[S1]: a\n"}, "queue":queue, "answered":answered}));
        assert_eq!(found, json!({"questions":[{"number":2, "text":"Да?", "sources":[]}], "blocks":{"1":0}}));
        assert_eq!(answer("document_blocks", Map::new()), Err(Fault::Invalid));
        assert_eq!(answer("document_sing", Map::new()), Err(Fault::UnknownOp));
    }
}
