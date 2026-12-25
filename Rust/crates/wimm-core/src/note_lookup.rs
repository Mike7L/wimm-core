//! One note without the whole library: which note a reference means, and what one note says.

use std::sync::Arc;

use chrono::{DateTime, Local};

use crate::evidence::{read_note, Source};
use crate::letters::nfc;
use crate::library::{files_with_media, load_note, stable_id, Note, SnapshotError};
use crate::marks::note_lines;
use crate::recall::{self, SearchSnapshot};
use crate::store::{file_base, Store};

pub(crate) enum Miss {
    /// No single note, in words that name those it could be.
    Unclear(String),
    Library(SnapshotError),
}

/// The note that `recall::resolve` finds in the whole library. Only the files that it could mean are read: their
/// names say which. A sidecar left without its file is no note here, as there is nothing to transcribe or to show.
pub(crate) fn resolve(store: &Store, reference: &str) -> Result<Arc<Note>, Miss> {
    let reference = reference.trim();
    let id = reference.to_uppercase();
    let name = nfc(reference);
    let mut notes: Vec<Arc<Note>> = Vec::new();
    if !reference.is_empty() {
        let files = files_with_media(store).map_err(Miss::Library)?;
        // A reference by name holds the name without its extension, whatever stands around it.
        let could_be = files.into_iter().map(|(path, _)| path)
            .filter(|path| stable_id(store, path).starts_with(&id) || name.contains(&*nfc(&file_base(path))));
        notes.extend(could_be.filter_map(|path| load_note(store, &path)).filter(|note| !Source::of(note).is_canceled()).map(Arc::new));
    }
    // In the order of the library, for the sentence that lists several.
    notes.sort_by(|a, b| b.date.cmp(&a.date).then_with(|| a.id.cmp(&b.id)));
    recall::resolve(&notes, reference).cloned().map_err(Miss::Unclear)
}

/// The ID of the note in `notes` and all its texts under their labels, as an agent reads them. The files are read
/// now, not when the snapshot was made.
pub(crate) fn text(store: &Store, notes: &SearchSnapshot, reference: &str, full: bool) -> Option<(String, String)> {
    let end = DateTime::from_timestamp(253_402_300_799, 0)?.with_timezone(&Local);
    let note = notes.read(Some(reference), end)?;
    let text = read_note(note, full, note_lines(store, note));
    // The first line is the ID, which stands beside the text.
    let text = text.split_once('\n').map_or("", |(_, rest)| rest);
    Some((note.id.clone(), text.into()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::{NoteKind, StudioLibrary};
    use std::fs;

    fn library(files: &[(&str, &str)]) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for (name, text) in files {
            fs::write(store.recordings_dir().join(name), text).unwrap();
        }
        (dir, store)
    }

    fn found(store: &Store, reference: &str) -> Result<String, String> {
        match resolve(store, reference) {
            Ok(note) => Ok(note.file_name.clone()),
            Err(Miss::Unclear(reason)) => Err(reason),
            Err(Miss::Library(error)) => panic!("{error:?}"),
        }
    }

    #[test]
    fn a_note_is_found_by_id_prefix_and_name() {
        let (_dir, store) = library(&[
            ("Wimm_2026-12-01_10-00-00_AAAAAAAA.m4a", ""), ("Wimm_2026-12-01_10-00-00_AAAAAAAA_micro.m4a", ""), ("чаи\u{306}.txt", "Заварить"),
            ("a.txt", "a"), ("lost.meta.json", r#"{"fileExtension":"m4a"}"#),
        ]);
        let audio = "Wimm_2026-12-01_10-00-00_AAAAAAAA.m4a";
        let path = store.recordings_dir().join(audio);
        let id = stable_id(&store, &path);
        for reference in [
            &*id, &id.to_lowercase(), &format!(" {}\n", &id[..8]), audio, "Wimm_2026-12-01_10-00-00_AAAAAAAA",
            "Wimm_2026-12-01_10-00-00_AAAAAAAA.meta.json", &path.to_string_lossy(), "C:\\Recordings\\Wimm_2026-12-01_10-00-00_AAAAAAAA.m4a",
        ] {
            assert_eq!(found(&store, reference).as_deref(), Ok(audio), "{reference}");
        }
        let note = resolve(&store, &id).ok().unwrap();
        assert_eq!((&note.path, note.kind), (&path, NoteKind::Audio));
        assert_eq!(found(&store, "чай"), Ok("чаи\u{306}.txt".into()));
        assert_eq!(found(&store, "нет такой"), Err("No note matches \"нет такой\".".into()));
        assert_eq!(found(&store, "lost"), Err("No note matches \"lost\".".into()));
        assert_eq!(found(&store, "  "), Err("id is required".into()));
    }

    #[test]
    fn several_notes_are_named_and_a_canceled_one_is_none_of_them() {
        let names: Vec<String> = (0..17).map(|n| format!("Wimm_2026-12-01_10-00-{n:02}_AAAAAAAA.txt")).collect();
        let files: Vec<(&str, &str)> = names.iter().map(|name| (name.as_str(), "текст")).collect();
        let (_dir, store) = library(&files);
        let start = |name: &String| stable_id(&store, &store.recordings_dir().join(name))[..1].to_string();
        // Seventeen IDs, sixteen first digits.
        let prefix = names.iter().map(start).find(|one| names.iter().filter(|name| start(name) == *one).count() > 1).unwrap();
        let of_prefix: Vec<&String> = names.iter().filter(|name| start(name) == prefix).collect();
        let reason = found(&store, &prefix).unwrap_err();
        assert!(reason.starts_with(&format!("\"{prefix}\" matches {} notes: ", of_prefix.len())), "{reason}");
        for name in &of_prefix[1..] {
            fs::write(store.recordings_dir().join(name.replace(".txt", ".meta.json")), r#"{"isCanceled":true}"#).unwrap();
        }
        assert_eq!(found(&store, &prefix).as_ref(), Ok(of_prefix[0]));
    }

    #[test]
    fn a_library_that_is_not_there_is_no_empty_one() {
        let dir = tempfile::tempdir().unwrap();
        assert!(matches!(resolve(&Store::at(dir.path()), "a"), Err(Miss::Library(SnapshotError::Missing))));
    }

    #[test]
    fn a_note_is_read_as_it_is_now() {
        let (_dir, store) = library(&[("Wimm_2026-12-01_10-00-00_AAAAAAAA.md", "Полить цветы")]);
        let notes = StudioLibrary::new(store.clone()).snapshot("").unwrap();
        fs::write(store.recordings_dir().join("Wimm_2026-12-01_10-00-00_AAAAAAAA.md"), "Полить всё").unwrap();
        let (id, words) = text(&store, &notes, "Wimm_2026-12-01_10-00-00_AAAAAAAA", true).unwrap();
        assert_eq!(id.len(), 36);
        assert!(words.starts_with("date: 2026-12-01T10:00:00") && words.ends_with("Полить всё"), "{words}");
        assert!(text(&store, &notes, "нет такой", true).is_none());
    }
}
