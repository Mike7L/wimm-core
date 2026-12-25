//! The files that go to iCloud as one note, and the manifest that names them.

use std::fs;
use std::path::{Path, PathBuf};

use chrono::Utc;

use super::meta::{self, Stamp};
use super::{Listed, Manifest, Role, Time};
use crate::identity::date_from_file_name;
use crate::sidecar::Refusal;
use crate::store::{extension_lowercased, file_base, is_listed_extension, resolve, sidecar_path, strip_derived_audio_suffix};
use crate::Store;

#[derive(Debug)]
pub(crate) struct Bundle {
    pub(crate) manifest: Manifest,
    /// Where each of `manifest.files` is, in the same order.
    pub(crate) paths: Vec<PathBuf>,
}

impl Bundle {
    /// The version of the note that these files are, with the fraction of a second. The disk may hold a later one by now.
    pub(crate) fn version(&self) -> Option<Time> {
        let own = self.manifest.files.iter().filter(|file| matches!(file.role, Role::Primary | Role::Metadata));
        own.map(|file| file.modified_at).max()
    }
}

#[derive(Debug)]
pub(crate) enum Unbuilt {
    /// No note of its own: an unknown type, or a copy that Wimm made of a recording.
    Unsupported,
    MissingPrimary(PathBuf),
    /// It has no id, and its sidecar is damaged, so it cannot be given one.
    MissingId,
    NotSaved(String),
}

impl Unbuilt {
    /// For the ledger, which knows a note without a file by this spelling.
    pub(crate) fn text(&self) -> String {
        match self {
            Unbuilt::Unsupported => "unsupportedRecording".into(),
            Unbuilt::MissingPrimary(file) => format!("missingPrimaryFile(file://{})", encoded(file)),
            Unbuilt::MissingId => "missingSyncId".into(),
            Unbuilt::NotSaved(why) => why.clone(),
        }
    }
}

/// As Foundation writes a path in a URL.
fn encoded(path: &Path) -> String {
    let mut text = String::new();
    for byte in path.to_string_lossy().bytes() {
        if byte.is_ascii_alphanumeric() || b"/-._~!$&'()*+,:;=@".contains(&byte) {
            text.push(char::from(byte));
        } else {
            text.push_str(&format!("%{byte:02X}"));
        }
    }
    text
}

/// A note without an id gets one. Otherwise nothing is written: that would make a new version of the note.
pub(crate) fn build(store: &Store, file: &Path, now: Time) -> Result<Bundle, Unbuilt> {
    if !file.exists() {
        return Err(Unbuilt::MissingPrimary(file.to_path_buf()));
    }
    let base = file_base(file);
    if !is_listed_extension(&extension_lowercased(file)) || strip_derived_audio_suffix(&base) != base {
        return Err(Unbuilt::Unsupported);
    }
    let sync_id = match meta::id_of(file) {
        Some(id) => id,
        None => meta::assign(store, file, now).map_err(|refusal| match refusal {
            Refusal::Missing => Unbuilt::MissingPrimary(file.to_path_buf()),
            Refusal::Unreadable => Unbuilt::MissingId,
            Refusal::Locked | Refusal::Changed | Refusal::NotSaved => Unbuilt::NotSaved("The note's id could not be saved.".into()),
        })?,
    };
    let found = while_unchanged(file.parent().unwrap_or(file), || {
        let found = collect(store, file);
        let has_primary = found.first().is_some_and(|(listed, _)| listed.role == Role::Primary);
        if has_primary { Ok(found) } else { Err(Unbuilt::MissingPrimary(file.to_path_buf())) }
    })?;
    let (files, paths): (Vec<Listed>, Vec<PathBuf>) = found.into_iter().unzip();
    // The builds before this one date an old iPhone file by its creation, not by its name.
    let named = date_from_file_name(file).filter(|_| base.starts_with("Wimm_")).map(|date| date.with_timezone(&Utc));
    let created_at = named.or_else(|| fs::metadata(file).and_then(|entry| entry.created()).ok().map(Time::from)).unwrap_or(now);
    let manifest = Manifest {
        sync_id,
        filename_prefix: base,
        created_at,
        updated_at: files.iter().map(|file| file.modified_at).max().unwrap_or(now),
        origin_device_id: meta::device_id(store),
        schema_version: 1,
        files,
        is_deleted: false,
    };
    Ok(Bundle { manifest, paths })
}

/// The answer of `act` only if no file came, went or got another name in `folder` meanwhile: half a note never goes up.
fn while_unchanged<T>(folder: &Path, mut act: impl FnMut() -> Result<T, Unbuilt>) -> Result<T, Unbuilt> {
    for _ in 0..3 {
        let before = Stamp::of(folder);
        let answer = act();
        if Stamp::of(folder) == before {
            return answer;
        }
    }
    Err(Unbuilt::NotSaved("The folder kept changing while the note's files were collected.".into()))
}

/// The note's own file first. Each is asked for by name: the folder holds tens of thousands. Copies that Wimm makes of a
/// recording (`_micro`) stay here, and so do `_Attach_` files: a note has one file.
fn collect(store: &Store, file: &Path) -> Vec<(Listed, PathBuf)> {
    let (folder, base) = (file.parent().unwrap_or(file), file_base(file));
    let mut found: Vec<(Listed, PathBuf)> = Vec::new();
    let mut add = |path: PathBuf, role: Role| -> bool {
        let Ok(entry) = fs::metadata(&path) else { return false };
        // As the disk spells it: `note.png` may be `note.PNG`, and a library may lie behind a link.
        let real = resolve(&path);
        if found.iter().any(|(_, known)| *known == real) {
            return true;
        }
        let listed = Listed {
            role,
            relative_path: store.relative_path(&real),
            file_name: real.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default(),
            byte_size: entry.len(),
            modified_at: entry.modified().map(Time::from).unwrap_or_default(),
        };
        found.push((listed, real));
        true
    };
    add(file.to_path_buf(), Role::Primary);
    add(sidecar_path(file), Role::Metadata);
    for ending in ["jpeg", "jpg", "png", "heic"] {
        add(folder.join(format!("{base}.{ending}")), Role::Screenshot);
    }
    for number in 1..=10 {
        if !add(folder.join(format!("{base}_screen{number}.heic")), Role::Screenshot) {
            break;
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{Local, TimeZone};
    use serde_json::json;

    const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4";

    fn library(files: &[&str]) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for name in files {
            fs::write(store.recordings_dir().join(name), name).unwrap();
        }
        (dir, store)
    }

    fn built(store: &Store, name: &str) -> Bundle {
        build(store, &store.recordings_dir().join(name), Utc::now()).unwrap()
    }

    fn names(bundle: &Bundle) -> Vec<(Role, &str)> {
        bundle.manifest.files.iter().map(|file| (file.role, file.file_name.as_str())).collect()
    }

    #[test]
    fn a_new_note_gets_an_id_and_a_manifest() {
        let (_dir, store) = library(&[&format!("{NOTE}.m4a")]);
        let bundle = built(&store, &format!("{NOTE}.m4a"));
        let sidecar = format!("{NOTE}.meta.json");
        assert_eq!(names(&bundle), [(Role::Primary, &*format!("{NOTE}.m4a")), (Role::Metadata, &*sidecar)]);
        let manifest = &bundle.manifest;
        assert_eq!(manifest.files[1].relative_path, format!("Recordings/{sidecar}"));
        assert_eq!(manifest.files[0].byte_size, NOTE.len() as u64 + 4);
        assert_eq!(bundle.paths[1], store.recordings_dir().join(&sidecar));
        assert_eq!((manifest.filename_prefix.as_str(), manifest.schema_version, manifest.is_deleted), (NOTE, 1, false));
        assert_eq!(manifest.created_at, Local.with_ymd_and_hms(2026, 12, 24, 10, 0, 0).unwrap());
        assert_eq!(manifest.origin_device_id, meta::device_id(&store));
        let file = store.recordings_dir().join(format!("{NOTE}.m4a"));
        assert_eq!(meta::id_of(&file).as_ref(), Some(&manifest.sync_id));
        assert_eq!(bundle.version(), super::super::local_version(&file));
        assert_eq!(bundle.version(), Some(manifest.updated_at));

        // Older builds read it.
        let sent = serde_json::to_value(manifest).unwrap();
        assert_eq!(sent["syncId"], json!(manifest.sync_id));
        assert_eq!(sent["files"][0]["role"], "primary");
        assert_eq!(sent["updatedAt"], json!(crate::identity::iso8601(manifest.updated_at)));

        // A second time writes nothing.
        let before = fs::read(&bundle.paths[1]).unwrap();
        assert_eq!(built(&store, &format!("{NOTE}.m4a")).manifest, *manifest);
        assert_eq!(fs::read(&bundle.paths[1]).unwrap(), before);
    }

    #[test]
    fn pictures_go_along_and_copies_do_not() {
        let (_dir, store) = library(&[
            "audio.m4a", "audio.heic", "audio.png", "audio_screen1.heic", "audio_screen2.heic", "audio_screen4.heic", "audio_micro.m4a",
            "audio_mini.m4a", "audio_Attach_clip.txt", "audio_Attach_screenshot_A.heic", "alone.heic", "other.jpg", "other.PDF",
        ]);
        let bundle = built(&store, "audio.m4a");
        assert_eq!(names(&bundle), [
            (Role::Primary, "audio.m4a"), (Role::Metadata, "audio.meta.json"), (Role::Screenshot, "audio.png"),
            (Role::Screenshot, "audio.heic"), (Role::Screenshot, "audio_screen1.heic"), (Role::Screenshot, "audio_screen2.heic"),
        ]);
        assert_eq!(names(&built(&store, "alone.heic")), [(Role::Primary, "alone.heic"), (Role::Metadata, "alone.meta.json")]);
        assert_eq!(names(&built(&store, "other.PDF"))[2], (Role::Screenshot, "other.jpg"));
        // A picture's time is no version of the note.
        let later = fs::File::options().write(true).open(store.recordings_dir().join("audio.png")).unwrap();
        later.set_modified(std::time::SystemTime::now() + std::time::Duration::from_secs(60)).unwrap();
        let bundle = built(&store, "audio.m4a");
        assert!(bundle.version().unwrap() < bundle.manifest.updated_at);
    }

    #[test]
    fn the_old_sidecar_name_and_the_old_file_name() {
        let old = "recording_2026-07-22T22-19-11Z";
        let (_dir, store) = library(&[&format!("{old}.m4a")]);
        fs::write(store.recordings_dir().join(format!("{old}.metadata.json")), r#"{"recordingId":"r"}"#).unwrap();
        let bundle = built(&store, &format!("{old}.m4a"));
        assert_eq!(names(&bundle)[1], (Role::Metadata, &*format!("{old}.metadata.json")));
        assert_eq!(bundle.manifest.sync_id, "r");
        let created = fs::metadata(&bundle.paths[0]).unwrap().created().unwrap();
        assert_eq!(bundle.manifest.created_at, Time::from(created));
        assert_eq!(fs::read_to_string(&bundle.paths[1]).unwrap(), r#"{"recordingId":"r"}"#);
    }

    #[test]
    fn what_is_no_note_is_refused() {
        let (_dir, store) = library(&["a_micro.m4a", "b.zip", "c.txt"]);
        let folder = store.recordings_dir();
        let refused = |name: &str| build(&store, &folder.join(name), Utc::now()).unwrap_err();
        assert!(matches!(refused("a_micro.m4a"), Unbuilt::Unsupported));
        assert!(matches!(refused("b.zip"), Unbuilt::Unsupported));
        fs::write(folder.join("c.meta.json"), "damaged").unwrap();
        assert!(matches!(refused("c.txt"), Unbuilt::MissingId));
        assert_eq!(fs::read_to_string(folder.join("c.meta.json")).unwrap(), "damaged");
        assert!(refused("gone.m4a").text().starts_with("missingPrimaryFile(file:///"));
        assert!(!folder.join("gone.meta.json").exists());
    }

    #[test]
    fn a_missing_file_is_spelled_as_swift_does() {
        let printable: String = (' '..='~').filter(|letter| *letter != '/').collect();
        let text = Unbuilt::MissingPrimary(PathBuf::from(format!("/{printable}/й.m4a"))).text();
        assert_eq!(
            text,
            "missingPrimaryFile(file:///%20!%22%23$%25&'()*+,-.0123456789:;%3C=%3E%3F@ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60\
             abcdefghijklmnopqrstuvwxyz%7B%7C%7D~/%D0%B9.m4a)"
        );
    }

    #[test]
    fn a_folder_that_changes_is_read_again() {
        let (_dir, store) = library(&[]);
        let folder = store.recordings_dir();
        let mut tries = 0;
        let mut touch = |until: usize| {
            tries = 0;
            let answer = while_unchanged(&folder, || {
                tries += 1;
                if tries <= until {
                    fs::write(folder.join(format!("{until}-{tries}.txt")), "").unwrap();
                }
                Ok(tries)
            });
            answer.ok()
        };
        assert_eq!(touch(1), Some(2));
        assert_eq!(touch(9), None);
    }

    #[test]
    fn a_library_behind_a_link_names_its_files_inside() {
        let (dir, store) = library(&["a.txt"]);
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(store.recordings_dir(), &link).unwrap();
        let bundle = build(&store, &link.join("a.txt"), Utc::now()).unwrap();
        assert_eq!(bundle.manifest.files[0].relative_path, "Recordings/a.txt");
        assert_eq!(bundle.manifest.files[1].relative_path, "Recordings/a.meta.json");
    }
}
