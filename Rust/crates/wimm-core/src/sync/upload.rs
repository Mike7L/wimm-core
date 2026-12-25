//! What goes to iCloud: which notes and deletions wait, what is written into a record, and what the ledger keeps of
//! the answer.
//!
//! Swift asks in this order: `outbox`, and for each note `ready`, then the record's bookkeeping fields from CloudKit
//! (`Head`), `plan`, the save, `sent`. A record that holds a version not taken in yet is `changed`: it is downloaded
//! first and the note planned anew. The save itself must be refused when the record changed since its head was read.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use chrono::{DateTime, TimeDelta};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::bundle::{self, Bundle, Unbuilt};
use super::download::UNREAD;
use super::ledger::{Fault, Synced};
use super::{file_at, handoff, meta, scan, CloudError, Entry, Ledger, Listed, Manifest, Role, Status, Summary, Time};
use crate::identity::iso8601;
use crate::letters::nfc;
use crate::registry_edit::pretty;
use crate::sidecar::lock_existing;
use crate::store::sidecar_path;
use crate::Store;

/// A record type has at most 256 fields, and every file takes four.
const MOST_ASSETS: usize = 50;

/// The bookkeeping fields of the record that is in iCloud now.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Head {
    pub(crate) summary: Summary,
    /// `manifestJSON`.
    pub(crate) manifest: Option<String>,
    /// `assetNRelativePath` by N, as many as the record's `assetCount` says. Fields beyond that are left from a time
    /// when the note had more files.
    pub(crate) assets: Vec<Option<String>>,
}

impl Head {
    pub(super) fn manifest(&self) -> Option<Manifest> {
        serde_json::from_str(self.manifest.as_deref()?).ok()
    }
}

#[derive(Debug, Default, Serialize)]
pub(crate) struct Fields {
    pub(crate) texts: BTreeMap<String, String>,
    pub(crate) numbers: BTreeMap<String, i64>,
    /// Milliseconds.
    pub(crate) times: BTreeMap<String, i64>,
}

#[derive(Debug, Serialize)]
pub(crate) struct Asset {
    pub(crate) key: String,
    pub(crate) path: String,
}

/// Exactly what is set on the record. Its other fields stay as they are.
#[derive(Debug, Serialize)]
pub(crate) struct Plan {
    pub(crate) fields: Fields,
    pub(crate) assets: Vec<Asset>,
    /// Comes back unread when the save is through (`Receipt`).
    pub(crate) receipt: String,
    pub(crate) log: Vec<String>,
}

#[derive(Debug)]
pub(crate) enum Planned {
    Save(Plan),
    /// The record holds this version, and the files here do not.
    Changed(Summary),
}

/// What was sent, for the ledger or a hand-off and for the log.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Receipt {
    pub(crate) id: String,
    pub(crate) relative: String,
    /// Of the files that were sent, exactly: seconds and nanoseconds.
    version: Option<(i64, u32)>,
    /// The time that the record got, in seconds.
    updated_at: i64,
    files: Vec<(Role, u64)>,
    skipped: usize,
    /// Milliseconds.
    started: i64,
    is_new: bool,
}

impl Receipt {
    pub(crate) fn read(text: &str) -> Result<Receipt, String> {
        read_receipt(text)
    }

    pub(crate) fn version(&self) -> Option<Time> {
        self.version.and_then(|(seconds, nanos)| DateTime::from_timestamp(seconds, nanos))
    }

    pub(crate) fn updated_at(&self) -> Time {
        DateTime::from_timestamp(self.updated_at, 0).unwrap_or_default()
    }

    /// `extra` ends the line; without it, it says whether the note was new in iCloud.
    pub(crate) fn line(&self, extra: Option<&str>, now: Time) -> String {
        let kind = if self.is_new { "new" } else { "update" };
        transfer_line("uploaded", &self.id, &self.files, self.skipped, self.started, now, extra.unwrap_or(kind))
    }
}

pub(super) fn read_receipt<T: DeserializeOwned>(text: &str) -> Result<T, String> {
    serde_json::from_str(text).map_err(|_| "The receipt is not one of this build.".into())
}

pub(super) fn receipt_text(receipt: &impl Serialize) -> String {
    json!(receipt).to_string()
}

/// One line for a note that went up or came down, to see how long notes take between devices. `files` are those that
/// were transferred, `skipped` were the same on the other side.
pub(super) fn transfer_line(
    verb: &str, id: &str, files: &[(Role, u64)], skipped: usize, started: i64, now: Time, extra: &str,
) -> String {
    let named = [
        (Role::Metadata, "sidecar"), (Role::Primary, "original"), (Role::Mini, "mini"), (Role::Screenshot, "screenshot"),
        (Role::Attachment, "attachment"), (Role::Other, "other"),
    ];
    let counted = named.into_iter().filter_map(|(role, name)| match files.iter().filter(|(known, _)| *known == role).count() {
        0 => None,
        1 => Some(name.to_string()),
        count => Some(format!("{name}×{count}")),
    });
    let sent = Some(counted.collect::<Vec<_>>().join("+")).filter(|sent| !sent.is_empty()).unwrap_or_else(|| "none".into());
    let bytes: u64 = files.iter().map(|(_, bytes)| bytes).sum();
    let seconds = (now.timestamp_millis() - started).max(0) as f64 / 1000.0;
    format!("[CloudSync] {verb} {id} sent={sent} files={} bytes={bytes} skipped={skipped} seconds={seconds:.1} {extra}", files.len())
}

// MARK: - The record

/// Whole seconds, always later than the version it replaces, whatever the clock here says.
fn stamp(now: Time, over: Option<Time>) -> Time {
    let after = over.map_or(i64::MIN, |over| over.timestamp().saturating_add(1));
    DateTime::from_timestamp(now.timestamp().max(after), 0).unwrap_or(now)
}

/// `seen` is what the ledger knows of the record; `None` for a note that must be new in iCloud. `head` is `None` when
/// there is no record.
pub(crate) fn save_plan(
    store: &Store, file: &Path, seen: Option<&Entry>, head: Option<&Head>, now: Time,
) -> Result<Planned, Unbuilt> {
    let bundle = bundle::build(store, file, now)?;
    let id = &bundle.manifest.sync_id;
    // Another record's file under this id would replace this record's note.
    if seen.is_some_and(|entry| entry.sync_id != *id) {
        return Err(Unbuilt::NotSaved("The file belongs to another record.".into()));
    }
    if let Some(head) = head.filter(|head| !head.summary.is_seen(seen)) {
        return Ok(Planned::Changed(head.summary.clone()));
    }
    Ok(Planned::Save(filled(store, file, &bundle, seen, head, now)))
}

/// `bundle` holds the files of the note `file`.
fn filled(store: &Store, file: &Path, bundle: &Bundle, seen: Option<&Entry>, head: Option<&Head>, now: Time) -> Plan {
    let manifest = &bundle.manifest;
    let id = &manifest.sync_id;
    // The time of the upload, not of the files: other devices ask for what was updated since they last did, and an old
    // file sent today is new today. It is also what a later version is told by.
    let updated_at = stamp(now, head.map(|head| head.summary.time()));
    let kept = prioritized(&manifest.files);
    let mut fields = Fields::default();
    let mut text = |key: &str, value: &str| fields.texts.insert(key.into(), value.into());
    text("syncId", id);
    text("prefix", &manifest.filename_prefix);
    text("originDeviceId", &manifest.origin_device_id);
    text("manifestJSON", &pretty(&json!(manifest), 0).replace('/', "\\/"));
    let mut log = Vec::new();
    let is_cut = kept.len() < manifest.files.len();
    if is_cut {
        log.push(format!("[CloudSync] {id}: uploading {}/{} files (CloudKit field limit)", kept.len(), manifest.files.len()));
    }
    for (key, number) in [
        ("schemaVersion", manifest.schema_version), ("isDeleted", manifest.is_deleted.into()),
        ("assetCount", kept.len() as i64), ("assetTruncated", is_cut.into()),
    ] {
        fields.numbers.insert(key.into(), number);
    }
    fields.times.insert("createdAt".into(), manifest.created_at.timestamp_millis());
    fields.times.insert("updatedAt".into(), updated_at.timestamp_millis());

    let previous = head.and_then(Head::manifest).map(|manifest| manifest.files).unwrap_or_default();
    let (mut assets, mut sent) = (Vec::new(), Vec::new());
    for (number, index) in kept.into_iter().enumerate() {
        let file = &manifest.files[index];
        let place = head.and_then(|head| head.assets.get(number)?.as_ref());
        // A recording must not go up again with every change of its sidecar.
        let is_there = place.is_some_and(|path| nfc(path) == nfc(&file.relative_path)) && is_unchanged(file, &previous);
        let key = format!("asset{number}");
        // Also when only an accent is spelled differently: a device finds the file in the manifest by its exact path, and
        // one that it does not find is fetched every time, and dated like the whole note.
        if !is_there || place != Some(&file.relative_path) {
            for (field, value) in [("Role", role_name(file.role)), ("Name", &file.file_name), ("RelativePath", &file.relative_path)] {
                fields.texts.insert(format!("{key}{field}"), value.into());
            }
        }
        if is_there {
            continue;
        }
        assets.push(Asset { key, path: bundle.paths[index].to_string_lossy().into_owned() });
        sent.push((file.role, file.byte_size));
    }
    let receipt = Receipt {
        id: id.clone(),
        relative: store.relative_path(file),
        version: bundle.version().map(|version| (version.timestamp(), version.timestamp_subsec_nanos())),
        updated_at: updated_at.timestamp(),
        skipped: manifest.files.len() - sent.len(),
        files: sent,
        started: now.timestamp_millis(),
        is_new: seen.is_none_or(|entry| entry.cloud_change_tag.is_none()),
    };
    Plan { fields, assets, receipt: receipt_text(&receipt), log }
}

fn role_name(role: Role) -> &'static str {
    match role {
        Role::Primary => "primary",
        Role::Metadata => "metadata",
        Role::Attachment => "attachment",
        Role::Screenshot => "screenshot",
        Role::Mini => "mini",
        Role::Other => "other",
    }
}

/// The files that get a place in the record, by index. All of them where they fit, and else those that matter most: the
/// manifest still names every one.
fn prioritized(files: &[Listed]) -> Vec<usize> {
    let mut order: Vec<usize> = (0..files.len()).collect();
    if files.len() > MOST_ASSETS {
        order.sort_by_key(|index| match files[*index].role {
            Role::Primary => 0,
            Role::Metadata => 1,
            Role::Mini => 2,
            Role::Screenshot => 3,
            Role::Attachment => 4,
            Role::Other => 5,
        });
        order.truncate(MOST_ASSETS);
    }
    order
}

/// The sidecar always goes: it is what changes.
fn is_unchanged(file: &Listed, previous: &[Listed]) -> bool {
    // Another device may spell an accent in the name differently.
    let old = previous.iter().find(|old| nfc(&old.relative_path) == nfc(&file.relative_path));
    file.role != Role::Metadata
        && old.is_some_and(|old| old.byte_size == file.byte_size && old.modified_at.timestamp() == file.modified_at.timestamp())
}

// MARK: - A pass

/// What waits to be sent. Nothing at all, deletions included, while CloudKit wants to be left alone.
pub(crate) fn outbox(store: &Store, now: Time) -> Result<Value, String> {
    let (mut deletes, mut notes) = Ledger::with(store, |ledger| {
        let of = |is_wanted: fn(&Entry) -> bool| -> Vec<Entry> { ledger.entries().filter(|entry| is_wanted(entry)).cloned().collect() };
        Ok((of(|entry| entry.status == Status::PendingDelete), of(Entry::waits)))
    })?;
    if let Some(until) = handoff::throttled_until(store, now) {
        let wait = whole_seconds((until - now).as_seconds_f64());
        let line = format!("[CloudSync] upload pass skipped: CloudKit asked to retry in {wait} s");
        return Ok(json!({"wait":wait, "deletes":[], "notes":[], "log":[line]}));
    }
    deletes.sort_by_key(|entry| entry.updated_at);
    // A note just made goes first, and what failed before comes last: a backlog never delays it.
    notes.sort_by_key(|entry| (entry.status == Status::Failed, std::cmp::Reverse(entry.updated_at)));
    let ids = |entries: Vec<Entry>| entries.into_iter().map(|entry| entry.sync_id).collect::<Vec<_>>();
    Ok(json!({"wait":null, "deletes":ids(deletes), "notes":ids(notes), "log":[]}))
}

fn whole_seconds(seconds: f64) -> i64 {
    seconds.ceil() as i64
}

fn waiting(store: &Store, id: &str) -> Result<Option<Entry>, Fault> {
    Ledger::with(store, |ledger| Ok(ledger.entry(id).filter(|entry| entry.waits()).cloned()))
}

/// Only if nothing happened to the note since `entry` was read: a deletion is not undone by a pass that is behind.
fn while_as_read(store: &Store, entry: &Entry, act: impl FnOnce(&mut Ledger) -> Result<(), Fault>) -> Result<bool, Fault> {
    Ledger::with(store, |ledger| match ledger.entry(&entry.sync_id) == Some(entry) {
        true => act(ledger).map(|()| true),
        false => Ok(false),
    })
}

/// Whether the note can go up now. The outbox was read before the notes ahead of it were sent, so everything is looked
/// at again. `capturing` names what is being recorded: such a file still grows, and goes up when it is finished.
pub(crate) fn ready(store: &Store, id: &str, capturing: &[String]) -> Result<Value, String> {
    let answer = |is_ready: bool, log: Vec<String>| Ok(json!({"is_ready":is_ready, "log":log}));
    let Some(entry) = waiting(store, id)? else { return answer(false, vec![]) };
    let mut file = file_at(store, &entry.local_relative_path);
    if scan::is_in_trash(store, &file) {
        return answer(false, vec![]);
    }
    match scan::standing(store, &entry, &file) {
        scan::Standing::Present => {}
        // The file that the library shows as this note, not its picture or an old name.
        scan::Standing::Moved(note) => {
            let queued = [(id.to_string(), store.relative_path(&note), entry.updated_at)];
            if !while_as_read(store, &entry, |ledger| ledger.enqueue(&queued, &[]))? {
                return answer(false, vec![]);
            }
            file = note;
        }
        // The copy in iCloud stays, and is not downloaded back.
        scan::Standing::Settled => {
            let is_settled = while_as_read(store, &entry, |ledger| ledger.settled(id))?;
            let line = format!("[CloudSync] {id} is gone locally, already in iCloud: stopped retrying");
            return answer(false, is_settled.then_some(line).into_iter().collect());
        }
        // Said once. It waits for `sync prune-failed`, or for its file to come back.
        scan::Standing::Lost if entry.is_missing_file() => return answer(false, vec![]),
        scan::Standing::Lost => {
            let why = Unbuilt::MissingPrimary(file).text();
            let is_noted = while_as_read(store, &entry, |ledger| ledger.failed(id, &why))?;
            let line = format!(
                "[CloudSync] upload {id}: file gone before it reached iCloud; not retried until it is back (sync prune-failed)"
            );
            return answer(false, is_noted.then_some(line).into_iter().collect());
        }
    }
    let is_busy = scan::Capturing(capturing).holds(&file) || scan::is_owned_by_another(store, &file, id);
    answer(!is_busy, vec![])
}

/// `nothing` when the note no longer waits, or cannot be sent as it is; the ledger then holds the reason.
pub(crate) fn plan(store: &Store, id: &str, head: Option<&Head>, now: Time) -> Result<Value, String> {
    let nothing = || Ok(json!({"nothing":true, "log":[]}));
    let Some(mut entry) = waiting(store, id)? else { return nothing() };
    let file = file_at(store, &entry.local_relative_path);
    if file.exists() && meta::id_of(&file).is_none() {
        // The record still has the transcript and the card, so it is merged before an empty sidecar goes over it. The
        // ledger is told first: after a stop the new sidecar would look like any other.
        if head.is_some_and(|head| !head.summary.is_deleted) {
            let unread = Entry { cloud_change_tag: Some(UNREAD.into()), ..entry.clone() };
            if !while_as_read(store, &entry, |ledger| ledger.downloaded(unread.clone()))? {
                return nothing();
            }
            entry = unread;
        }
        // It lost its sidecar. A new id would send it as another note. A refusal here meets `save_plan` too.
        let _ = meta::set(&file, id, now);
    }
    match save_plan(store, &file, Some(&entry), head, now) {
        Ok(Planned::Save(plan)) => Ok(json!({"save":plan})),
        Ok(Planned::Changed(summary)) => {
            Ok(json!({"changed":summary, "log":[format!("[CloudSync] {id} changed in iCloud: merging before the upload")]}))
        }
        Err(unbuilt) => {
            Ledger::with(store, |ledger| ledger.failed(id, &unbuilt.text()))?;
            let line = format!("[CloudSync] upload {id} failed (retry {}): {}", entry.retry_count, scan::in_words(&unbuilt));
            Ok(json!({"nothing":true, "log":if is_worth_a_line(entry.retry_count) { vec![line] } else { vec![] }}))
        }
    }
}

/// `tag` is that of the saved record.
pub(crate) fn sent(store: &Store, receipt: &str, tag: Option<&str>, now: Time) -> Result<Value, String> {
    let receipt = Receipt::read(receipt)?;
    let file = file_at(store, &receipt.relative);
    let synced = Synced {
        file: &file,
        relative: receipt.relative.clone(),
        status: Status::Uploaded,
        tag: tag.map(String::from),
        updated_at: receipt.updated_at(),
        version: receipt.version(),
        over_delete: false,
    };
    Ledger::with(store, |ledger| ledger.synced(&receipt.id, synced))?;
    Ok(json!({"log":[receipt.line(None, now)]}))
}

// MARK: - Deletions

#[derive(Serialize, Deserialize)]
struct DeleteReceipt {
    id: String,
    /// Seconds.
    stamp: i64,
}

/// The deletion gets the time when it goes up: other devices ask for what was updated since they last did, and one sent
/// days later must still be new to them. A version that this device has not looked at is `changed`: a restore or a later
/// edit by hand in it overrules the deletion (`download::receive`), and only then is this asked again.
pub(crate) fn delete_plan(store: &Store, id: &str, head: Option<&Head>, now: Time) -> Result<Value, String> {
    let entry = Ledger::with(store, |ledger| Ok(ledger.entry(id).filter(|entry| entry.status == Status::PendingDelete).cloned()))?;
    let Some(entry) = entry else { return Ok(json!({"nothing":true, "log":[]})) };
    let sent_at = stamp(now.max(entry.updated_at), None);
    if let Some(Head { summary, .. }) = head.filter(|head| !head.summary.is_deleted) {
        // One that was looked at is no news, whatever clock dated it: it would be `changed` again and again.
        let is_news = if summary.tag.is_some() { !summary.is_seen(Some(&entry)) } else { summary.time() >= sent_at };
        if is_news {
            return Ok(json!({"changed":summary, "log":[format!("[CloudSync] {id} changed in iCloud: looked at before its deletion")]}));
        }
    }
    let mut fields = Fields::default();
    fields.texts.insert("syncId".into(), id.into());
    fields.numbers.extend([("isDeleted".into(), 1), ("schemaVersion".into(), 1)]);
    let updated_at = stamp(sent_at, head.map(|head| head.summary.time()));
    fields.times.insert("updatedAt".into(), updated_at.timestamp_millis());
    // The record's own time, which a clock ahead of this one can have moved on: a restore has to be later than that.
    let receipt = receipt_text(&DeleteReceipt { id: id.into(), stamp: updated_at.timestamp() });
    Ok(json!({"save":Plan { fields, assets: vec![], receipt, log: vec![] }}))
}

pub(crate) fn delete_sent(store: &Store, receipt: &str) -> Result<Value, String> {
    let DeleteReceipt { id, stamp } = read_receipt(receipt)?;
    let stamp = DateTime::from_timestamp(stamp, 0).unwrap_or_default();
    Ledger::with(store, |ledger| ledger.delete_sent(&id, stamp))?;
    Ok(json!({"log":[]}))
}

/// The note `trashed_name` of the Trash lived at `original_relative`. Returns whether iCloud has to be told: its note id
/// alone does not say that there is a record.
pub(crate) fn trashed(store: &Store, trashed_name: &str, original_relative: &str, now: Time) -> Result<bool, String> {
    let Some(known) = meta::sync_id(store, &store.trash_dir().join(trashed_name)) else { return Ok(false) };
    // An extension may have sent the note, or be sending it, before the ledger knows of it.
    let is_sent = known.is_explicit || handoff::waits_for(store, &known.id);
    let note = [(known.id, original_relative.to_string())];
    Ok(Ledger::with(store, |ledger| {
        let is_known = is_sent || ledger.entry(&note[0].0).is_some();
        if is_known {
            ledger.delete(&note, now)?;
        }
        Ok(is_known)
    })?)
}

/// The note `name` came back from the Trash and goes up again. Returns whether it is queued.
pub(crate) fn restored(store: &Store, name: &str, now: Time) -> Result<bool, String> {
    let file = store.recordings_dir().join(name);
    let Some(id) = meta::id_of(&file) else { return Ok(false) };
    // Another device may still have a deletion of this note queued: this overrules it there.
    let sidecar = sidecar_path(&file);
    if let Ok(locked) = lock_existing(&file, &sidecar) {
        let mut fields = locked.fields.clone();
        fields.insert("restoredAt".into(), json!(iso8601(now)));
        // Without it the note goes up all the same.
        let _ = locked.store(fields);
    }
    Ledger::with(store, |ledger| ledger.restored(&id, &store.relative_path(&file), now))?;
    Ok(true)
}

// MARK: - What went wrong

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Step {
    Note,
    Delete,
}

/// A failure that repeats with every pass is told of at retries 0, 1, 2, 4, 8 and so on.
fn is_worth_a_line(retries: i64) -> bool {
    retries <= 0 || retries & (retries - 1) == 0
}

/// Whether the next request would fail too, with the end of the line that says so. The time that CloudKit asked for is
/// written down, for the extensions and for the next pass.
pub(super) fn stop(store: &Store, error: &CloudError, now: Time) -> Option<String> {
    if !error.stops_the_pass() {
        return None;
    }
    let Some(seconds) = error.wait() else { return Some(String::new()) };
    handoff::note_throttle(store, now + TimeDelta::milliseconds((seconds * 1000.0).ceil() as i64));
    Some(format!(", retry after {} s", whole_seconds(seconds)))
}

/// iCloud did not take a note or a deletion. It stays queued.
pub(crate) fn failed(store: &Store, id: &str, step: Step, error: &CloudError, now: Time) -> Result<Value, String> {
    // Before the ledger is written: a wait counts also when that fails.
    let stop = stop(store, error, now);
    let (retries, waiting) = Ledger::with(store, |ledger| {
        let retries = ledger.entry(id).map_or(0, |entry| entry.retry_count);
        match step {
            Step::Note => ledger.failed(id, &error.text)?,
            Step::Delete => ledger.delete_failed(id, &error.text)?,
        }
        Ok((retries, ledger.entries().filter(|entry| entry.waits()).count()))
    })?;
    let mut log = Vec::new();
    // A full iCloud refuses every note alike. A deletion needs no room there.
    let is_full = step == Step::Note && error.code == Some(super::code::QUOTA_EXCEEDED);
    if is_full {
        log.push(format!("[CloudSync] iCloud storage is full (Quota Exceeded): {waiting} note(s) wait, first {id}"));
    } else if step == Step::Delete {
        log.push(format!("[CloudSync] tombstone {id} failed: {}", error.text));
    } else if is_worth_a_line(retries) {
        log.push(format!("[CloudSync] upload {id} failed (retry {retries}): {}", error.text));
    }
    if let Some(wait) = &stop {
        log.push(format!(
            "[CloudSync] upload pass stopped: CloudKit throttled or network lost; {waiting} note(s) in the queue wait{wait}"
        ));
    }
    Ok(json!({"stops":is_full || stop.is_some(), "awaits_network":error.is_network_loss(), "log":log}))
}

/// The note's file as the ledger knows it. Old ledgers can name one file for two records: the other one's is not it.
pub(super) fn own_file(store: &Store, entry: &Entry) -> Option<PathBuf> {
    Some(file_at(store, &entry.local_relative_path)).filter(|file| !scan::is_owned_by_another(store, file, &entry.sync_id))
}

#[cfg(test)]
mod parity;
#[cfg(test)]
mod tests;
