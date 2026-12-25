//! What this device knows of every note's record in iCloud: `sync/state.json`, and beside it a journal of the changes
//! since that file was written.
//!
//! A change counts once its line is in the journal and on the disk; only then does the memory follow. Now and then the
//! whole ledger is written anew (`checkpoint`) and the journal emptied. The lines are numbered and the ledger says which
//! number it holds, so a stop at any point leaves something that reads as one state or the other. What cannot be read
//! is never taken for an empty ledger: that would send or fetch every note again and bring deleted ones back.

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use chrono::TimeDelta;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use super::{file_at, is_newer, local_version, meta, Time};
use crate::registry_edit::pretty;
use crate::sidecar::write_atomically;
use crate::store::{file_base, preview_image_session_base, resolve};
use crate::Store;

/// So many journal lines, or bytes, and the ledger is written anew.
const FULL_RECORDS: usize = 256;
const FULL_BYTES: u64 = 1_048_576;
/// How far the end of the last pass may be ahead of the one on disk. Well under the ten minutes that a quick pass looks
/// back, and an older one only makes the next pass look further back.
const BOUNDARY_INTERVAL: TimeDelta = TimeDelta::minutes(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Status {
    PendingUpload,
    Uploaded,
    Downloaded,
    Failed,
    /// Deleted here, and iCloud does not know it yet.
    PendingDelete,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Entry {
    pub(crate) sync_id: String,
    /// Where the note lives, or lived before it was deleted. Never its place in Trash.
    pub(crate) local_relative_path: String,
    pub(crate) status: Status,
    /// Of the record's version that the files here hold; of a delete, its own time.
    #[serde(with = "super::whole_seconds")]
    pub(crate) updated_at: Time,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) last_error: Option<String>,
    pub(crate) retry_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) cloud_change_tag: Option<String>,
    /// The version of the files when they last were the same as the record. A later one is an edit made here. Entries of
    /// older builds lack it.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "super::whole_seconds::optional")]
    pub(crate) local_modified_at: Option<Time>,
}

impl Entry {
    pub(crate) fn new(id: &str, relative: &str, status: Status, updated_at: Time) -> Entry {
        Entry {
            sync_id: id.into(),
            local_relative_path: relative.into(),
            status,
            updated_at,
            last_error: None,
            retry_count: 0,
            cloud_change_tag: None,
            local_modified_at: None,
        }
    }

    pub(crate) fn waits(&self) -> bool {
        matches!(self.status, Status::PendingUpload | Status::Failed)
    }

    /// Ledgers of older builds hold the error in this spelling too.
    pub(crate) fn is_missing_file(&self) -> bool {
        self.status == Status::Failed && self.last_error.as_ref().is_some_and(|error| error.starts_with("missingPrimaryFile"))
    }

    fn settle(&mut self) {
        self.last_error = None;
        self.retry_count = 0;
    }

    fn fail(&mut self, error: &str) {
        self.last_error = Some(error.into());
        self.retry_count += 1;
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Fault {
    /// The ledger is damaged or could not be written. After a write that may have gone in half, and for a damaged one,
    /// this stays the answer until the process ends.
    Unreadable(String),
    /// Another program writes it. On iOS there is none.
    #[cfg(not(target_os = "ios"))]
    Busy,
}

impl From<Fault> for String {
    fn from(fault: Fault) -> String {
        match fault {
            Fault::Unreadable(why) => format!("The sync ledger cannot be used: {why}."),
            #[cfg(not(target_os = "ios"))]
            Fault::Busy => "Another program is synchronizing this library.".into(),
        }
    }
}

/// Why the files gave no ledger.
enum Unread {
    Damaged(String),
    /// It could not be opened now, as on an iPhone that was not unlocked since it started.
    Closed(String),
}

fn unsaved(error: io::Error) -> Fault {
    Fault::Unreadable(format!("it was not written ({error})"))
}

/// The files of a note hold this version of its record.
pub(crate) struct Synced<'a> {
    pub(crate) file: &'a Path,
    pub(crate) relative: String,
    pub(crate) status: Status,
    pub(crate) tag: Option<String>,
    pub(crate) updated_at: Time,
    /// Of the files when they were sent or written.
    pub(crate) version: Option<Time>,
    /// Even if the note waits to be deleted.
    pub(crate) over_delete: bool,
}

/// `state.json`.
#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct State {
    entries: BTreeMap<String, Entry>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "super::whole_seconds::optional")]
    last_sync_at: Option<Time>,
    /// The last journal line that is in here. The oldest ledgers had no journal.
    #[serde(skip_serializing_if = "Option::is_none")]
    journal_sequence: Option<u64>,
}

/// A line of the journal.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Change {
    sequence: u64,
    entries: Vec<Entry>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "super::whole_seconds::optional")]
    last_sync_at: Option<Time>,
}

/// Tells one content of a file from another: device, inode, size, time. `None` when there is no file.
type Stamp = Option<(u64, u64, u64, i64, i64)>;

fn stamp(file: &Path) -> Stamp {
    fs::metadata(file).ok().map(|now| (now.dev(), now.ino(), now.size(), now.mtime(), now.mtime_nsec()))
}

pub(crate) struct Ledger {
    /// `sync` in the library.
    folder: PathBuf,
    state: State,
    /// Up to the end of the last whole line. What follows was cut short and counts for nothing.
    journal_bytes: u64,
    journal_records: usize,
    /// The ledger and the journal as this process left or read them; `None` until they could be opened.
    seen: Option<[Stamp; 2]>,
    fault: Option<String>,
    revision: u64,
    /// The end of the last pass, when it is newer than on disk.
    unsaved_boundary: Option<Time>,
    /// The one that this process wrote last.
    saved_boundary: Option<Time>,
    #[cfg(not(target_os = "ios"))]
    lock: Option<File>,
}

static LEDGERS: Mutex<BTreeMap<PathBuf, Arc<Mutex<Ledger>>>> = Mutex::new(BTreeMap::new());

impl Ledger {
    /// The one ledger of a library in this process, read by the first call. `act` must not call this again.
    pub(crate) fn with<T>(store: &Store, act: impl FnOnce(&mut Ledger) -> Result<T, Fault>) -> Result<T, Fault> {
        let base = resolve(store.base_dir());
        let shared = {
            let mut ledgers = LEDGERS.lock().unwrap_or_else(PoisonError::into_inner);
            ledgers.entry(base).or_insert_with_key(|base| Arc::new(Mutex::new(Ledger::at(base)))).clone()
        };
        let mut ledger = shared.lock().unwrap_or_else(PoisonError::into_inner);
        // Until the lock is ours another program may write, and `act` decides by what it reads before its first change.
        if !ledger.is_only_writer() && ledger.seen.is_some_and(|seen| seen != ledger.on_disk()) {
            ledger.read();
        }
        ledger.usable()?;
        act(&mut ledger)
    }

    fn at(base: &Path) -> Ledger {
        Ledger {
            folder: base.join("sync"),
            state: State::default(),
            journal_bytes: 0,
            journal_records: 0,
            seen: None,
            fault: None,
            revision: 0,
            unsaved_boundary: None,
            saved_boundary: None,
            #[cfg(not(target_os = "ios"))]
            lock: None,
        }
    }

    pub(crate) fn entry(&self, id: &str) -> Option<&Entry> {
        self.state.entries.get(id)
    }

    /// In the order of their ids.
    pub(crate) fn entries(&self) -> impl Iterator<Item = &Entry> {
        self.state.entries.values()
    }

    /// Moves with every entry that is added, changed or removed, and not with the end of a pass.
    pub(crate) fn revision(&self) -> u64 {
        self.revision
    }

    pub(crate) fn last_sync_at(&self) -> Option<Time> {
        self.state.last_sync_at
    }

    // MARK: - What happened to a note

    /// Notes to be sent (id, path, the time for one that is new here), and the versions of files that turned out to be
    /// the same as their records: all in one line, so a scan is stored whole or not at all.
    pub(crate) fn enqueue(&mut self, uploads: &[(String, String, Time)], versions: &[(String, Time)]) -> Result<(), Fault> {
        if uploads.is_empty() && versions.is_empty() {
            return self.usable();
        }
        self.writable()?;
        let mut changed: BTreeMap<&str, Entry> = BTreeMap::new();
        for (id, version) in versions {
            if let Some(entry) = self.entry(id) {
                changed.insert(id, Entry { local_modified_at: Some(*version), ..entry.clone() });
            }
        }
        for (id, relative, updated_at) in uploads {
            let known = changed.remove(id.as_str());
            changed.insert(id, self.queued(known, id, relative, *updated_at));
        }
        if changed.is_empty() {
            return Ok(());
        }
        self.commit(changed.into_values().collect(), None)
    }

    fn queued(&self, known: Option<Entry>, id: &str, relative: &str, now: Time) -> Entry {
        let entry = known.unwrap_or_else(|| self.known_or_new(id, relative, Status::PendingUpload, now));
        Entry { local_relative_path: relative.into(), status: Status::PendingUpload, last_error: None, ..entry }
    }

    /// What was queued meanwhile stays queued: a delete, and files that have moved on since `is.version`.
    pub(crate) fn synced(&mut self, id: &str, is: Synced) -> Result<(), Fault> {
        self.writable()?;
        let mut entry = self.known_or_new(id, &is.relative, is.status, is.updated_at);
        entry.cloud_change_tag = is.tag;
        if entry.status == Status::PendingDelete && !is.over_delete {
            entry.updated_at = entry.updated_at.max(a_second_after(is.updated_at));
        } else {
            entry.local_relative_path = is.relative;
            entry.status = if local_version(is.file) == is.version { is.status } else { Status::PendingUpload };
            entry.updated_at = is.updated_at;
            entry.local_modified_at = is.version;
            entry.settle();
        }
        self.commit(vec![entry], None)
    }

    /// The note is in iCloud and its file is gone from here: there is nothing to send.
    pub(crate) fn settled(&mut self, id: &str) -> Result<(), Fault> {
        self.writable()?;
        let Some(mut entry) = self.entry(id).filter(|entry| entry.status != Status::PendingDelete).cloned() else { return Ok(()) };
        entry.status = Status::Uploaded;
        entry.settle();
        self.commit(vec![entry], None)
    }

    /// `updated_at` stays the version that the files here hold. An entry that is gone stays gone: without a path it would
    /// fail for ever, and keep the note from being found as one that iCloud lacks.
    pub(crate) fn failed(&mut self, id: &str, error: &str) -> Result<(), Fault> {
        self.writable()?;
        let Some(mut entry) = self.entry(id).filter(|entry| entry.status != Status::PendingDelete).cloned() else { return Ok(()) };
        entry.status = Status::Failed;
        entry.fail(error);
        self.commit(vec![entry], None)
    }

    /// Notes (id, path) that were deleted here. The path is where the note lived: one that exists would be read as an
    /// edit and sent again.
    pub(crate) fn delete(&mut self, notes: &[(String, String)], now: Time) -> Result<(), Fault> {
        if notes.is_empty() {
            return self.usable();
        }
        self.writable()?;
        let mut changed: BTreeMap<&str, Entry> = BTreeMap::new();
        for (id, relative) in notes {
            let mut entry = self.known_or_new(id, relative, Status::PendingDelete, now);
            entry.local_relative_path = relative.clone();
            entry.status = Status::PendingDelete;
            // Past every version seen here, so an older edit from elsewhere does not bring the note back.
            entry.updated_at = now.max(a_second_after(entry.updated_at));
            entry.settle();
            changed.insert(id, entry);
        }
        self.commit(changed.into_values().collect(), None)
    }

    /// iCloud has the deletion of `stamp`. A note restored meanwhile stays queued, now over that deletion.
    pub(crate) fn delete_sent(&mut self, id: &str, stamp: Time) -> Result<(), Fault> {
        self.writable()?;
        // Restored or deleted again since it was sent: newer than this answer.
        let Some(mut entry) = self.entry(id).filter(|entry| !is_newer(entry.updated_at, stamp)).cloned() else { return Ok(()) };
        if entry.status == Status::PendingDelete {
            entry.status = Status::Uploaded;
        }
        entry.updated_at = stamp;
        entry.cloud_change_tag = None;
        entry.settle();
        self.commit(vec![entry], None)
    }

    /// The delete stays queued.
    pub(crate) fn delete_failed(&mut self, id: &str, error: &str) -> Result<(), Fault> {
        self.writable()?;
        let Some(mut entry) = self.entry(id).filter(|entry| entry.status == Status::PendingDelete).cloned() else { return Ok(()) };
        entry.fail(error);
        self.commit(vec![entry], None)
    }

    /// Back from Trash: later than every deletion made before `now`, by whole seconds.
    pub(crate) fn restored(&mut self, id: &str, relative: &str, now: Time) -> Result<(), Fault> {
        self.writable()?;
        let mut entry = self.queued(None, id, relative, now);
        entry.updated_at = now.max(a_second_after(entry.updated_at));
        self.commit(vec![entry], None)
    }

    /// Replaces the entry whole.
    pub(crate) fn downloaded(&mut self, entry: Entry) -> Result<(), Fault> {
        self.writable()?;
        self.commit(vec![entry], None)
    }

    /// Forgets entries for good and says how many there were. A journal line can only add or change one, so the ledger
    /// is written anew under the next number: the lines so far are then too old to bring them back.
    pub(crate) fn remove(&mut self, ids: &[String]) -> Result<usize, Fault> {
        self.writable()?;
        let (before, next) = (self.state.journal_sequence, self.next_sequence()?);
        let removed: Vec<_> = ids.iter().filter_map(|id| self.state.entries.remove_entry(id)).collect();
        if removed.is_empty() {
            return Ok(0);
        }
        self.state.journal_sequence = Some(next);
        let count = removed.len();
        if let Err(error) = self.checkpoint() {
            // Either of the two may be on disk now.
            self.state.journal_sequence = before;
            self.state.entries.extend(removed);
            return Err(self.stop(error));
        }
        self.revision += 1;
        Ok(count)
    }

    /// A pass that began at `at` is through. A pass every 15 seconds mostly finds nothing: this is then kept in memory
    /// and goes to the disk with the next change, or when it is `BOUNDARY_INTERVAL` ahead of the one there.
    pub(crate) fn note_sync(&mut self, at: Time) -> Result<(), Fault> {
        self.usable()?;
        if self.saved_boundary.is_some_and(|saved| at >= saved && at - saved < BOUNDARY_INTERVAL) {
            self.state.last_sync_at = Some(at);
            self.unsaved_boundary = Some(at);
            return Ok(());
        }
        self.writable()?;
        self.commit(vec![], Some(at))
    }

    fn known_or_new(&self, id: &str, relative: &str, status: Status, updated_at: Time) -> Entry {
        self.entry(id).cloned().unwrap_or_else(|| Entry::new(id, relative, status, updated_at))
    }

    // MARK: - Reading

    fn usable(&mut self) -> Result<(), Fault> {
        if self.seen.is_none() {
            self.fault = None;
            self.read();
        }
        self.fault.clone().map_or(Ok(()), |why| Err(Fault::Unreadable(why)))
    }

    fn snapshot(&self) -> PathBuf {
        self.folder.join("state.json")
    }

    fn journal(&self) -> PathBuf {
        self.folder.join("state.json.journal.jsonl")
    }

    fn on_disk(&self) -> [Stamp; 2] {
        [stamp(&self.snapshot()), stamp(&self.journal())]
    }

    fn read(&mut self) {
        let mut attempts = 0;
        let (before, found) = loop {
            attempts += 1;
            let before = self.on_disk();
            let found = self.load();
            // A program that holds the lock may have written one of the two files between the readings.
            if attempts == 4 || (found.is_ok() && self.on_disk() == before) {
                break (before, found);
            }
        };
        self.seen = Some(before);
        self.revision += 1;
        (self.unsaved_boundary, self.saved_boundary) = (None, None);
        match found {
            Ok((state, bytes, records)) => (self.state, self.journal_bytes, self.journal_records) = (state, bytes, records),
            Err(Unread::Damaged(why)) => self.fault = Some(why),
            Err(Unread::Closed(why)) => (self.fault, self.seen) = (Some(why), None),
        }
    }

    /// With the length of the journal's whole lines and their number.
    fn load(&self) -> Result<(State, u64, usize), Unread> {
        let bytes = |file: PathBuf, what: &str| match fs::read(file) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(Unread::Closed(format!("{what} cannot be read ({error})"))),
        };
        // The parser's own words may quote a path.
        let damaged = |what: String, error: serde_json::Error| {
            Unread::Damaged(format!("{what} is damaged at {}:{}", error.line(), error.column()))
        };
        let mut state = match bytes(self.snapshot(), "state.json")? {
            Some(bytes) => serde_json::from_slice(&bytes).map_err(|error| damaged("state.json".into(), error))?,
            None => State::default(),
        };
        let journal = bytes(self.journal(), "its journal")?.unwrap_or_default();
        let included = state.journal_sequence.unwrap_or(0);
        let (mut end, mut records) = (0, 0);
        for line in journal.split_inclusive(|byte| *byte == b'\n').filter(|line| line.ends_with(b"\n")) {
            records += 1;
            end += line.len() as u64;
            let change: Change =
                serde_json::from_slice(line).map_err(|error| damaged(format!("line {records} of its journal"), error))?;
            if change.sequence <= included {
                continue;
            }
            if Some(change.sequence) != state.journal_sequence.unwrap_or(0).checked_add(1) {
                return Err(Unread::Damaged(format!("line {records} of its journal is out of order")));
            }
            state.journal_sequence = Some(change.sequence);
            state.last_sync_at = change.last_sync_at.or(state.last_sync_at);
            state.entries.extend(change.entries.into_iter().map(|entry| (entry.sync_id.clone(), entry)));
        }
        Ok((state, end, records))
    }

    // MARK: - Writing

    /// Before a change is worked out: it starts from what is on disk now.
    fn writable(&mut self) -> Result<(), Fault> {
        self.usable()?;
        fs::create_dir_all(&self.folder).map_err(unsaved)?;
        self.lock()?;
        // Another program wrote before the lock was ours, or one that does not know the lock.
        if self.seen != Some(self.on_disk()) {
            self.read();
        }
        self.usable()
    }

    #[cfg(target_os = "ios")]
    fn is_only_writer(&self) -> bool {
        true
    }

    #[cfg(not(target_os = "ios"))]
    fn is_only_writer(&self) -> bool {
        self.lock.is_some()
    }

    /// iOS ends a suspended app that holds a lock in the app group's folder, and the app is the only writer there.
    #[cfg(target_os = "ios")]
    fn lock(&mut self) -> Result<(), Fault> {
        Ok(())
    }

    /// Held until the process ends: two writers would give one number to two lines, and nobody could read them.
    #[cfg(not(target_os = "ios"))]
    fn lock(&mut self) -> Result<(), Fault> {
        let path = self.folder.join("state.lock");
        let inode = |found: io::Result<fs::Metadata>| found.ok().map(|now| (now.dev(), now.ino()));
        for _ in 0..8 {
            // A lock on a file that is no longer there keeps nobody out.
            let held = self.lock.as_ref().and_then(|file| inode(file.metadata()));
            if held.is_some() && held == inode(fs::metadata(&path)) {
                return Ok(());
            }
            let file = OpenOptions::new().read(true).write(true).create(true).truncate(false).open(&path).map_err(unsaved)?;
            match file.try_lock() {
                Ok(()) => self.lock = Some(file),
                Err(fs::TryLockError::WouldBlock) => return Err(Fault::Busy),
                Err(fs::TryLockError::Error(error)) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(fs::TryLockError::Error(error)) => return Err(unsaved(error)),
            }
        }
        Err(Fault::Busy)
    }

    fn next_sequence(&self) -> Result<u64, Fault> {
        let next = self.state.journal_sequence.unwrap_or(0).checked_add(1);
        next.ok_or_else(|| Fault::Unreadable("its lines have run out of numbers".into()))
    }

    fn is_full(&self) -> bool {
        self.journal_records >= FULL_RECORDS || self.journal_bytes >= FULL_BYTES
    }

    /// After `writable`.
    fn commit(&mut self, entries: Vec<Entry>, boundary: Option<Time>) -> Result<(), Fault> {
        // The last checkpoint failed. The journal must not grow without end.
        if self.is_full() {
            self.checkpoint().map_err(unsaved)?;
        }
        let change = Change { sequence: self.next_sequence()?, entries, last_sync_at: boundary.or(self.unsaved_boundary) };
        let mut line = serde_json::to_vec(&change).map_err(|error| unsaved(error.into()))?;
        // One line that does not read, such as a date after the year 9999, would shut the whole ledger.
        if serde_json::from_slice::<Change>(&line).is_err() {
            return Err(Fault::Unreadable("a change was refused that could not be read again".into()));
        }
        line.push(b'\n');
        let journal = OpenOptions::new().write(true).create(true).truncate(false).open(self.journal()).map_err(unsaved)?;
        let written = journal
            .set_len(self.journal_bytes)
            .and_then(|()| journal.write_all_at(&line, self.journal_bytes))
            .and_then(|()| journal.sync_all());
        if let Err(error) = written {
            // Any part of the line may be on disk, so its number must not be used again before the journal is read anew.
            return Err(self.stop(error));
        }
        if !change.entries.is_empty() {
            self.revision += 1;
        }
        self.state.entries.extend(change.entries.into_iter().map(|entry| (entry.sync_id.clone(), entry)));
        if change.last_sync_at.is_some() {
            self.state.last_sync_at = change.last_sync_at;
            (self.unsaved_boundary, self.saved_boundary) = (None, change.last_sync_at);
        }
        self.state.journal_sequence = Some(change.sequence);
        self.journal_bytes += line.len() as u64;
        self.journal_records += 1;
        self.seen = Some(self.on_disk());
        if self.is_full() {
            // The change is safe in the journal. A checkpoint that fails is tried again before the next one.
            let _ = self.checkpoint();
        }
        Ok(())
    }

    fn stop(&mut self, error: io::Error) -> Fault {
        let why = format!("a change may have been written in part ({error})");
        self.fault = Some(why.clone());
        Fault::Unreadable(why)
    }

    /// The ledger first, then the journal. After a stop between the two the old lines are skipped by their numbers.
    fn checkpoint(&mut self) -> io::Result<()> {
        let path = self.snapshot();
        // As Swift's encoder writes it.
        let text = pretty(&json!(self.state), 0).replace('/', "\\/");
        write_atomically(&path, text.as_bytes(), fs::metadata(&path).ok().map(|now| now.permissions()))?;
        // The new name has to be on the disk before the lines go. Not every file system does that for a folder.
        File::open(&self.folder).and_then(|folder| folder.sync_all()).or_else(|_| File::open(&path)?.sync_all())?;
        if let Some(boundary) = self.unsaved_boundary.take() {
            self.saved_boundary = Some(boundary);
        }
        match OpenOptions::new().write(true).open(self.journal()) {
            Ok(journal) => {
                journal.set_len(0)?;
                (self.journal_bytes, self.journal_records) = (0, 0);
                journal.sync_all()?;
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        self.seen = Some(self.on_disk());
        Ok(())
    }
}

/// Whole seconds are compared, so this is the least that counts as later.
fn a_second_after(time: Time) -> Time {
    time.checked_add_signed(TimeDelta::seconds(1)).unwrap_or(time)
}

// MARK: - What Swift asks

/// Whether the ledger can be used at all.
pub(crate) fn check(store: &Store) -> Result<(), Fault> {
    Ledger::with(store, |_| Ok(()))
}

/// Whether another program is its writer now. On iOS there is none.
pub(crate) fn is_held_elsewhere(store: &Store) -> bool {
    #[cfg(target_os = "ios")]
    {
        let _ = store;
        false
    }
    #[cfg(not(target_os = "ios"))]
    {
        Ledger::with(store, Ledger::writable) == Err(Fault::Busy)
    }
}

/// For the marks in the note lists: `states` by file name, `errors` for the failed ones, and in `bases` the notes
/// (names without an extension) whose entry names a numbered screenshot of theirs. Nothing but `unchanged` while the
/// ledger is at `unless`.
pub(crate) fn states(store: &Store, unless: Option<u64>) -> Result<Value, Fault> {
    Ledger::with(store, |ledger| {
        if unless == Some(ledger.revision()) {
            return Ok(json!({"unchanged": true}));
        }
        let (mut states, mut errors, mut bases) = (Map::new(), Map::new(), Vec::new());
        for entry in ledger.entries() {
            let state = match entry.status {
                // On its way out: no note of a list.
                Status::PendingDelete => continue,
                Status::Uploaded | Status::Downloaded => "inCloud",
                // An older version of it is there.
                _ if entry.cloud_change_tag.is_some() => "inCloud",
                Status::PendingUpload => "waiting",
                Status::Failed => "failed",
            };
            let name = entry.local_relative_path.trim_end_matches('/').rsplit('/').next().unwrap_or_default();
            if name.is_empty() {
                continue;
            }
            // Of two entries for one file the one with the later id counts, here and for the error.
            states.insert(name.into(), state.into());
            errors.remove(name);
            if let Some(error) = entry.last_error.as_deref().filter(|_| state == "failed") {
                errors.insert(name.into(), error.into());
            }
            let own = file_base(Path::new(name));
            bases.extend(preview_image_session_base(Path::new(name)).filter(|base| *base != own));
        }
        Ok(json!({"revision": ledger.revision(), "states": states, "errors": errors, "bases": bases}))
    })
}

#[derive(Default)]
struct Prunable<'a> {
    failed: usize,
    remove: Vec<&'a Entry>,
    /// The note is in the library under another name.
    renamed: Vec<&'a Entry>,
    /// Without its entry the record would be downloaded again.
    in_cloud: Vec<&'a Entry>,
}

/// Entries that can only fail for ever: a note that never reached iCloud and whose file is gone. One that was sent or
/// downloaded stays without a file: it keeps a note that was deleted here from coming back.
fn prunable<'a>(entries: impl Iterator<Item = &'a Entry>, is_here: impl Fn(&str) -> bool, exists: impl Fn(&str) -> bool) -> Prunable<'a> {
    let mut failed: Vec<&Entry> = entries.filter(|entry| entry.status == Status::Failed).collect();
    failed.sort_by_key(|entry| &entry.local_relative_path);
    let mut plan = Prunable { failed: failed.len(), ..Prunable::default() };
    for entry in failed {
        if !entry.local_relative_path.is_empty() && exists(&entry.local_relative_path) {
            continue;
        }
        let list = if is_here(&entry.sync_id) {
            &mut plan.renamed
        } else if entry.cloud_change_tag.is_some() {
            &mut plan.in_cloud
        } else {
            &mut plan.remove
        };
        list.push(entry);
    }
    plan
}

/// Without `apply` it only says what would go.
pub(crate) fn prune(store: &Store, apply: bool) -> Result<Value, Fault> {
    // Every file would count as gone, and no note as renamed.
    fs::read_dir(store.recordings_dir()).map_err(|error| Fault::Unreadable(format!("the notes cannot be listed ({error})")))?;
    // Before the ledger is taken: this reads the sidecars of the whole library.
    let here = meta::ids_on_disk(store);
    Ledger::with(store, |ledger| {
        if apply {
            ledger.writable()?;
        }
        let plan = prunable(ledger.entries(), |id| here.contains_key(id), |path| file_at(store, path).exists());
        let listed = |entries: &[&Entry]| -> Vec<Value> {
            entries.iter().map(|entry| json!({"id": entry.sync_id, "path": entry.local_relative_path})).collect()
        };
        let mut kept = Map::new();
        for (reason, entries) in [("reached iCloud", &plan.in_cloud), ("note is in Recordings under another name", &plan.renamed)] {
            if !entries.is_empty() {
                kept.insert(reason.into(), listed(entries).into());
            }
        }
        let mut answer = json!({
            "entries": ledger.entries().count(), "failed": plan.failed, "remove": listed(&plan.remove), "kept": kept, "removed": 0,
        });
        let ids: Vec<String> = plan.remove.iter().map(|entry| entry.sync_id.clone()).collect();
        if apply {
            answer["removed"] = ledger.remove(&ids)?.into();
        }
        Ok(answer)
    })
}

#[cfg(test)]
mod parity;
#[cfg(test)]
mod tests;
