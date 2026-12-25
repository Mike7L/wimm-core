//! A note's files into `Trash/` and back, all of them or none. Being there is the deletion:
//! the marker in the sidecar only says when, and what the note was called.

use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Local};
use serde_json::{json, Value};

use crate::identity::{iso8601, FILE_EXTENSION_KEY};
use crate::sidecar::{self, foundation_path};
use crate::store::{extension_lowercased, file_base, move_new, sidecar_path, PREVIEW_IMAGE_EXTENSIONS};
use crate::Store;

const MARKER: [&str; 3] = ["trashed", "trashedAt", "originalPath"];
/// What is found by a note's name, besides its own file.
const COMPANIONS: [&str; 8] = [
    ".meta.json", ".metadata.json", "_mini.m4a", "_mini.meta.json", "_mini.metadata.json", "_micro.m4a", "_micro.meta.json",
    "_micro.metadata.json",
];
const SCREENSHOTS: std::ops::RangeInclusive<u8> = 1..=99;

#[derive(Debug, PartialEq)]
pub(crate) enum Refusal {
    /// No such file in that folder.
    Missing,
    /// This one could not be moved, so nothing was.
    Stuck(String),
}

/// `name` is a file of `Recordings/`. Returns what it is called in `Trash/`.
pub(crate) fn to_trash(store: &Store, name: &str, now: DateTime<Local>) -> Result<String, Refusal> {
    let file = plain(&store.recordings_dir(), name)?;
    let trashed = transfer(&file, &store.trash_dir(), &file_base(&file))?;
    let marker = json!({"trashed":true, "trashedAt":iso8601(now), "originalPath":foundation_path(&file)});
    let written = sidecar::mutate(&sidecar_path(&trashed), |meta| {
        meta.extend(marker.as_object().cloned().unwrap_or_default());
        let extension = extension_lowercased(&trashed);
        if !extension.is_empty() {
            meta.entry(FILE_EXTENSION_KEY).or_insert_with(|| json!(extension));
        }
        true
    });
    if let Err(error) = written {
        // It is in the Trash all the same, and goes back under the name that it has there.
        eprintln!("[Trash] no marker for {}: {error:#}", name_of(&trashed));
    }
    Ok(name_of(&trashed))
}

/// `name` is a file of `Trash/`. Returns what it is called in `Recordings/`.
pub(crate) fn restore(store: &Store, name: &str) -> Result<String, Refusal> {
    let file = plain(&store.trash_dir(), name)?;
    let base = original_base(&file).unwrap_or_else(|| file_base(&file));
    let restored = transfer(&file, &store.recordings_dir(), &base)?;
    let meta = sidecar_path(&restored);
    if meta.exists() {
        let written = sidecar::mutate(&meta, |meta| {
            let before = meta.len();
            meta.retain(|key, _| !MARKER.contains(&key.as_str()));
            meta.len() != before
        });
        if let Err(error) = written {
            eprintln!("[Trash] the marker stays on {}: {error:#}", name_of(&restored));
        }
    }
    Ok(name_of(&restored))
}

fn plain(folder: &Path, name: &str) -> Result<PathBuf, Refusal> {
    let is_plain = Path::new(name).file_name().is_some_and(|plain| plain == name);
    let file = folder.join(name);
    if is_plain && file.is_file() { Ok(file) } else { Err(Refusal::Missing) }
}

fn name_of(path: &Path) -> String {
    path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default()
}

fn screenshots() -> impl Iterator<Item = String> {
    SCREENSHOTS.map(|number| format!("_screen{number}.heic"))
}

/// The endings of the note's files after the base that they share. Its own is the first.
fn endings(file: &Path) -> Vec<String> {
    let (folder, base) = (file.parent().unwrap_or(file), file_base(file));
    let own = name_of(file)[base.len()..].to_string();
    let pictures = PREVIEW_IMAGE_EXTENSIONS.iter().map(|ending| format!(".{ending}"));
    let mut found: Vec<(String, (u64, u64))> = Vec::new();
    for ending in [own].into_iter().chain(COMPANIONS.map(String::from)).chain(pictures).chain(screenshots()) {
        let Ok(there) = fs::symlink_metadata(folder.join(format!("{base}{ending}"))) else { continue };
        // `.HEIC` and `.heic` are one file where the file system does not tell them apart.
        let id = (there.dev(), there.ino());
        if !there.is_dir() && !found.iter().any(|(_, known)| *known == id) {
            found.push((ending, id));
        }
    }
    found.into_iter().map(|(ending, _)| ending).collect()
}

/// Moves a note under the first free name. Nothing that is there is replaced.
fn transfer(file: &Path, to: &Path, wanted: &str) -> Result<PathBuf, Refusal> {
    let (folder, base) = (file.parent().unwrap_or(file), file_base(file));
    let endings = endings(file);
    fs::create_dir_all(to).map_err(|_| Refusal::Stuck(name_of(file)))?;
    // A file that waits there under the same base would be taken for one of this note's.
    let pictures = PREVIEW_IMAGE_EXTENSIONS.iter().map(|ending| format!(".{ending}"));
    let claimed: Vec<String> = endings.iter().cloned().chain(COMPANIONS.map(String::from)).chain(pictures).collect();
    let is_free = |base: &String| {
        !claimed.iter().any(|ending| fs::symlink_metadata(to.join(format!("{base}{ending}"))).is_ok())
    };
    let names = std::iter::once(wanted.to_string()).chain((1..).map(|number| format!("{wanted}_{number}")));
    let free = names.into_iter().find(is_free).ok_or_else(|| Refusal::Stuck(name_of(file)))?;
    let mut moved: Vec<(PathBuf, PathBuf)> = Vec::new();
    for ending in &endings {
        let (source, target) = (folder.join(format!("{base}{ending}")), to.join(format!("{free}{ending}")));
        if let Err(error) = move_new(&source, &target) {
            eprintln!("[Trash] {} was not moved: {error}", name_of(&source));
            for (source, target) in moved.iter().rev() {
                if let Err(error) = move_new(target, source) {
                    eprintln!("[Trash] {} was not put back: {error}", name_of(target));
                }
            }
            return Err(Refusal::Stuck(name_of(&source)));
        }
        moved.push((source, target));
    }
    Ok(to.join(format!("{free}{}", endings[0])))
}

/// What the note was called, if the marker still tells it of a file of this kind.
fn original_base(trashed: &Path) -> Option<String> {
    let meta = sidecar::read(&sidecar_path(trashed))?;
    let original = Path::new(meta.get("originalPath").and_then(Value::as_str)?);
    let base = file_base(original);
    (original.extension() == trashed.extension() && !base.is_empty() && base != "." && base != "..").then_some(base)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4";

    fn library(files: &[&str]) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for file in files {
            let text = if file.ends_with(".json") { "{\"title\":\"Т\"}" } else { file };
            fs::write(store.base_dir().join(file), text).unwrap();
        }
        (dir, store)
    }

    fn list(folder: PathBuf) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(folder).unwrap().map(|entry| name_of(&entry.unwrap().path())).collect();
        names.sort();
        names.into_iter().map(|name| name.replace(NOTE, "N")).collect()
    }

    fn in_recordings(endings: &[&str]) -> Vec<String> {
        endings.iter().map(|ending| format!("Recordings/{NOTE}{ending}")).collect()
    }

    #[test]
    fn a_note_goes_with_all_that_is_its_own_and_comes_back() {
        let all = [".heic", ".jpg", ".m4a", ".meta.json", "_micro.m4a", "_screen1.heic", "_screen12.heic"];
        let files = in_recordings(&[&all[..], &["2.m4a"]].concat());
        let (_dir, store) = library(&files.iter().map(String::as_str).collect::<Vec<_>>());
        let name = format!("{NOTE}.m4a");
        assert_eq!(to_trash(&store, &name, "2026-12-25T05:00:00+01:00".parse().unwrap()).unwrap(), name);
        assert_eq!(list(store.recordings_dir()), ["N2.m4a"]);
        assert_eq!(list(store.trash_dir()), all.map(|ending| format!("N{ending}")));
        let meta = Value::Object(sidecar::read(&store.trash_dir().join(format!("{NOTE}.meta.json"))).unwrap());
        assert_eq!((&meta["trashed"], &meta["trashedAt"], &meta["title"], &meta["fileExtension"]),
            (&json!(true), &json!("2026-12-25T04:00:00Z"), &json!("Т"), &json!("m4a")));
        assert_eq!(restore(&store, &name).unwrap(), name);
        assert_eq!(list(store.trash_dir()), [""; 0]);
        let meta = sidecar::read(&store.recordings_dir().join(format!("{NOTE}.meta.json"))).unwrap();
        assert_eq!(Value::Object(meta), json!({"title":"Т", "fileExtension":"m4a"}));
    }

    #[test]
    fn a_taken_name_gets_a_number_and_the_old_name_returns() {
        let taken = [format!("Trash/{NOTE}.m4a"), format!("Trash/{NOTE}_1_micro.m4a"), format!("Recordings/{NOTE}.m4a")];
        let (_dir, store) = library(&taken.each_ref().map(String::as_str));
        let name = format!("{NOTE}.m4a");
        let trashed = to_trash(&store, &name, Local::now()).unwrap();
        assert_eq!(trashed, format!("{NOTE}_2.m4a"));
        assert_eq!(fs::read_to_string(store.trash_dir().join(&name)).unwrap(), taken[0]);
        assert_eq!(restore(&store, &trashed).unwrap(), name);
        assert_eq!(restore(&store, &name).unwrap(), format!("{NOTE}_1.m4a"));
    }

    #[test]
    fn a_file_that_cannot_go_keeps_all_of_them_and_a_missing_one_moves_nothing() {
        use std::os::unix::fs::PermissionsExt;
        let files = in_recordings(&[".meta.json"]);
        let (_dir, store) = library(&[&files[0], "Recordings/b.m4a", "Recordings/b.heic"]);
        assert_eq!(to_trash(&store, &format!("{NOTE}.m4a"), Local::now()), Err(Refusal::Missing));
        assert_eq!(to_trash(&store, "../Recordings/b.m4a", Local::now()), Err(Refusal::Missing));
        let set = |mode| fs::set_permissions(store.trash_dir(), fs::Permissions::from_mode(mode)).unwrap();
        set(0o500);
        assert_eq!(to_trash(&store, "b.m4a", Local::now()), Err(Refusal::Stuck("b.m4a".into())));
        set(0o700);
        assert_eq!(list(store.recordings_dir()), ["N.meta.json", "b.heic", "b.m4a"]);
        assert_eq!(list(store.trash_dir()), [""; 0]);
    }

    #[test]
    fn the_trash_lists_notes_and_not_what_belongs_to_them() {
        let (_dir, store) = library(&["Trash/b.m4a", "Trash/b.meta.json", "Trash/b.heic", "Trash/a.md", "Trash/c_micro.m4a", "Trash/d.meta.json"]);
        assert_eq!(crate::library::trashed_notes(&store).unwrap(), ["a.md", "b.m4a"]);
        fs::remove_dir_all(store.trash_dir()).unwrap();
        assert_eq!(crate::library::trashed_notes(&store).unwrap(), [""; 0]);
    }
}
