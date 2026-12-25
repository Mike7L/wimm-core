//! Where the library lives and how files in it are named.
//!
//! The layout is the Swift apps' (`StoragePaths` / `FileStore`): notes are files
//! in `<base>/Recordings`, each with a `<name>.meta.json` sidecar beside it.

use std::env;
use std::path::{Path, PathBuf};

/// Overrides the library directory, as in the Swift apps.
pub const BASE_DIR_ENV: &str = "WIMM_BASE_DIR";

/// The library of the Swift apps (Studio, `wimm-cli`), relative to the home directory.
pub const SWIFT_LIBRARY_RELATIVE: &str = "Library/Application Support/Wimm";
/// The default library of this port. Separate on purpose: the real library is
/// used only when `WIMM_BASE_DIR` or `--library` names it.
pub const RUST_LIBRARY_RELATIVE: &str = "Library/Application Support/WimmRust";

pub const AUDIO_EXTENSIONS: &[&str] = &[
    "m4a", "mp3", "wav", "aiff", "aif", "caf", "flac", "aac", "opus", "oga", "ogg",
];
pub const TEXT_EXTENSIONS: &[&str] = &["txt", "md", "markdown"];
pub const IMAGE_EXTENSIONS: &[&str] = &[
    "heic", "heif", "png", "jpg", "jpeg", "gif", "webp", "tiff", "tif", "bmp",
];
/// Everything besides audio that the library lists as a note: Swift's
/// `supportedDocumentExtensions`. Any other file in `Recordings` is not a note.
pub const DOCUMENT_EXTENSIONS: &[&str] = &[
    "pdf", "png", "jpg", "jpeg", "heic", "gif", "webp", "txt", "md", "markdown", "log", "csv", "text", "docx",
    "doc",
];
/// Image types that, named `{base}.<ext>` beside another file of the same base,
/// are its preview or screenshot rather than a note.
pub const PREVIEW_IMAGE_EXTENSIONS: &[&str] = &["heic", "png", "jpg", "jpeg"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Store {
    base: PathBuf,
}

impl Store {
    /// `WIMM_BASE_DIR`, else this port's own library.
    pub fn from_env() -> Store {
        if let Some(raw) = env::var_os(BASE_DIR_ENV) {
            let raw = raw.to_string_lossy();
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                return Store::at(expand_tilde(trimmed));
            }
        }
        Store::at(home_dir().join(RUST_LIBRARY_RELATIVE))
    }

    pub fn at(base: impl Into<PathBuf>) -> Store {
        let base: PathBuf = base.into();
        let base = if base.is_absolute() {
            base
        } else {
            env::current_dir().map(|cwd| cwd.join(&base)).unwrap_or(base)
        };
        // Resolved, so relative paths and note ids do not depend on which
        // spelling of the directory the caller used.
        Store { base: resolve(&base) }
    }

    pub fn base_dir(&self) -> &Path {
        &self.base
    }

    pub fn recordings_dir(&self) -> PathBuf {
        self.base.join("Recordings")
    }

    pub fn trash_dir(&self) -> PathBuf {
        self.base.join("Trash")
    }

    pub fn ensure_dirs(&self) -> std::io::Result<()> {
        std::fs::create_dir_all(self.recordings_dir())?;
        std::fs::create_dir_all(self.trash_dir())
    }

    /// The path stored in sidecars and hashed into note ids: relative to the
    /// library when the file is inside it.
    pub fn relative_path(&self, path: &Path) -> String {
        let raw = match path.strip_prefix(&self.base) {
            Ok(rel) => rel.to_string_lossy().into_owned(),
            Err(_) => path.to_string_lossy().into_owned(),
        };
        if cfg!(windows) {
            raw.replace('\\', "/")
        } else {
            raw
        }
    }

    /// True when this is the library the Swift apps write to.
    pub fn is_swift_library(&self) -> bool {
        let swift = home_dir().join(SWIFT_LIBRARY_RELATIVE);
        self.base == swift.canonicalize().unwrap_or(swift)
    }
}

/// `{base}.meta.json` beside the file; the legacy `{base}.metadata.json` only
/// when it exists and the new one does not.
pub fn sidecar_path(file: &Path) -> PathBuf {
    let dir = file.parent().unwrap_or_else(|| Path::new(""));
    let base = file_base(file);
    let current = dir.join(format!("{base}.meta.json"));
    if current.exists() {
        return current;
    }
    let legacy = dir.join(format!("{base}.metadata.json"));
    if legacy.exists() {
        return legacy;
    }
    current
}

/// File name without its last extension.
pub fn file_base(path: &Path) -> String {
    path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default()
}

pub fn extension_lowercased(path: &Path) -> String {
    path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}

/// Whether the library lists a file with this lower-case extension at all.
pub fn is_listed_extension(ext: &str) -> bool {
    AUDIO_EXTENSIONS.contains(&ext) || DOCUMENT_EXTENSIONS.contains(&ext)
}

/// The note a file name belongs to: `{base}_screenN` and `_mini` / `_micro`
/// copies share their original's base. Another name with `_screen` in it is
/// kept whole. Swift's `FileRepository.canonicalSessionID`.
pub fn session_base(stem: &str) -> &str {
    match stem.rfind("_screen") {
        Some(_) => strip_screen_suffix(stem).unwrap_or(stem),
        None => strip_derived_audio_suffix(stem),
    }
}

/// `{base}_screenN` → `{base}`; `None` for any other name.
fn strip_screen_suffix(stem: &str) -> Option<&str> {
    let index = stem.rfind("_screen")?;
    let digits = &stem[index + "_screen".len()..];
    (!digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit())).then(|| &stem[..index])
}

pub fn is_sidecar_name(name: &str) -> bool {
    name.ends_with(".meta.json") || name.ends_with(".metadata.json")
}

/// Base name of a sidecar file (with `.meta.json` or `.metadata.json` stripped),
/// or `None` when `path` is not a sidecar.
pub fn sidecar_base(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    name.strip_suffix(".meta.json")
        .or_else(|| name.strip_suffix(".metadata.json"))
        .map(|s| s.to_string())
}

/// Strips trailing `_mini` / `_micro` (derived audio tiers), repeatedly.
pub fn strip_derived_audio_suffix(base: &str) -> &str {
    let mut base = base;
    loop {
        if let Some(rest) = base.strip_suffix("_mini") {
            base = rest;
        } else if let Some(rest) = base.strip_suffix("_micro") {
            base = rest;
        } else {
            return base;
        }
    }
}

/// The base a preview-shaped image (`{base}.heic`, `{base}_screenN.heic`) would
/// belong to; `None` when the file is not preview-shaped.
pub fn preview_image_session_base(path: &Path) -> Option<String> {
    if !PREVIEW_IMAGE_EXTENSIONS.contains(&extension_lowercased(path).as_str()) {
        return None;
    }
    let name = file_base(path);
    Some(strip_screen_suffix(&name).unwrap_or(&name).to_string())
}

/// Moves a file, and refuses where something already is.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn move_new(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both C strings live through the call.
    match unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) } {
        0 => Ok(()),
        _ => Err(std::io::Error::last_os_error()),
    }
}

/// `path` with symlinks resolved. A library that does not exist yet resolves
/// through its nearest existing ancestor, so its notes get the same ids before
/// and after the directory is created.
pub(crate) fn resolve(path: &Path) -> PathBuf {
    let mut missing: Vec<&std::ffi::OsStr> = Vec::new();
    let mut existing = path;
    loop {
        if let Ok(resolved) = existing.canonicalize() {
            return missing.iter().rev().fold(resolved, |joined, part| joined.join(part));
        }
        match (existing.parent(), existing.file_name()) {
            (Some(parent), Some(name)) => {
                missing.push(name);
                existing = parent;
            }
            _ => return path.to_path_buf(),
        }
    }
}

pub fn home_dir() -> PathBuf {
    env::var_os("HOME")
        .or_else(|| env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(if cfg!(unix) { "/" } else { "." }))
}

pub fn expand_tilde(path: &str) -> PathBuf {
    if path == "~" {
        home_dir()
    } else if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        home_dir().join(rest)
    } else {
        PathBuf::from(path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relative_path_is_inside_the_library() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let file = store.recordings_dir().join("Wimm_2026-01-02_03-04-05_ABCDEF12.aac");
        assert_eq!(store.relative_path(&file), "Recordings/Wimm_2026-01-02_03-04-05_ABCDEF12.aac");
        assert_eq!(store.relative_path(Path::new("/elsewhere/a.txt")), "/elsewhere/a.txt");
    }

    #[test]
    fn a_missing_library_resolves_like_an_existing_one() {
        let dir = tempfile::tempdir().unwrap();
        let wanted = dir.path().join("not").join("yet");
        let before = Store::at(&wanted);
        std::fs::create_dir_all(&wanted).unwrap();
        assert_eq!(before, Store::at(&wanted));
        assert!(before.base_dir().ends_with("not/yet"));
    }

    #[test]
    fn sidecar_prefers_the_existing_legacy_name() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("note.v2.m4a");
        assert_eq!(sidecar_path(&file), dir.path().join("note.v2.meta.json"));
        std::fs::write(dir.path().join("note.v2.metadata.json"), "{}").unwrap();
        assert_eq!(sidecar_path(&file), dir.path().join("note.v2.metadata.json"));
        std::fs::write(dir.path().join("note.v2.meta.json"), "{}").unwrap();
        assert_eq!(sidecar_path(&file), dir.path().join("note.v2.meta.json"));
    }

    #[test]
    fn derived_names() {
        assert_eq!(strip_derived_audio_suffix("a_micro_mini"), "a");
        assert_eq!(strip_derived_audio_suffix("a_minimal"), "a_minimal");
        assert_eq!(preview_image_session_base(Path::new("x_screen3.heic")).as_deref(), Some("x"));
        assert_eq!(preview_image_session_base(Path::new("x_screen.heic")).as_deref(), Some("x_screen"));
        assert_eq!(preview_image_session_base(Path::new("x.pdf")), None);
    }
}
