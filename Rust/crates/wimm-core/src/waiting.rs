//! What waits for a secretary pass, counted without a model: notes that changed since the last
//! pass and have no mark, or whose words changed since theirs. These are the notes
//! `SecretaryPacket.prepare` queues; the boundary of the next pass never moves past one of them.
//! Checked against Swift's frozen answers in `tests/waiting_parity.rs`.
//!
//! Only notes that changed since the boundary are read, one at a time. Nothing is kept: the texts
//! of a whole library are hundreds of megabytes.

use std::fs;
use std::path::Path;

use chrono::{DateTime, Utc};

use crate::evidence::Source;
use crate::fingerprint::{ChangeKind, Fingerprint};
use crate::library::{files_with_media, NoteFile, NoteKind, SnapshotError};
use crate::marks::{Mark, Marks};
use crate::registry::Holds;
use crate::store::{file_base, sidecar_path, strip_derived_audio_suffix};
use crate::Store;

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Waiting {
    /// Where the last pass ended; `None` when there was none.
    pub boundary: Option<DateTime<Utc>>,
    pub pending: usize,
    /// Of `pending`: never marked.
    pub unmarked: usize,
    /// The oldest change among the pending notes.
    pub oldest: Option<DateTime<Utc>>,
    /// The pending notes' text, an estimate of what a pass would send.
    pub bytes: usize,
}

/// Why nothing can be said. None of these may be taken for "nothing waits": the boundary would
/// then move past notes nobody read.
#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The marks cannot be read, and why.
    Marks(String),
    LibraryMissing,
    LibraryUnreadable,
}

/// What waits for a pass. `None` without a stored boundary, unless `from_start` counts from the first note on. Notes the
/// registry of `document` keeps on hold are left out: no pass offers them.
pub fn scan(store: &Store, document: &Path, from_start: bool) -> Result<Option<Waiting>, Refusal> {
    let marks = Marks::read(store).map_err(Refusal::Marks)?;
    let boundary = marks.pass.as_ref().map(|pass| pass.as_of.to_utc());
    let Some(since) = boundary.or(from_start.then_some(DateTime::<Utc>::MIN_UTC)) else { return Ok(None) };
    let files = files_with_media(store).map_err(|error| match error {
        SnapshotError::Missing => Refusal::LibraryMissing,
        SnapshotError::Unreadable => Refusal::LibraryUnreadable,
    })?;
    let holds = Holds::read(document);

    let mut waiting = Waiting { boundary, ..Waiting::default() };
    for (path, mut file) in files {
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else { continue };
        // The library lists the small copy of a recording that is gone. Swift does not, so no
        // pass offers it.
        if is_derived_audio(&path) {
            continue;
        }
        let sidecar = file.sidecar().map_or_else(|| sidecar_path(&path), Path::to_path_buf);
        let changed = [&path, &sidecar].into_iter().filter_map(|path| modified(path)).max();
        let Some(changed) = changed.filter(|changed| *changed >= since) else { continue };
        if holds.of_note(name, &sidecar).is_some() {
            continue;
        }
        file.set_sidecar(Some(sidecar));
        let mark = marks.of_file(name);
        let Some(bytes) = pending_bytes(&path, &file, mark, since) else { continue };
        waiting.pending += 1;
        waiting.unmarked += usize::from(mark.is_none());
        waiting.oldest = Some(waiting.oldest.map_or(changed, |oldest| oldest.min(changed)));
        waiting.bytes += bytes;
    }
    Ok(Some(waiting))
}

pub(crate) fn is_derived_audio(path: &Path) -> bool {
    let base = file_base(path);
    NoteKind::of(path) == NoteKind::Audio && strip_derived_audio_suffix(&base) != base
}

/// A link's own time, as Swift takes it.
pub(crate) fn modified(path: &Path) -> Option<DateTime<Utc>> {
    fs::symlink_metadata(path).and_then(|meta| meta.modified()).ok().map(DateTime::from)
}

/// The bytes of a pending note's text; `None` when the note does not wait.
fn pending_bytes(path: &Path, file: &NoteFile, mark: Option<&Mark>, since: DateTime<Utc>) -> Option<usize> {
    let kind = NoteKind::of(path);
    let source = Source::of_file(path, kind);
    waits(&source, path, file, mark, since).then(|| source.body_bytes(kind))
}

/// Whether a note that changed after `since` is work for a pass.
pub(crate) fn waits(source: &Source, path: &Path, file: &NoteFile, mark: Option<&Mark>, since: DateTime<Utc>) -> bool {
    // A note that cannot be read now waits, whatever its mark says.
    let is_new = || match mark {
        Some(mark) if file.is_readable() => {
            has_new_words(source, path, NoteKind::of(path), since) && mark.needs_pass(&Fingerprint::of_source(source))
        }
        _ => true,
    };
    !source.is_canceled() && is_new()
}

/// A sync, a new title or late picture text moves a note's time too, and wakes no pass.
pub(crate) fn has_new_words(source: &Source, path: &Path, kind: NoteKind, since: DateTime<Utc>) -> bool {
    let kinds = ChangeKind::of_source(source, path, kind, since);
    kinds.iter().any(|kind| matches!(kind, ChangeKind::Transcript | ChangeKind::Edited))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};
    use std::process::Command;

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(dir.path().join("AgentState")).unwrap();
        let pass = r#"{"schema":"wimm.agent-marks/v1","marks":{},"pass":{"asOf":"2026-12-05T08:00:00Z","setAt":"2026-12-05T08:00:00Z"}}"#;
        fs::write(dir.path().join("AgentState/marks.json"), pass).unwrap();
        (dir, store)
    }

    /// No registry stands beside this document, so nothing is on hold.
    fn count(store: &Store) -> Result<Option<Waiting>, Refusal> {
        scan(store, &store.base_dir().join("me.md"), false)
    }

    fn mark(store: &Store, file: &str) {
        let mark = r#"{"status":"applied","markedAt":"2026-12-05T08:00:00Z","noteId":"A","text":"t","analysis":"a"}"#;
        let marks = store.base_dir().join("AgentState/marks.json");
        let marked = fs::read_to_string(&marks).unwrap().replace(r#""marks":{}"#, &format!(r#""marks":{{"{file}":{mark}}}"#));
        fs::write(marks, marked).unwrap();
    }

    fn pending(store: &Store) -> usize {
        count(store).unwrap().unwrap().pending
    }

    #[test]
    fn a_folder_that_cannot_be_listed_is_never_an_empty_queue() {
        let (dir, store) = library();
        let recordings = store.recordings_dir();
        fs::set_permissions(&recordings, fs::Permissions::from_mode(0o000)).unwrap();
        let unreadable = count(&store);
        fs::set_permissions(&recordings, fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(unreadable, Err(Refusal::LibraryUnreadable));
        fs::remove_dir(recordings).unwrap();
        assert_eq!(count(&store), Err(Refusal::LibraryMissing));
        drop(dir);
    }

    /// Swift lists a folder with a note's name; no pass can offer it.
    #[test]
    fn a_folder_is_no_note() {
        let (_dir, store) = library();
        fs::create_dir(store.recordings_dir().join("Архив.pdf")).unwrap();
        assert_eq!(pending(&store), 0);
    }

    #[test]
    fn a_link_changes_when_the_link_does() {
        let (dir, store) = library();
        let text = dir.path().join("text.md");
        fs::write(&text, "новое").unwrap();
        let link = store.recordings_dir().join("a.md");
        symlink(&text, &link).unwrap();
        assert_eq!(pending(&store), 1);
        assert!(Command::new("touch").args(["-h", "-t", "202501010000"]).arg(&link).status().unwrap().success());
        assert_eq!(pending(&store), 0);

        // A marked note is edited when its link is made anew, however old the file behind it.
        mark(&store, "a.md");
        assert!(Command::new("touch").args(["-t", "202501010000"]).arg(&text).status().unwrap().success());
        assert_eq!(pending(&store), 0);
        fs::remove_file(&link).unwrap();
        symlink(&text, &link).unwrap();
        assert_eq!(pending(&store), 1);
    }

    /// Else a canceled or finished note would be judged by an empty sidecar.
    #[test]
    fn a_marked_note_that_cannot_be_read_waits() {
        let (_dir, store) = library();
        let note = store.recordings_dir().join("a.m4a");
        let sidecar = sidecar_path(&note);
        fs::write(&note, "").unwrap();
        fs::write(&sidecar, r#"{"transcription":{"transcript":"да"}}"#).unwrap();
        mark(&store, "a.m4a");
        assert_eq!(pending(&store), 0, "no run and no edit since the boundary");
        fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o000)).unwrap();
        assert_eq!(pending(&store), 1);
    }
}
