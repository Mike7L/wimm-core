//! Saves text as a new Markdown note, without a model call. It never updates an
//! existing note: every call creates a file of its own.

use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use chrono::{DateTime, Local};
use serde_json::json;

use crate::identity::{iso8601, RecordingIdentity, CREATED_AT_KEY, FILE_EXTENSION_KEY, RECORDING_ID_KEY};
use crate::sidecar;
use crate::store::{sidecar_path, Store};

pub const MAX_TITLE_BYTES: usize = 1_000;
pub const MAX_MARKDOWN_BYTES: usize = 1_000_000;

/// Writes `<Recordings>/Wimm_<stamp>_<id>.md` with the Markdown verbatim and a
/// sidecar carrying the identity, the title and where the note came from.
pub fn save(
    store: &Store,
    title: &str,
    markdown: &str,
    source: &str,
    date: DateTime<Local>,
) -> Result<PathBuf> {
    validate(title, markdown)?;
    let title = title.trim();
    store.ensure_dirs().context("creating the library directories")?;
    let identity = RecordingIdentity::at(date);
    let file = store.recordings_dir().join(identity.file_name("md", 32));
    // `create_new`: an existing note is never overwritten.
    let mut handle = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&file)
        .with_context(|| format!("creating {}", file.display()))?;
    let written = handle.write_all(markdown.as_bytes()).and_then(|()| handle.sync_all());
    drop(handle);

    let stamped = written.map_err(anyhow::Error::from).and_then(|()| stamp(&file, title, source, &identity));
    if let Err(error) = stamped {
        let _ = std::fs::remove_file(&file);
        return Err(error);
    }
    Ok(file)
}

pub(crate) fn validate(title: &str, markdown: &str) -> Result<()> {
    let title = title.trim();
    if title.is_empty() || markdown.trim().is_empty() {
        bail!("title and markdown must be non-empty");
    }
    if title.len() > MAX_TITLE_BYTES || markdown.len() > MAX_MARKDOWN_BYTES {
        bail!("title exceeds 1,000 bytes or markdown exceeds 1,000,000 bytes");
    }
    Ok(())
}

pub(crate) fn stamp(
    file: &std::path::Path,
    title: &str,
    source: &str,
    identity: &RecordingIdentity,
) -> Result<()> {
    let date = identity.created_at;
    sidecar::mutate(&sidecar_path(file), |metadata| {
        metadata.insert(RECORDING_ID_KEY.into(), json!(identity.uuid_string()));
        metadata.insert(CREATED_AT_KEY.into(), json!(iso8601(date)));
        metadata.insert(FILE_EXTENSION_KEY.into(), json!("md"));
        metadata.insert("title".into(), json!(title));
        metadata.insert("origin".into(), json!({ "source": source }));
        // The file is the body; a second copy here would go stale.
        metadata.insert("document".into(), json!({ "title": title }));
        true
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_the_markdown_verbatim_with_a_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let body = "# Итог\n\n- пункт  \n";
        let file = save(&store, "  Итог разговора ", body, "agent-discussion", Local::now()).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), body);
        assert_eq!(file.extension().unwrap(), "md");
        let meta = sidecar::read(&sidecar_path(&file)).unwrap();
        assert_eq!(meta["title"], "Итог разговора");
        assert_eq!(meta["origin"]["source"], "agent-discussion");
        assert_eq!(meta["document"]["title"], "Итог разговора");
        assert!(meta.get("document").unwrap().get("text").is_none());
    }

    #[test]
    fn refuses_empty_and_oversize_input() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        assert!(save(&store, " ", "text", "cli", Local::now()).is_err());
        assert!(save(&store, "t", " \n", "cli", Local::now()).is_err());
        assert!(save(&store, &"т".repeat(501), "text", "cli", Local::now()).is_err());
        let recordings = store.recordings_dir();
        assert!(!recordings.exists() || std::fs::read_dir(recordings).unwrap().next().is_none());
    }
}
