//! Immutable messages. Only Mac publishes notes. The mirror is never a write target.
use crate::{library::stable_id, markdown, Note, NoteKind, RecordingIdentity, Store};
use anyhow::{ensure, Result};
use chrono::{DateTime, FixedOffset, Local};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Message {
    version: u8,
    id: String,
    created_at: String,
    title: String,
    markdown: String,
    source: String,
}

pub struct Saved {
    pub id: String,
    pub path: PathBuf,
    pub queued: bool,
}

pub(crate) fn directory(store: &Store) -> Result<Option<PathBuf>> {
    if let Some(raw) = std::env::var_os("WIMM_OUTBOX_DIR") {
        let path = PathBuf::from(raw);
        ensure!(path.is_absolute(), "WIMM_OUTBOX_DIR must be absolute");
        return Ok(Some(path));
    }
    Ok(store.base_dir().join(".wimm-outbox").try_exists()?.then(|| store.base_dir().join("Outbox")))
}

fn durable(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = fs::File::create_new(path)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    Ok(())
}

pub fn create(store: &Store, title: &str, body: &str, source: &str, date: DateTime<Local>) -> Result<Saved> {
    let Some(dir) = directory(store)? else {
        let path = markdown::save(store, title, body, source, date)?;
        return Ok(Saved { id: stable_id(store, &path), path, queued: false });
    };
    markdown::validate(title, body)?;
    let identity = RecordingIdentity::at(date);
    let msg = Message {
        version: 1,
        id: identity.id.to_string(),
        created_at: date.to_rfc3339(),
        title: title.trim().into(),
        markdown: body.into(),
        source: source.into(),
    };
    fs::create_dir_all(&dir)?;
    ensure!(
        !dir.canonicalize()?
            .starts_with(store.recordings_dir().canonicalize().unwrap_or(store.recordings_dir())),
        "Outbox must be outside Recordings"
    );
    let path = dir.join(format!("{}.json", msg.id));
    let tmp = path.with_extension("tmp");
    durable(&tmp, &serde_json::to_vec(&msg)?)?;
    fs::rename(tmp, &path)?;
    Ok(Saved {
        id: stable_id(store, &store.recordings_dir().join(identity.file_name("md", 32))),
        path,
        queued: true,
    })
}

impl Message {
    fn read(path: &Path) -> Result<(Self, RecordingIdentity, String)> {
        let meta = fs::symlink_metadata(path)?;
        ensure!(meta.is_file() && meta.len() < 6_100_000, "invalid message file");
        let msg: Self = serde_json::from_slice(&fs::read(path)?)?;
        let id = Uuid::parse_str(&msg.id)?;
        ensure!(
            msg.version == 1 && msg.id == id.to_string() && path.file_stem() == Some(msg.id.as_ref()),
            "invalid version or UUID"
        );
        ensure!(matches!(msg.source.as_str(), "cli" | "agent-discussion"), "invalid source");
        markdown::validate(&msg.title, &msg.markdown)?;
        let date: DateTime<FixedOffset> = DateTime::parse_from_rfc3339(&msg.created_at)?;
        // Keep the producer's wall clock in the filename so Swift's path ID survives delivery.
        let name = format!(
            "Wimm_{}_{}.md",
            date.format("%Y-%m-%d_%H-%M-%S"),
            id.simple().to_string().to_uppercase()
        );
        Ok((msg, RecordingIdentity { id, created_at: date.with_timezone(&Local) }, name))
    }
}

fn messages(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        if path.extension() == Some("json".as_ref()) {
            paths.push(path);
        }
    }
    Ok(paths)
}

pub fn pending(store: &Store) -> Result<Vec<Note>> {
    let Some(dir) = directory(store)? else { return Ok(vec![]) };
    if !dir.try_exists()? {
        return Ok(vec![]);
    }
    let mut notes = Vec::new();
    for path in messages(&dir)? {
        let (msg, identity, file_name) = match Message::read(&path) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("Skipping {}: {e}", path.display());
                continue;
            }
        };
        let date = identity.created_at;
        notes.push(Note {
            id: stable_id(store, &store.recordings_dir().join(&file_name)),
            path,
            file_name,
            kind: NoteKind::Text,
            date,
            updated: date,
            title: Some(msg.title),
            text: msg.markdown.trim().into(),
            recording_id: Some(identity.uuid_string()),
            summary: None,
            live_text: None,
            ocr_text: None,
            duration: None,
            speech: None,
            device: None,
            audio_input: None,
            location: None,
        });
    }
    Ok(notes)
}

#[cfg(target_os = "macos")]
mod pull {
    use super::*;
    use crate::store::sidecar_path;
    use sha2::{Digest, Sha256};
    use std::{ffi::CString, os::unix::ffi::OsStrExt};

    fn publish(from: &Path, to: &Path) -> Result<()> {
        let a = CString::new(from.as_os_str().as_bytes())?;
        let b = CString::new(to.as_os_str().as_bytes())?;
        // SAFETY: both C strings live through the call. Never replace a Studio file.
        if unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_EXCL) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }

    fn import_one(store: &Store, path: &Path, root: &Path) -> Result<()> {
        let (msg, identity, name) = Message::read(path)?;
        let receipt = root.join(&msg.id);
        let target = store.recordings_dir().join(&name);
        let digest = Sha256::digest(serde_json::to_vec(&msg)?);
        if !receipt.try_exists()? {
            ensure!(!target.try_exists()? && !sidecar_path(&target).try_exists()?, "destination occupied");
            let stage = root.join(format!(".{}", Uuid::new_v4()));
            fs::create_dir(&stage)?;
            let body = stage.join(&name);
            durable(&stage.join("sha256"), &digest)?;
            durable(&body, msg.markdown.as_bytes())?;
            markdown::stamp(&body, &msg.title, &format!("vic/{}", msg.source), &identity)?;
            fs::File::open(sidecar_path(&body))?.sync_all()?;
            publish(&stage, &receipt)?;
        }
        ensure!(fs::read(receipt.join("sha256"))? == digest[..], "UUID reused with different content");
        // Each atomic move consumes its source. An empty receipt (except for
        // the hash) proves delivery even after a crash, edit or Studio deletion.
        let body = receipt.join(name);
        let meta = sidecar_path(&body);
        if meta.try_exists()? {
            ensure!(!target.try_exists()?, "destination occupied");
            publish(&meta, &sidecar_path(&target))?;
        }
        if body.try_exists()? {
            ensure!(
                crate::sidecar::read(&sidecar_path(&target)).and_then(|m| m.get("recordingId").cloned())
                    == Some(identity.uuid_string().into()),
                "missing or conflicting sidecar"
            );
            publish(&body, &target)?;
        }
        Ok(())
    }

    pub fn import(store: &Store, dir: &Path) -> Result<Vec<String>> {
        ensure!(directory(store)?.is_none(), "cannot import into a mirror");
        store.ensure_dirs()?;
        let root = store.base_dir().join("Import/receipts");
        fs::create_dir_all(&root)?;
        let lock = fs::File::create(root.join(".lock"))?;
        lock.lock()?;
        let mut ack = Vec::new();
        for path in messages(dir)? {
            match import_one(store, &path, &root) {
                Ok(()) => ack.push(path.file_name().unwrap().to_string_lossy().into_owned()),
                Err(e) => eprintln!("Retaining {}: {e:#}", path.display()),
            }
        }
        Ok(ack)
    }
}
#[cfg(target_os = "macos")]
pub use pull::import;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Library;

    #[test]
    fn offline_then_mirrored() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let saved = create(&store, "Заголовок", "body", "cli", Local::now()).unwrap();
        assert!(saved.queued && !store.recordings_dir().exists());
        fs::write(saved.path.with_extension("tmp"), "partial").unwrap();
        let mut library = Library::new(store.clone());
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].id, saved.id);
        let target = store.recordings_dir().join(&notes[0].file_name);
        store.ensure_dirs().unwrap();
        fs::write(target, "Mac edit").unwrap();
        let notes = library.refresh().unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].text, "Mac edit");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn replay_after_interruption_edit_and_deletion() {
        let dir = tempfile::tempdir().unwrap();
        let mirror = Store::at(dir.path());
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let saved = create(&mirror, "Test", "content", "agent-discussion", Local::now()).unwrap();
        let queue = saved.path.parent().unwrap();
        fs::write(queue.join("bad.json"), "{").unwrap();
        let mac = Store::at(dir.path().join("mac"));
        let deliver = || {
            assert_eq!(import(&mac, queue).unwrap(), vec![saved.path.file_name().unwrap().to_str().unwrap()])
        };
        deliver();
        let mut lib = Library::new(mac.clone());
        let note = lib.refresh().unwrap()[0].clone();
        assert_eq!(note.id, saved.id);
        assert_eq!(note.title.as_deref(), Some("Test"));
        let path = &note.path;
        let receipt = mac.base_dir().join("Import/receipts").join(saved.path.file_stem().unwrap());
        fs::rename(path, receipt.join(&note.file_name)).unwrap();
        deliver();
        assert_eq!(fs::read_to_string(path).unwrap(), "content");
        fs::write(path, "edited").unwrap();
        deliver();
        assert_eq!(fs::read_to_string(path).unwrap(), "edited");
        fs::remove_file(path).unwrap();
        fs::remove_file(crate::store::sidecar_path(path)).unwrap();
        deliver();
        assert!(lib.refresh().unwrap().is_empty());
        let mut msg = Message::read(&saved.path).unwrap().0;
        msg.markdown = "replacement".into();
        fs::write(&saved.path, serde_json::to_vec(&msg).unwrap()).unwrap();
        assert!(import(&mac, queue).unwrap().is_empty());
    }
}
