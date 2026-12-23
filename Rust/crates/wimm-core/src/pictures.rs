//! The original pictures and PDF of a note, in the order `get_note_image` counts them. Swift's
//! `NoteVisualSource` and `LibraryImageInventory`; drawing one is left to `helper`.

use std::path::{Path, PathBuf};

use crate::library::{Note, NoteKind};
use crate::marking::is_only_sidecar;
use crate::store::session_base;

/// The note's own picture or PDF, or the screenshots taken during a recording, by name. Every path
/// is the real one, and nothing is listed for a note whose file is not here.
pub fn of(note: &Note) -> Vec<PathBuf> {
    if is_only_sidecar(note) || !note.path.is_file() {
        return Vec::new();
    }
    let mut files = match note.kind {
        NoteKind::Image | NoteKind::Pdf => vec![note.path.clone()],
        NoteKind::Audio => screenshots(&note.path).unwrap_or_default(),
        _ => Vec::new(),
    };
    files.sort();
    let mut real: Vec<PathBuf> = Vec::new();
    for file in files.iter().filter_map(|file| file.canonicalize().ok()) {
        if !real.contains(&file) {
            real.push(file);
        }
    }
    real
}

fn screenshots(recording: &Path) -> Option<Vec<PathBuf>> {
    let base = session_base(recording.file_stem()?.to_str()?);
    let files = std::fs::read_dir(recording.parent()?).ok()?.flatten().filter_map(|entry| {
        // By name first: the folder holds the whole library.
        let name = entry.file_name();
        let name = name.to_str().filter(|name| name.starts_with(base))?;
        let path = entry.path();
        let is_own = session_base(Path::new(name).file_stem()?.to_str()?) == base;
        (is_own && NoteKind::of(&path) == NoteKind::Image).then_some(path)
    });
    Some(files.collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::Library;
    use crate::store::Store;

    #[test]
    fn a_note_owns_its_picture_or_its_screenshots() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for name in ["a.m4a", "a_screen2.png", "a_screen1.HEIC", "ab_screen1.png", "b.pdf", "b.png", "c.jpg", "d.txt"] {
            std::fs::write(store.recordings_dir().join(name), "x").unwrap();
        }
        // The picture itself is not here.
        std::fs::write(store.recordings_dir().join("e.meta.json"), r#"{"fileExtension":"png","summary":"x"}"#).unwrap();
        let mut library = Library::new(store);
        let notes = library.refresh().unwrap();
        let of = |name: &str| -> Vec<String> {
            let note = notes.iter().find(|note| note.file_name == name).unwrap();
            of(note).iter().map(|path| path.file_name().unwrap().to_str().unwrap().to_string()).collect()
        };
        assert_eq!(of("a.m4a"), ["a_screen1.HEIC", "a_screen2.png"]);
        assert_eq!((of("b.pdf"), of("c.jpg")), (vec!["b.pdf".to_string()], vec!["c.jpg".to_string()]));
        assert!(of("d.txt").is_empty());
        let alone = notes.iter().find(|note| is_only_sidecar(note)).unwrap();
        assert_eq!((alone.kind, super::of(alone).len()), (NoteKind::Image, 0));
    }
}
