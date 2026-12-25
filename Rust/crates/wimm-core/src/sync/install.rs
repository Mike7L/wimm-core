//! A note's record put in its place among the notes here. Each step guards the next: what cannot be read or kept
//! stops the install before anything that it would replace is touched.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, FileTimes};
use std::io;
use std::os::darwin::fs::FileTimesExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use chrono::SecondsFormat;
use serde_json::{json, Value};
use uuid::Uuid;

use super::merge::{self, is_uuid, local_name, portable_name, Typed};
use super::{is_newer, local, meta, Listed, Manifest, Role, Time};
use crate::evidence::Object;
use crate::history;
use crate::identity::RECORDING_ID_KEY;
use crate::letters::nfc;
use crate::library::NoteKind;
use crate::sidecar::{lock_existing, Refusal};
use crate::store::{file_base, sidecar_path};
use crate::Store;

/// A record as CloudKit handed it over.
pub(crate) struct Arrived {
    pub(crate) manifest: Manifest,
    /// The files that were fetched, each with where CloudKit left it.
    pub(crate) files: Vec<(Listed, PathBuf)>,
}

#[derive(Debug)]
pub(crate) struct Installed {
    /// The note's own file.
    pub(crate) file: PathBuf,
    /// A text of this device won, so the note must go up again.
    pub(crate) kept_local: bool,
    /// Of the files right after the install.
    pub(crate) version: Option<Time>,
    pub(crate) log: Vec<String>,
}

/// Whether the note at `existing` holds this file of the record already, so that it need not be fetched. Size alone
/// does not tell: a text can be edited without a change of its length.
pub(crate) fn reusable(existing: Option<&Path>, manifest: &Manifest, file: &Listed) -> bool {
    let Some(existing) = existing.filter(|_| file.role != Role::Metadata) else { return false };
    let name = local_name(file, &merge::remote_base(manifest), &file_base(existing));
    let Some(local) = name.map(|name| existing.with_file_name(name)) else { return false };
    let Ok(there) = fs::symlink_metadata(&local) else { return false };
    let Ok(modified) = there.modified().map(Time::from) else { return false };
    // An installed file has the record's time, so an unchanged one compares equal and one touched here is newer.
    // A typed file is compared whenever the times differ.
    there.len() == file.byte_size
        && !is_newer(file.modified_at, modified)
        && (NoteKind::of(&local) != NoteKind::Text || !is_newer(modified, file.modified_at))
}

/// `existing` is the note's file as the ledger knows it, `is_edited` whether it changed here since the last time that
/// it was the same as the record.
pub(crate) fn install(
    store: &Store, arrived: &Arrived, existing: Option<&Path>, is_edited: bool, now: Time,
) -> Result<Installed, String> {
    let manifest = &arrived.manifest;
    let id = &manifest.sync_id;
    let folder = store.recordings_dir();
    fs::create_dir_all(&folder).map_err(|error| format!("the notes' folder could not be made ({error})"))?;

    // The note's own file may not have been fetched, so names come from the manifest.
    let listed = || manifest.files.iter().chain(arrived.files.iter().map(|(file, _)| file));
    let primary = listed().find(|file| file.role == Role::Primary).ok_or("the record has no primary file")?;
    let remote_base = Some(merge::remote_base(manifest)).filter(|base| !base.is_empty());
    let remote_base = remote_base.unwrap_or_else(|| file_base(Path::new(&primary.file_name)));
    let extension = Path::new(&primary.file_name).extension().map(|extension| extension.to_string_lossy());
    let local_base = free_base(store, &remote_base, extension.as_deref(), id, existing);

    let mut log = Vec::new();
    let own = local_name(primary, &remote_base, &local_base).ok_or("the name of the primary file is not a plain file name")?;
    let file = folder.join(&own);
    let is_typed = NoteKind::of(&file) == NoteKind::Text;
    let name_of = |listed: &Listed| {
        local_name(listed, &remote_base, &local_base).filter(|name| is_its_own(listed.role, name, &own, &local_base))
    };
    let (mut names, mut unsafe_names) = (BTreeMap::new(), BTreeSet::new());
    for listed in listed() {
        match name_of(listed) {
            Some(name) => drop(names.insert(listed.file_name.clone(), name)),
            None => drop(unsafe_names.insert(&listed.file_name)),
        }
    }
    if !unsafe_names.is_empty() {
        log.push(format!("[CloudSync] {id}: skipped {} unsafe file names in the manifest", unsafe_names.len()));
    }
    // `is_edited` was answered a moment ago. What is written from here on is an edit too, also in the note's file: when
    // the record's was not fetched, nobody compares the two.
    let versions_before = [modified(&sidecar_path(&file)), modified(&file)];

    // Read before anything is written: a damaged sidecar changes nothing here.
    let sidecar = arrived.files.iter().find(|(file, _)| file.role == Role::Metadata && name_of(file).is_some());
    let theirs = match sidecar {
        Some((_, path)) => {
            let bytes = fs::read(path).map_err(|error| format!("the record's sidecar could not be read ({error})"))?;
            let Ok(Value::Object(fields)) = serde_json::from_slice(&bytes) else {
                return Err("the record's sidecar is not a JSON object".into());
            };
            merge::remap(fields, &names.into_iter().collect::<Vec<_>>(), id)
        }
        None => Object::new(),
    };

    // The note's own file is put in place last. A note that stands there without its sidecar has no id: after a stop it
    // would count as another one and come a second time.
    let mut own_copy: Option<(&Listed, Ready)> = None;
    let mut attachments = 0;
    for (listed, source) in arrived.files.iter().filter(|(file, _)| file.role != Role::Metadata) {
        let Some(name) = name_of(listed) else { continue };
        let not_saved = |error| format!("a file of the record could not be saved ({error})");
        let target = folder.join(name);
        let ready = Ready::copy(source, &target, manifest.created_at, listed.modified_at).map_err(not_saved)?;
        if target == file {
            own_copy = Some((listed, ready));
            continue;
        }
        ready.put().map_err(not_saved)?;
        attachments += usize::from(listed.role == Role::Attachment);
    }
    if attachments > 0 {
        log.push(format!("[CloudSync] {id}: {attachments} attachments of an older build beside the note"));
    }
    let is_here = file.is_file();
    if own_copy.is_none() && !is_here {
        return Err("the record's primary file did not come, and it is not here".into());
    }
    // Of a typed note that is here already, both texts are looked at under the lock.
    let typed = own_copy.as_ref().filter(|_| is_typed && is_here);
    let typed = typed.map(|(listed, ready)| fs::read(&ready.copy).map(|text| (*listed, text))).transpose();
    let typed = typed.map_err(|error| format!("a file of the record could not be read ({error})"))?;

    let (merged, before, versions) = {
        let path = sidecar_path(&file);
        let note = own_copy.as_ref().filter(|_| !is_here).map_or(&file, |(_, ready)| &ready.copy);
        let locked = lock_existing(note, &path).map_err(refused)?;
        let is_written = [modified(&path), modified(&file)] != versions_before;
        let before = typed.as_ref().map(|_| fs::read(&file)).transpose();
        let before = before.map_err(|error| format!("the note's file could not be read ({error})"))?;
        let both = match (&typed, &before) {
            (Some((listed, theirs)), Some(mine)) => {
                let modified = fs::metadata(&file).and_then(|file| file.modified());
                let modified = modified.map_err(|error| format!("the note's file has no date ({error})"))?;
                Some(Typed { mine, my_time: modified.into(), theirs, their_time: listed.modified_at })
            }
            _ => None,
        };
        let mut merged = merge::note(&locked.fields, &theirs, both, is_typed, is_edited || is_written, now)?;
        merged.kept_local |= is_written;
        merged.sidecar.insert("syncId".into(), json!(id));
        merged.sidecar.insert("syncUpdatedAt".into(), json!(manifest.updated_at.to_rfc3339_opts(SecondsFormat::Millis, true)));
        if is_uuid(id) {
            merged.sidecar.entry(RECORDING_ID_KEY).or_insert_with(|| json!(id));
        }
        // Kept before anything is replaced; when that fails, nothing is.
        for text in &merged.lost {
            let kept = history::keep(store, &own, text, local(now));
            kept.map_err(|error| format!("a text that the record replaces could not be kept ({error})"))?;
        }
        locked.store(std::mem::take(&mut merged.sidecar)).map_err(refused)?;
        // Still under the lock: a later write is not of this version, and goes up.
        (merged, before, [modified(&path), modified(&file)])
    };

    let mut kept_local = merged.kept_local;
    let [sidecar_version, mut own_version] = versions;
    if let Some((_, ready)) = own_copy.filter(|_| !merged.keeps_file) {
        let version = modified(&ready.copy);
        let is_put = match &before {
            Some(seen) => ready.put_over(seen),
            None => ready.put().map(|()| true),
        };
        if is_put.map_err(|error| format!("the note's file could not be put in place ({error})"))? {
            own_version = version;
        } else {
            // It was written in this very moment: the newest text.
            kept_local = true;
        }
    }
    Ok(Installed { version: sidecar_version.max(own_version), file, kept_local, log })
}

/// As `local_version` reads it.
fn modified(file: &Path) -> Option<Time> {
    fs::metadata(file).and_then(|file| file.modified()).ok().map(Time::from)
}

/// Only the note's file and its sidecar are called like them. Any other file under such a name would replace a text
/// without a look at it.
fn is_its_own(role: Role, name: &str, own: &str, base: &str) -> bool {
    let name = nfc(name).to_lowercase();
    let is_taken = [own.to_string(), format!("{base}.meta.json"), format!("{base}.metadata.json")]
        .iter()
        .any(|taken| nfc(taken).to_lowercase() == name);
    matches!(role, Role::Primary | Role::Metadata) || !is_taken
}

fn refused(refusal: Refusal) -> String {
    let why = match refusal {
        Refusal::Missing => "the note is gone",
        Refusal::Locked => "another program may be writing it",
        Refusal::Unreadable => "it cannot be read",
        Refusal::Changed => "it changed meanwhile",
        Refusal::NotSaved => "it could not be saved",
    };
    format!("the note's sidecar was left as it is: {why}")
}

/// The base name for the note's files here. A note keeps the one that it has. A new one gets the record's, or where
/// another note has that, the name with a part of the id.
fn free_base(store: &Store, wanted: &str, extension: Option<&str>, id: &str, existing: Option<&Path>) -> String {
    let wanted = match existing {
        Some(existing) => {
            let known = file_base(existing);
            let portable = portable_name(&known);
            if known == portable || existing.exists() {
                return known;
            }
            portable
        }
        None => portable_name(wanted),
    };
    let folder = store.recordings_dir();
    let primary = |base: &str| folder.join(extension.map_or(base.to_string(), |extension| format!("{base}.{extension}")));
    let is_free = |file: &Path| !file.exists() && !sidecar_path(file).exists();

    let compact: Vec<char> = id.replace('-', "").to_uppercase().chars().collect();
    let token = |length: usize| compact.iter().take(length).collect::<String>();
    let short = token(8);
    // A name that ends in the id already gets more of it.
    let stem = wanted.to_uppercase().ends_with(&format!("_{short}")).then(|| {
        let end = wanted.char_indices().rev().nth(short.chars().count().saturating_sub(1)).map_or(0, |(index, _)| index);
        &wanted[..end]
    });
    let stem = stem.filter(|_| !short.is_empty()).map_or_else(|| format!("{wanted}_"), String::from);
    let mut candidates = vec![wanted.clone()];
    candidates.extend([8, 12, compact.len()].into_iter().filter(|_| !compact.is_empty()).map(|length| format!("{stem}{}", token(length))));
    for base in &candidates {
        let file = primary(base);
        if is_free(&file) || meta::sync_id(store, &file).is_some_and(|known| known.id == id) {
            return base.clone();
        }
    }
    let longest = candidates.pop().unwrap_or(wanted);
    let numbered = (2_u64..).map(|number| format!("{longest}_{number}"));
    numbered.into_iter().find(|base| is_free(&primary(base))).unwrap_or(longest)
}

/// A file beside its place, complete and with its dates. Dropped, it leaves nothing behind.
struct Ready {
    /// Hidden, so that no listing takes it for a note.
    copy: PathBuf,
    target: PathBuf,
}

impl Ready {
    /// The file system makes a clone where it can, so a long recording is neither read nor stored twice.
    fn copy(source: &Path, target: &Path, created: Time, modified: Time) -> io::Result<Ready> {
        let ready = Ready { copy: target.with_file_name(format!(".sync-{}", Uuid::new_v4().simple())), target: target.into() };
        fs::copy(source, &ready.copy)?;
        // CloudKit's own files may be closed to others or to writing.
        let permissions = fs::metadata(target).map_or_else(|_| fs::Permissions::from_mode(0o644), |file| file.permissions());
        fs::set_permissions(&ready.copy, permissions)?;
        let file = File::open(&ready.copy)?;
        let dates = FileTimes::new().set_modified(modified.into());
        // Not every file system keeps when a file was made. The other date decides which text is later.
        if file.set_times(dates.set_created(created.into())).is_err() {
            file.set_times(dates)?;
        }
        file.sync_all()?;
        Ok(ready)
    }

    fn put(self) -> io::Result<()> {
        fs::rename(&self.copy, &self.target)
    }

    /// Only while the place still holds what was `seen` there. Returns whether it did.
    fn put_over(self, seen: &[u8]) -> io::Result<bool> {
        if fs::read(&self.target)? != seen {
            return Ok(false);
        }
        self.put().map(|()| true)
    }
}

impl Drop for Ready {
    fn drop(&mut self) {
        // After `put` there is none.
        let _ = fs::remove_file(&self.copy);
    }
}

#[cfg(test)]
mod tests;
