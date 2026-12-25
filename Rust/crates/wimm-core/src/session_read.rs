//! Reads inside a secretary's session: a page of the document, and one more note in full or a known one again.
//!
//! The session itself is the caller's: it says which blocks and sources it has and what still fits, and
//! keeps what it gets here. Nothing is written. Swift's answers, recorded before this replaced
//! `SecretaryPacket.addressedRead`, are in `tests/swift_read.json`.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::document::{context_ids, sorted, Snapshot};
use crate::evidence::Source;
use crate::letters::{nfc, swift_trim};
use crate::library::{files_with_media, load_note, stable_id, Note, NoteKind, SnapshotError};
use crate::marks::Marks;
use crate::packet;
use crate::prepare::{attachment, bytes, is_removed, is_same_folder, text, whole_text, Candidate, Refusal, Row};
use crate::receipts::{digest, ReadReceipt};
use crate::registry::{self, place, spelled, Registry};
use crate::retranscription::Queue;
use crate::store::sidecar_path;
use crate::waiting::is_derived_audio;
use crate::workspace::Workspace;
use crate::Store;

/// Of an outline, at a time.
const HEADINGS: usize = 40;
pub(crate) const CHANGED: &str = "Prepared workspace/policy changed; prepare a new packet. No edits applied.";

/// What every read is told of its session.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Session {
    pub(crate) document: PathBuf,
    /// SHA-256 of the files the session was made from.
    pub(crate) document_sha256: String,
    pub(crate) registry_sha256: String,
    /// The notes it has, by source.
    pub(crate) sources: Vec<String>,
}

// MARK: - The document

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DocumentRead {
    pub(crate) session: Session,
    pub(crate) operation: Operation,
    pub(crate) query: String,
    /// Headings of an outline, blocks of a section.
    pub(crate) offset: usize,
    /// Of a section: its heading and the last blocks that fit.
    pub(crate) tail: bool,
    /// The blocks the session has. They are shown again and cost nothing.
    pub(crate) supplied: HashSet<String>,
    /// Bytes of blocks in one answer.
    pub(crate) limit: usize,
    /// Bytes of new blocks the session may still get.
    pub(crate) budget: usize,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Operation {
    Outline,
    Section,
    Find,
}

#[derive(Debug, Serialize)]
pub struct DocumentAnswer {
    /// JSON text for the reader.
    pub reply: String,
    /// The blocks that are new to the session, as its packet lists them.
    pub added: Value,
    pub added_bytes: usize,
}

pub fn document(asked: &DocumentRead) -> Result<DocumentAnswer, String> {
    let session = &asked.session;
    let is_outline = asked.operation == Operation::Outline;
    if !(is_query(&asked.query) || is_outline && is_short(&asked.query))
        || asked.tail && (asked.operation != Operation::Section || asked.offset > 0)
    {
        return Err(INVALID.into());
    }
    let bytes = unchanged(&session.document, &session.document_sha256)?;
    let text = String::from_utf8_lossy(&bytes);
    let document = Snapshot::new(&text);
    let mut page = Page { document: &document, asked, shown: Vec::new(), added: Vec::new(), shown_bytes: 0, added_bytes: 0 };
    let mut result = match asked.operation {
        Operation::Outline => outline(&document, asked.offset),
        Operation::Section => page.section(),
        Operation::Find => page.find(),
    };
    result["operation"] = json!(asked.operation);
    // The end of a section is taken from its last block up.
    page.shown.sort_unstable();
    page.added.sort_unstable();
    Ok(DocumentAnswer {
        reply: reply(session, "cli", &asked.query, result, packet::blocks(&document, &page.shown)),
        added: packet::blocks(&document, &page.added),
        added_bytes: page.added_bytes,
    })
}

fn outline(document: &Snapshot, offset: usize) -> Value {
    let headings = document.headings(usize::MAX);
    let start = offset.min(headings.len());
    let end = (start + HEADINGS).min(headings.len());
    let shown: Vec<Value> = headings[start..end].iter().map(|index| title(document, *index)).collect();
    let mut result = json!({"status":"found", "headings":shown, "total":headings.len()});
    if end < headings.len() {
        result["next_offset"] = json!(end);
    }
    result
}

fn title(document: &Snapshot, index: usize) -> Value {
    json!({"id":document.all[index].id, "title":document.parsed[index].as_ref().map(|heading| &heading.line)})
}

/// The blocks of one answer.
struct Page<'a> {
    document: &'a Snapshot,
    asked: &'a DocumentRead,
    shown: Vec<usize>,
    added: Vec<usize>,
    shown_bytes: usize,
    added_bytes: usize,
}

impl Page<'_> {
    /// Whether the block fits. One that does is on the page.
    fn take(&mut self, index: usize) -> bool {
        let block = &self.document.all[index];
        let is_new = !self.asked.supplied.contains(&block.id);
        let cost = if is_new { block.text.len() } else { 0 };
        if self.added_bytes + cost > self.asked.budget || self.shown_bytes + block.text.len() > self.asked.limit {
            return false;
        }
        self.shown.push(index);
        self.shown_bytes += block.text.len();
        if is_new {
            self.added.push(index);
            self.added_bytes += cost;
        }
        true
    }

    fn section(&mut self) -> Value {
        let document = self.document;
        let found = document.named(&self.asked.query);
        let [start] = found[..] else {
            let matches: Vec<Value> = found.iter().map(|index| title(document, *index)).collect();
            let status = if found.is_empty() { "not_found" } else { "ambiguous" };
            return json!({"status":status, "scope":"complete_document_headings", "matches":matches});
        };
        let section = document.section_indices(start);
        let size = |at: usize| document.all[section[at]].text.len();
        let mut result = json!({"total_blocks":section.len()});
        if self.asked.tail {
            // A diary's section grows at its end.
            let mut first = section.len();
            if !section.is_empty() && self.take(section[0]) {
                while first > 1 && self.take(section[first - 1]) {
                    first -= 1;
                }
            }
            let skipped = section.len() - self.shown.len();
            if skipped > 0 {
                // Blocks 1..<tail_offset were left out; they can be read from offset 1.
                result["tail_offset"] = json!(first);
                result["skipped_blocks"] = json!(skipped);
                if self.shown.len() <= 1 {
                    result["next_block_bytes"] = json!(size(section.len() - 1));
                }
            }
        } else {
            let mut next = self.asked.offset.min(section.len());
            while next < section.len() && self.take(section[next]) {
                next += 1;
            }
            if next < section.len() {
                result["next_offset"] = json!(next);
                result["next_block_bytes"] = json!(size(next));
            }
        }
        let is_partial = result.get("next_offset").is_some() || result.get("skipped_blocks").is_some();
        result["status"] = json!(if is_partial { "partial" } else { "complete" });
        let mut shown = self.shown.clone();
        shown.sort_unstable();
        result["block_ids"] = shown.iter().map(|index| json!(document.all[*index].id)).collect();
        result
    }

    fn find(&mut self) -> Value {
        let query = &self.asked.query;
        let document = self.document;
        let found = document.search(std::slice::from_ref(query), self.asked.limit);
        let report = &found.reports[0];
        let mut result = json!({"status":report.status, "scope":"complete_document_text_excluding_definitions"});
        for index in &found.blocks {
            if !self.take(*index) {
                result["admission_budget_exhausted"] = json!(true);
            }
        }
        let is_known = |index: &&usize| found.blocks.binary_search(index).is_ok();
        let ids = |blocks: Vec<&usize>| -> Value { blocks.iter().map(|index| json!(document.all[**index].id)).collect() };
        let mut cited: Vec<String> = context_ids(query).into_iter().collect();
        cited.sort_unstable();
        let clauses = query.split(';').filter(|clause| !clause.is_empty()).map(|clause| {
            let exact = document.mentions(clause);
            json!({
                "query":swift_trim(clause),
                "status":if exact.is_empty() { "no_exact_document_mention" } else { "exact_document_mention" },
                "exactMatches":ids(exact.iter().collect()), "suppliedExactMatches":ids(exact.iter().filter(is_known).collect()),
            })
        });
        result["report"] = json!([{
            "request":query, "status":report.status, "matchedBlocks":ids(report.matched.iter().collect()),
            "suppliedBlocks":ids(report.matched.iter().filter(is_known).collect()),
            "omittedForBudget":ids(report.matched.iter().filter(|index| !is_known(index)).collect()),
            "referencedSources":cited, "unmatchedTerms":report.unmatched, "clauses":clauses.collect::<Value>(),
        }]);
        result
    }
}

// MARK: - A note

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SourceRead {
    pub(crate) session: Session,
    /// `S12`
    pub(crate) source: String,
    /// Bytes the session still has for this text. Below zero after a note that was too large for any packet.
    pub(crate) room: i64,
    /// What the session's receipt says of the note, to read it once more.
    pub(crate) again: Option<Known>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Known {
    pub(crate) file: PathBuf,
    pub(crate) sidecar: PathBuf,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SourceAnswer {
    Read { text: String, receipt: ReadReceipt },
    /// The note is not given; JSON text for the reader says why.
    Not(String),
}

pub fn source(store: &Store, asked: &SourceRead) -> Result<SourceAnswer, Refusal> {
    if !is_query(&asked.source) {
        return Err(INVALID.to_string().into());
    }
    let recordings = Workspace::of(&asked.session.document)?.root.join("recordings");
    if let Some(known) = &asked.again {
        return Ok(again(store, known, &recordings, asked.room)?);
    }
    admit(store, asked, &recordings).map(|given| {
        given.unwrap_or_else(|mut result| {
            result["operation"] = json!("source");
            SourceAnswer::Not(reply(&asked.session, "source", &asked.source, result, json!([])))
        })
    })
}

/// The note, or why the session does not get it.
fn admit(store: &Store, asked: &SourceRead, recordings: &Path) -> Result<Result<SourceAnswer, Value>, Refusal> {
    let id = &asked.source;
    if !id.strip_prefix('S').is_some_and(|number| !number.is_empty() && number.bytes().all(|digit| digit.is_ascii_digit())) {
        return Ok(Err(json!({"status":"invalid_source_id"})));
    }
    if asked.session.sources.contains(id) {
        return Ok(Err(json!({"status":"already_supplied", "source":id})));
    }
    let document = &asked.session.document;
    let registry = Registry::parse(&unchanged(&registry::path(document), &asked.session.registry_sha256)?)?;
    let row = registry.rows.iter().find(|row| text(row, "source_id") == Some(id));
    let folder = document.parent().unwrap_or(Path::new("/"));
    let Some((row, sidecar)) = row.and_then(|row| Some((row, place(folder, text(row, "path")?)?))) else {
        return Ok(Err(json!({"status":"not_found", "scope":"registry_snapshot"})));
    };
    if is_removed(row) {
        return Ok(Err(json!({"status":"unavailable", "reason":"Source requires reconciliation."})));
    }
    if !Path::new(&sidecar).parent().is_some_and(|folder| is_same_folder(folder, recordings)) {
        return Ok(Err(json!({"status":"outside_owned_library"})));
    }
    let Some(note) = named(store, row, folder, &sidecar)? else {
        return Ok(Err(json!({"status":"unavailable", "reason":"No owned note matches this source."})));
    };
    let Some((text, receipt)) = whole_text(&note, &Marks::read(store), &Queue::read(store)) else {
        return Ok(Err(json!({"status":"incomplete_coverage", "source":id})));
    };
    if text.len() as i64 > asked.room {
        return Ok(Err(json!({"status":"source_budget_exceeded", "source":id, "required_bytes":text.len()})));
    }
    Ok(Ok(SourceAnswer::Read { text, receipt }))
}

/// The library's note with this sidecar. Where the library shows several files as one note, the row's own file.
fn named(store: &Store, row: &Row, folder: &Path, sidecar: &str) -> Result<Option<Note>, Refusal> {
    let files = files_with_media(store).map_err(|error| match error {
        SnapshotError::Missing => Refusal::LibraryMissing,
        SnapshotError::Unreadable => Refusal::LibraryUnreadable,
    })?;
    let name = Path::new(sidecar).file_name().unwrap_or_default().to_string_lossy();
    let listed = files
        .into_iter()
        // By name first: following the links of every file in the library takes time.
        .filter(|(path, _)| sidecar_path(path).file_name().is_some_and(|own| nfc(&own.to_string_lossy()) == name))
        .filter_map(|(path, file)| Candidate::of(path, Some(file)))
        .filter(|candidate| spelled(&candidate.sidecar) == sidecar && candidate.sidecar.is_file())
        .find(|candidate| candidate.note(store).is_some());
    let is_its_own = |candidate: &Candidate| text(row, "note_file").is_none_or(|file| nfc(file) == nfc(&candidate.name));
    let other = if listed.as_ref().is_some_and(is_its_own) { None } else { attachment(store, row, folder, &HashSet::new()) };
    Ok(other.filter(|candidate| candidate.sidecar.is_file()).or(listed).and_then(|candidate| candidate.note(store)))
}

/// Reads the note of a receipt as it is now. Only its own files are read, not the library's list.
fn again(store: &Store, known: &Known, recordings: &Path, room: i64) -> Result<SourceAnswer, String> {
    let file = &known.file;
    let is_owned = |path: &str| Path::new(path).parent().is_some_and(|folder| is_same_folder(folder, recordings));
    let sidecar = spelled(&sidecar_path(file));
    // A link to a file elsewhere is no note of this library.
    let is_file = fs::symlink_metadata(file).is_ok_and(|file| file.is_file());
    if !is_file || !is_owned(&spelled(file)) || !is_owned(&sidecar) || sidecar != spelled(&known.sidecar) || is_derived_audio(file) {
        return Err("Refresh source is missing or outside its owned library.".into());
    }
    let is_canceled = Source::of_file(file, NoteKind::of(file)).is_canceled();
    let mut note = load_note(store, file).filter(|_| !is_canceled).ok_or("Cannot rebuild refresh source.")?;
    // By the library's own name for the file: the receipt may name it through a link to the folder.
    note.id = stable_id(store, &store.recordings_dir().join(file.file_name().unwrap_or_default()));
    let (text, receipt) = whole_text(&note, &Marks::read(store), &Queue::read(store))
        .ok_or("Refresh did not produce complete owned-source coverage.")?;
    if text.len() as i64 > room {
        return Err("Refreshed source exceeds the original packet budget; prepare a new packet.".into());
    }
    Ok(SourceAnswer::Read { text, receipt })
}

// MARK: - Both

const INVALID: &str = "Invalid addressed read requests.";

fn is_query(query: &str) -> bool {
    !swift_trim(query).is_empty() && is_short(query)
}

/// At most 200 characters, as Swift counts them.
fn is_short(query: &str) -> bool {
    query.graphemes(true).nth(200).is_none()
}

/// The file, while it is still the one the session was made from.
fn unchanged(path: &Path, sha256: &str) -> Result<Vec<u8>, String> {
    let bytes = bytes(path)?;
    if digest(&bytes) == sha256 { Ok(bytes) } else { Err(CHANGED.into()) }
}

fn reply(session: &Session, id: &str, query: &str, mut result: Value, blocks: Value) -> String {
    result["id"] = json!(id);
    result["query"] = json!(query);
    sorted(&json!({
        "read_results":[result], "document_blocks":blocks, "admitted_source_ids":session.sources,
        "document_sha256":session.document_sha256,
    }))
}

#[cfg(test)]
mod tests {
    use serde_json::json;
    use std::fs;

    use super::*;

    #[test]
    fn a_session_reads_only_the_files_it_was_made_from() {
        let dir = tempfile::tempdir().unwrap();
        for folder in ["recordings", "secretary", "docs"] {
            fs::create_dir(dir.path().join(folder)).unwrap();
        }
        for (name, content) in [("a.md", "Маяк покрасили."), ("b.txt", "Смета маяка."), ("b.pdf", "not a real one"),
            ("a.meta.json", r#"{"recordingId":"a"}"#), ("b.meta.json", r#"{"recordingId":"b"}"#)] {
            fs::write(dir.path().join("recordings").join(name), content).unwrap();
        }
        let store = Store::at(dir.path());
        let (file, registry) = (dir.path().join("docs/me.md"), dir.path().join("docs/me.sources.json"));
        let row = r#"{"sources":[{"source_id":"S1","status":"pending","path":"../recordings/a.meta.json","note_file":"a.md"},
            {"source_id":"S2","status":"pending","path":"../recordings/b.meta.json","note_file":"b.txt"}]}"#;
        fs::write(&file, "# Документ\n\n## Маяк\n\nСтоит.\n").unwrap();
        fs::write(&registry, row).unwrap();
        let sha256 = |path| crate::receipts::digest(&fs::read(path).unwrap());
        let session = json!({"document":file, "document_sha256":sha256(&file), "registry_sha256":sha256(&registry), "sources":[]});
        let section = || {
            document(&serde_json::from_value(json!({"session":session, "operation":"section", "query":"Маяк", "offset":0, "tail":false,
                "supplied":["b1"], "limit":8000, "budget":96_000})).unwrap())
        };
        let note = |id: &str, room: i64| {
            let asked = json!({"session":session, "source":id, "room":room, "again":null});
            source(&store, &serde_json::from_value(asked).unwrap()).map(|answer| json!(answer))
        };
        let read = section().unwrap();
        assert_eq!((read.added, read.added_bytes), (json!([{"id":"b2", "section":"## Маяк", "text":"Стоит.\n"}]), 12));
        // The library shows the PDF with its text beside it as one note. The row is about the text.
        for (id, name, words) in [("S1", "a.md", "Маяк покрасили."), ("S2", "b.txt", "Смета маяка.")] {
            let given = note(id, 64_000).unwrap()["read"].take();
            assert!(given["receipt"]["file"].as_str().unwrap().ends_with(name) && given["text"].as_str().unwrap().ends_with(words), "{given}");
        }
        assert!(note("S1", -1).unwrap()["not"].as_str().unwrap().contains("source_budget_exceeded"));
        fs::write(&file, "# Другой\n").unwrap();
        fs::write(&registry, row.replace("pending", "applied")).unwrap();
        assert!(section().unwrap_err().contains("prepare a new packet"));
        assert!(matches!(note("S1", 64_000), Err(Refusal::Because(reason)) if reason.contains("prepare a new packet")));
    }
}
