//! The log of a secretary's run: which version of a note `get_note` gave, how much of each text
//! was in the answer, and which pages of `changed_notes` and of the document's edits were read. Swift
//! reads the log before it marks a note as processed (`SecretaryReadReceipt`, `SecretaryCompletion`).
//! Checked against Swift's receipts in `tests/evidence_parity.rs` and `tests/marks_parity.rs`.

use std::fs::{self, File};
use std::io::{self, Write};
use std::path::Path;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::evidence::{is_shown, object, text, trimmed, Source};
use crate::runs::TranscriptKind;
use crate::fingerprint::Fingerprint;
use crate::library::{Note, NoteKind};
use crate::marking::lock;
use crate::store::{is_sidecar_name, sidecar_path};

/// How much of one text was in the answer.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Coverage {
    /// Its place among the note's texts.
    pub(crate) block: usize,
    pub(crate) label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) transcript_kind: Option<TranscriptKind>,
    /// `full`, `truncated`, `duplicate` (the same characters are printed above), `omitted` (only
    /// nearly the same), `default_status` or `fallback_copy`.
    pub(crate) state: &'static str,
}

/// The version of a note that was given.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadReceipt {
    pub(crate) file: String,
    sidecar: String,
    #[serde(rename = "noteID")]
    note_id: String,
    /// Of the sidecar's bytes.
    pub(crate) sha256: String,
    pub(crate) text: String,
    pub(crate) analysis: String,
    pub(crate) supplied_text: Vec<Coverage>,
    /// Only the beginning and the end were shown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) partial_view: Option<PartialView>,
}

/// In UTF-8 bytes.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct PartialView {
    pub(crate) total_bytes: usize,
    pub(crate) head_bytes: usize,
    pub(crate) tail_bytes: usize,
}

impl ReadReceipt {
    /// `None` when the answer does not show what the note's own files hold now: without a
    /// readable sidecar, a text note's file or a recording's current transcript.
    pub(crate) fn of(note: &Note, source: &Source, supplied_text: Vec<Coverage>) -> Option<ReadReceipt> {
        let sidecar = source.sidecar.as_ref()?;
        // A mirror's note without its media file.
        if is_sidecar_name(note.path.file_name()?.to_str()?) {
            return None;
        }
        let meta = &source.meta;
        let is_current = match note.kind {
            NoteKind::Text => source.typed.is_some(),
            NoteKind::Audio => {
                text(object(meta, "transcription"), "transcript").or(trimmed(meta.get("transcription"))).is_some()
                    || !is_shown(&note.text)
            }
            _ => true,
        };
        if !is_current {
            return None;
        }
        let Fingerprint { text, analysis, .. } = Fingerprint::of_source(source);
        Some(ReadReceipt {
            file: note.path.to_str()?.to_string(),
            sidecar: sidecar_path(&note.path).to_str()?.to_string(),
            note_id: note.id.clone(),
            sha256: digest(sidecar),
            text,
            analysis,
            supplied_text,
            partial_view: None,
        })
    }
}

/// One page of `changed_notes`.
#[derive(Debug, Serialize)]
pub struct QueueReceipt {
    /// Asked without a cursor.
    pub initial: bool,
    /// Asked with the arguments a pass has to use.
    pub policy: bool,
    pub returned: usize,
    pub remaining: usize,
}

/// One page of the document's edits (`review`).
#[derive(Debug, Serialize, Deserialize)]
pub struct ReviewReceipt {
    pub before: String,
    pub after: String,
    pub page: usize,
    /// Of all pages; none when nothing changed.
    pub count: usize,
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
}

/// What is not in the log counts as unread, so it is not shown either.
pub(crate) fn unrecorded(error: io::Error) -> String {
    format!("The run's log could not record this reading ({error}), so nothing is shown.")
}

/// Adds a line to the log, under the lock Swift takes for it. Makes the log's folder but not
/// the one above: a library without `AgentState` is told by that.
pub(crate) fn append(log: &Path, receipt: &impl Serialize) -> io::Result<()> {
    let name = log.file_name().and_then(|name| name.to_str());
    let (Some(dir), Some(name)) = (log.parent(), name) else {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "the log has no file name"));
    };
    match fs::create_dir(dir) {
        Err(error) if error.kind() != io::ErrorKind::AlreadyExists => return Err(error),
        _ => {}
    }
    let _lock = lock(dir, name)?;
    let mut line = serde_json::to_vec(receipt)?;
    line.push(b'\n');
    File::options().create(true).append(true).open(log)?.write_all(&line)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::evidence::read_with_receipt;
    use crate::library::Library;
    use crate::store::Store;

    #[test]
    fn words_the_sidecar_no_longer_holds_get_no_receipt() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let recording = store.recordings_dir().join("Wimm_2026-12-01_10-00-00_AAAAAAAA.m4a");
        fs::write(&recording, "").unwrap();
        fs::write(sidecar_path(&recording), r#"{"transcription":{"transcript":"Полить цветы"}}"#).unwrap();
        let mut library = Library::new(store);
        let note = library.refresh().unwrap()[0].clone();
        assert!(read_with_receipt(&note, true, None).1.is_some());
        fs::write(sidecar_path(&recording), "{}").unwrap();
        let (text, receipt) = read_with_receipt(&note, true, None);
        assert!(text.contains("Полить цветы") && receipt.is_none(), "{text}");
    }
}
