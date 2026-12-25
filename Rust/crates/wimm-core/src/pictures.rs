//! The original pictures and PDF of a note, in the order `get_note_image` counts them. Drawing one
//! is left to `helper`.

#[cfg(any(target_os = "macos", target_os = "ios"))]
use std::borrow::Cow;
#[cfg(any(target_os = "macos", target_os = "ios"))]
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use crate::letters::nfc;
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
    let base = nfc(session_base(recording.file_stem()?.to_str()?));
    let mut found = Vec::new();
    each_screenshot(recording.parent()?, |of| of == base, |_, path| found.push(path)).ok()?;
    Some(found)
}

/// The names of the pictures taken during each of `recordings`, in one reading of the folder: it
/// holds the whole library.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn screenshot_names(folder: &Path, recordings: &[&str]) -> HashMap<String, Vec<String>> {
    let bases = || recordings.iter().map(|name| session_base(name.rsplit_once('.').map_or(name, |(base, _)| base)));
    let wanted: HashSet<Cow<str>> = bases().map(nfc).collect();
    let mut found: HashMap<String, Vec<String>> = HashMap::new();
    // Without the folder there is nothing to show either.
    let _ = each_screenshot(folder, |of| wanted.contains(of), |of, path| {
        let name = path.file_name().map(|name| name.to_string_lossy().into_owned());
        found.entry(of.to_string()).or_default().extend(name);
    });
    found.values_mut().for_each(|names| names.sort());
    bases().map(|base| (base.to_string(), found.get(&*nfc(base)).cloned().unwrap_or_default())).collect()
}

/// A picture's base is told in the joined spelling: a Mac finds a file by either.
fn each_screenshot(
    folder: &Path, is_wanted: impl Fn(&str) -> bool, mut found: impl FnMut(&str, PathBuf),
) -> std::io::Result<()> {
    for entry in std::fs::read_dir(folder)?.flatten() {
        let name = entry.file_name();
        if NoteKind::of(Path::new(&name)) != NoteKind::Image {
            continue;
        }
        let base = Path::new(&name).file_stem().and_then(|stem| stem.to_str()).map(|stem| nfc(session_base(stem)));
        let Some(base) = base.filter(|base| is_wanted(base)) else { continue };
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| !kind.is_dir()) {
            found(&base, path);
        }
    }
    Ok(())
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

    /// Swift found a picture whichever way its name and the recording's are spelled. A folder is no picture.
    #[test]
    fn a_screenshot_is_found_by_its_other_spelling() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        for name in ["Чай.m4a", "Чаи\u{306}_screen1.png"] {
            std::fs::write(folder.join(name), "x").unwrap();
        }
        std::fs::create_dir(folder.join("Чай_screen2.png")).unwrap();
        assert_eq!(screenshot_names(&folder, &["Чай.m4a"]).into_values().flatten().collect::<Vec<_>>(), ["Чаи\u{306}_screen1.png"]);
        let mut library = Library::new(store);
        let notes = library.refresh().unwrap();
        let note = notes.iter().find(|note| note.file_name == "Чай.m4a").unwrap();
        assert_eq!(of(note).len(), 1);
    }
}
