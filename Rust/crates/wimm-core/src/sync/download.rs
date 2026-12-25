//! What comes from iCloud: which records are new here, what is fetched of them, and what they change.
//!
//! Swift lists the records since `window`, asks for the `unseen` ones, and for each `receive`. If that wants the
//! record's head, `files` says which of its files are needed and `arrived` puts them in place. Everything that was
//! fetched can be out of date when it is here: the receipt says what the note was when it was asked for, and a note
//! that has moved on is left alone. The record is listed again by the next pass.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use uuid::Uuid;

use super::install::{self, Arrived};
use super::ledger::Synced;
use super::merge::{card_date, hand_edit};
use super::upload::{own_file, read_receipt, receipt_text, stop, transfer_line, Head};
use super::{file_at, is_newer, local, meta, scan, CloudError, Entry, Ledger, Listed, Manifest, Role, Status, Summary, Time};
use crate::evidence::{object, Object};
use crate::library::NoteKind;
use crate::store::resolve;
use crate::trash_files::{to_trash, Refusal};
use crate::Store;

/// Builds before 2026-10-20 gave a record the time of its files, not of its upload, so "after the last pass" missed what
/// went up late. This window and the full scans still reach those.
const LOOKBACK: TimeDelta = TimeDelta::days(14);
/// A record now has the time of its upload. The margin is for clocks that differ.
const QUICK_LOOKBACK: TimeDelta = TimeDelta::minutes(10);
/// The tag of a note that nobody compared with its record: no version has it, so an upload looks at the record first.
pub(super) const UNREAD: &str = "unread";

/// A file of the record as CloudKit handed it over, with the fields that stand beside it.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asset {
    /// N of `assetN`.
    pub(crate) index: usize,
    pub(crate) path: PathBuf,
    pub(crate) role: Option<String>,
    pub(crate) name: Option<String>,
    pub(crate) relative: Option<String>,
}

fn done(is_changed: bool) -> Result<Value, String> {
    Ok(json!({"done":{"changed":is_changed}, "log":[]}))
}

// MARK: - Which records

/// The records after `since` are asked for; `null` is all of them. A pass that failed never moved the boundary, so the
/// quick window too reaches back over a long time without a network.
pub(crate) fn window(store: &Store, full: bool, recent: bool, now: Time) -> Result<Value, String> {
    let last = Ledger::with(store, |ledger| Ok(ledger.last_sync_at()))?;
    let lookback = if recent { QUICK_LOOKBACK } else { LOOKBACK };
    let since = last.filter(|_| !full).map(|last| (last - lookback).timestamp_millis());
    Ok(json!({"since":since, "started":now.timestamp_millis()}))
}

/// Every record of the window that began at `started` was taken in. Not to be called after a failure: a record that
/// failed is only listed again while the window covers it.
pub(crate) fn window_done(store: &Store, started: Time) -> Result<Value, String> {
    Ledger::with(store, |ledger| ledger.note_sync(started))?;
    Ok(json!({}))
}

/// The records that this device has something to do with, the newest first: a note just made elsewhere does not wait for
/// a long catch-up.
pub(crate) fn unseen(store: &Store, mut summaries: Vec<Summary>, _now: Time) -> Result<Value, String> {
    summaries.sort_by_key(|summary| std::cmp::Reverse(summary.updated_at));
    // Only the listed ones: mostly there are none, and the ledger holds thousands.
    let known = Ledger::with(store, |ledger| {
        let entries = summaries.iter().filter_map(|summary| ledger.entry(&summary.id));
        Ok(entries.map(|entry| (entry.sync_id.clone(), entry.updated_at)).collect::<HashMap<_, _>>())
    })?;
    let mut on_disk = None;
    let mut notes = Vec::new();
    for summary in summaries {
        match known.get(&summary.id) {
            Some(updated_at) if !is_newer(summary.time(), *updated_at) => continue,
            Some(_) => {}
            // Deleted before it ever came here.
            None if summary.is_deleted => continue,
            None => {
                let on_disk = on_disk.get_or_insert_with(|| meta::ids_on_disk(store));
                if let Some(file) = on_disk.get(&summary.id) {
                    // Its entry was lost. The files here are not replaced on that account.
                    let is_split_off = meta::is_split_off(file);
                    adopt(store, &summary, file, is_split_off)?;
                    if !is_split_off {
                        continue;
                    }
                }
            }
        }
        notes.push(summary);
    }
    Ok(json!({"notes":notes}))
}

/// Every device made a split-off note itself, so it has a record only because it was changed elsewhere: that is taken in
/// now. Until then it is dated 1970, so that a download that fails is tried again.
fn adopt(store: &Store, summary: &Summary, file: &Path, is_split_off: bool) -> Result<(), String> {
    let never = DateTime::UNIX_EPOCH;
    let updated_at = if is_split_off { never } else { summary.time() };
    let entry = Entry {
        cloud_change_tag: Some(UNREAD.into()),
        local_modified_at: is_split_off.then_some(never),
        ..Entry::new(&summary.id, &store.relative_path(file), Status::Downloaded, updated_at)
    };
    Ok(Ledger::with(store, |ledger| match ledger.entry(&summary.id) {
        Some(_) => Ok(()),
        None => ledger.downloaded(entry),
    })?)
}

/// Whether the ledger is at this version or past it: a pass lists the records long before it comes to the last of them.
fn is_past(entry: &Entry, record: &Summary) -> bool {
    let is_settled = matches!(entry.status, Status::Uploaded | Status::Downloaded);
    record.is_seen(Some(entry)) || (is_settled && is_newer(entry.updated_at, record.time()))
}

// MARK: - One record

/// Takes in one version of a record, for the listing or for an upload or a deletion that met it. A deletion is done here;
/// for anything else the record's head is needed (`files`).
pub(crate) fn receive(store: &Store, summary: &Summary, now: Time) -> Result<Value, String> {
    let id = &summary.id;
    let entry = Ledger::with(store, |ledger| Ok(ledger.entry(id).cloned()))?;
    if entry.as_ref().is_some_and(|entry| is_past(entry, summary)) {
        return done(false);
    }
    if !summary.is_deleted {
        return Ok(json!({"fetch_head":true}));
    }
    // A deletion of a note that was never here changes nothing.
    let Some(entry) = entry else { return done(false) };
    let file = file_at(store, &entry.local_relative_path);
    let relative = store.relative_path(&file);

    // Restored or edited by hand after the deletion, the note stays and goes up again. A transcript or an analysis that
    // this device finished later does not bring it back.
    let is_kept = entry.status != Status::PendingDelete
        && file.exists()
        && scan::is_edited(store, Some(&entry), &file)
        && (is_newer(entry.updated_at, summary.time()) || hand_edit(&file).is_some_and(|edit| is_newer(edit, summary.time())));
    if is_kept {
        let synced = Synced {
            file: &file,
            relative,
            status: Status::PendingUpload,
            tag: summary.tag.clone(),
            updated_at: summary.time(),
            version: entry.local_modified_at,
            over_delete: false,
        };
        Ledger::with(store, |ledger| ledger.synced(id, synced))?;
        return done(false);
    }

    if file.exists() && !scan::is_owned_by_another(store, &file, id) && !scan::is_in_trash(store, &file) {
        trash(store, &file, now)?;
    }
    let deleted = Entry { cloud_change_tag: summary.tag.clone(), ..Entry::new(id, &relative, Status::Downloaded, summary.time()) };
    Ledger::with(store, |ledger| ledger.downloaded(deleted))?;
    done(true)
}

/// A note that stays although it was deleted elsewhere must not count as deleted: the pass fails, and the next one tries
/// again.
fn trash(store: &Store, file: &Path, now: Time) -> Result<(), String> {
    // Another folder than the library's is not to be touched by a deletion that came from elsewhere.
    let is_in_recordings = file.parent().is_some_and(|folder| resolve(folder) == resolve(&store.recordings_dir()));
    let name = file.file_name().and_then(|name| name.to_str()).filter(|_| is_in_recordings);
    let name = name.ok_or("The deleted note does not lie in Recordings and was left there.")?;
    match to_trash(store, name, local(now)) {
        Ok(_) => Ok(()),
        Err(Refusal::Missing) if !file.exists() => Ok(()),
        Err(_) => Err("The deleted note could not be moved to Trash.".into()),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Question {
    /// The note waits to be deleted here. Was it restored or edited by hand after that?
    Sidecar,
    /// The note itself, to be installed.
    Note,
}

/// The ledger's entry when the record was asked for.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
struct Before {
    relative: String,
    /// Seconds.
    updated_at: i64,
    tag: Option<String>,
    is_delete: bool,
}

impl Before {
    fn of(entry: &Entry) -> Before {
        Before {
            relative: entry.local_relative_path.clone(),
            updated_at: entry.updated_at.timestamp(),
            tag: entry.cloud_change_tag.clone(),
            is_delete: entry.status == Status::PendingDelete,
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct Receipt {
    id: String,
    /// Of the head. What is fetched after it is this version or a later one, which is then listed again.
    updated_at: i64,
    tag: Option<String>,
    manifest: Manifest,
    /// `assetNRelativePath` by N.
    paths: Vec<Option<String>>,
    question: Question,
    /// The numbers of the files that were asked for.
    asked: Vec<usize>,
    before: Option<Before>,
    had_file: bool,
    /// Milliseconds.
    started: i64,
}

impl Receipt {
    fn time(&self) -> Time {
        super::from_millis(self.updated_at)
    }

    fn listed(&self, index: usize) -> Option<&Listed> {
        let path = self.paths.get(index)?.as_ref()?;
        self.manifest.files.iter().find(|file| file.relative_path == *path)
    }

    /// Whether the note is still what it was when the record was asked for.
    fn stands(&self, entry: Option<&Entry>) -> bool {
        entry.map(Before::of) == self.before
    }

    fn ask(mut self, store: &Store, question: Question, entry: Option<&Entry>) -> Value {
        let existing = entry.and_then(|entry| own_file(store, entry));
        // What the manifest does not name is told by the fields beside it.
        let is_needed = |index: &usize| match (self.listed(*index), question) {
            (None, _) => true,
            (Some(file), Question::Sidecar) => file.role == Role::Metadata,
            (Some(file), Question::Note) => !install::reusable(existing.as_deref(), &self.manifest, file),
        };
        self.asked = (0..self.paths.len()).filter(is_needed).collect();
        self.had_file = existing.is_some_and(|file| file.exists());
        self.question = question;
        json!({"fetch":self.asked, "receipt":receipt_text(&self)})
    }

    /// The files that came, by what the manifest says of them. Without its own file or its sidecar a version counts as
    /// not taken in: the next upload would go over it.
    fn files(&self, assets: &[Asset]) -> Result<Vec<(Listed, PathBuf)>, String> {
        for index in &self.asked {
            let is_needed = self.listed(*index).is_some_and(|file| matches!(file.role, Role::Primary | Role::Metadata));
            if is_needed && !assets.iter().any(|asset| asset.index == *index) {
                return Err("Invalid CloudKit payload: a file of the note did not come.".into());
            }
        }
        Ok(assets.iter().map(|asset| (self.described(asset), asset.path.clone())).collect())
    }

    fn described(&self, asset: &Asset) -> Listed {
        let known = self.manifest.files.iter().find(|file| Some(&file.relative_path) == asset.relative.as_ref());
        known.cloned().unwrap_or_else(|| {
            let role = asset.role.as_ref().and_then(|role| serde_json::from_value(json!(role)).ok());
            let file_name = asset.name.clone().unwrap_or_else(|| Uuid::new_v4().to_string());
            Listed {
                role: role.unwrap_or(Role::Other),
                relative_path: asset.relative.clone().unwrap_or_else(|| format!("Recordings/{file_name}")),
                file_name,
                byte_size: size(&asset.path),
                modified_at: self.manifest.updated_at,
            }
        })
    }
}

fn size(file: &Path) -> u64 {
    fs::metadata(file).map_or(0, |file| file.len())
}

/// Which files of the record are to be fetched. A changed sidecar does not bring the whole recording again when it is
/// here already.
pub(crate) fn files(store: &Store, summary: &Summary, head: &Head) -> Result<Value, String> {
    let version = &head.summary;
    if version.is_deleted {
        return Ok(json!({"deleted":true}));
    }
    let id = &summary.id;
    let entry = Ledger::with(store, |ledger| Ok(ledger.entry(id).cloned()))?;
    if entry.as_ref().is_some_and(|entry| is_past(entry, version)) {
        return done(false);
    }
    let mut manifest = head.manifest().ok_or("Invalid CloudKit payload: missing manifestJSON")?;
    // The record's own name counts: the ledger has its entry under that.
    manifest.sync_id = id.clone();
    let before = entry.as_ref().map(Before::of);
    // Deleted here and not sent yet: only a later edit by hand or a restore overrules that.
    let question = if before.as_ref().is_some_and(|before| before.is_delete) { Question::Sidecar } else { Question::Note };
    let receipt = Receipt {
        id: id.clone(),
        updated_at: version.updated_at,
        tag: version.tag.clone(),
        manifest,
        paths: head.assets.clone(),
        question,
        asked: vec![],
        before,
        had_file: false,
        started: Utc::now().timestamp_millis(),
    };
    Ok(receipt.ask(store, question, entry.as_ref()))
}

/// The files that were asked for. `tag` is that of the record that they came with: another one than the head's means that
/// the record was saved in between, and then its manifest says nothing of these files.
pub(crate) fn arrived(store: &Store, receipt: &str, assets: &[Asset], tag: Option<&str>, now: Time) -> Result<Value, String> {
    let receipt: Receipt = read_receipt(receipt)?;
    if receipt.tag.as_deref() != tag {
        return Err("The record changed while its files came down.".into());
    }
    let files = receipt.files(assets)?;
    let entry = Ledger::with(store, |ledger| Ok(ledger.entry(&receipt.id).cloned()))?;
    // Trashed, restored, sent or merged meanwhile.
    if !receipt.stands(entry.as_ref()) {
        return done(false);
    }
    match (receipt.question, &entry) {
        (Question::Sidecar, Some(entry)) => over_delete(store, receipt, &files, entry),
        _ => installed(store, receipt, files, entry.as_ref(), now),
    }
}

/// `entry` waits to be deleted.
fn over_delete(store: &Store, receipt: Receipt, files: &[(Listed, PathBuf)], entry: &Entry) -> Result<Value, String> {
    let sidecar = files.iter().find(|(file, _)| file.role == Role::Metadata);
    let sidecar = match sidecar {
        Some((_, path)) => fs::read(path).map_err(|error| format!("The record's sidecar could not be read ({error})."))?,
        None => vec![],
    };
    // One that is damaged tells of no edit.
    let sidecar: Object = serde_json::from_slice(&sidecar).unwrap_or_default();
    let card = object(&sidecar, "noteCard").and_then(|card| card_date(card.get("refined_edited_at")));
    let typed = receipt.manifest.files.iter().find(|file| {
        file.role == Role::Primary && NoteKind::of(Path::new(&file.file_name)) == NoteKind::Text
    });
    let edited = card.max(card_date(sidecar.get("restoredAt"))).max(typed.map(|file| file.modified_at));
    if edited.is_some_and(|edited| is_newer(edited, entry.updated_at)) {
        return Ok(receipt.ask(store, Question::Note, Some(entry)));
    }
    // This version was looked at: the deletion goes over it.
    let file = file_at(store, &entry.local_relative_path);
    let synced = Synced {
        file: &file,
        relative: store.relative_path(&file),
        status: Status::PendingUpload,
        tag: receipt.tag.clone(),
        updated_at: receipt.time(),
        version: entry.local_modified_at,
        over_delete: false,
    };
    Ledger::with(store, |ledger| match receipt.stands(ledger.entry(&receipt.id)) {
        true => ledger.synced(&receipt.id, synced),
        false => Ok(()),
    })?;
    done(false)
}

fn installed(
    store: &Store, receipt: Receipt, files: Vec<(Listed, PathBuf)>, entry: Option<&Entry>, now: Time,
) -> Result<Value, String> {
    // Another record's file stays: this note gets a place beside it.
    let existing = entry.and_then(|entry| own_file(store, entry));
    if receipt.had_file && !existing.as_ref().is_some_and(|file| file.exists()) {
        // On its way to Trash. The deletion is queued in a moment.
        return done(false);
    }
    let is_edited = existing.as_ref().is_some_and(|file| scan::is_edited(store, entry, file));
    let came: Vec<(Role, u64)> = files.iter().map(|(file, path)| (file.role, size(path))).collect();
    let skipped = receipt.manifest.files.len().saturating_sub(files.len());
    let arrived = Arrived { manifest: receipt.manifest.clone(), files };
    let installed = install::install(store, &arrived, existing.as_deref(), is_edited, now)?;
    let must_send = is_edited || installed.kept_local;

    let synced = Synced {
        file: &installed.file,
        relative: store.relative_path(&installed.file),
        status: if must_send { Status::PendingUpload } else { Status::Downloaded },
        tag: receipt.tag.clone(),
        // The record's own time: the next listing is compared with it.
        updated_at: receipt.time(),
        version: installed.version,
        over_delete: receipt.before.as_ref().is_some_and(|before| before.is_delete),
    };
    Ledger::with(store, |ledger| {
        // One that was deleted a second time meanwhile stays deleted.
        let over_delete = synced.over_delete && receipt.stands(ledger.entry(&receipt.id));
        ledger.synced(&receipt.id, Synced { over_delete, ..synced })
    })?;

    let mut log = installed.log;
    // From the upload elsewhere to the arrival here: the delay that the user feels.
    let lag = ((now.timestamp_millis() - receipt.updated_at) as f64 / 1000.0).round() as i64;
    let extra = format!("lag={lag}{}", if must_send { " merged" } else { "" });
    log.push(transfer_line("downloaded", &receipt.id, &came, skipped, receipt.started, now, &extra));
    Ok(json!({"done":{"changed":true, "file":installed.file}, "log":log}))
}

/// A record (`id`) or the listing of them could not be had. The window must stay where it is.
pub(crate) fn failed(store: &Store, id: Option<&str>, error: &CloudError, now: Time) -> Result<Value, String> {
    let stop = stop(store, error, now);
    let mut log = Vec::new();
    // Whoever asked for the listing gets its error and tells of it.
    if let Some(id) = id {
        log.push(format!("[CloudSync] download {id} failed: {}", error.text));
        if let Some(wait) = &stop {
            log.push(format!(
                "[CloudSync] download pass stopped: CloudKit throttled or network lost; the rest waits for the next sync{wait}"
            ));
        }
    }
    Ok(json!({"stops":stop.is_some(), "awaits_network":error.is_network_loss(), "log":log}))
}

#[cfg(test)]
pub(super) mod parity;
#[cfg(test)]
mod tests;
