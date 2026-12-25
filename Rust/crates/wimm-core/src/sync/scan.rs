//! Which notes wait to be sent: the ones that the ledger lacks, and the ones that changed here since they last were the
//! same as their records.
//!
//! The ledger holds more than ten thousand entries and is gone through every two minutes. Nothing else notices an edit
//! made by another program, so every entry is asked for, each with a call or two on a folder that is opened once.

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::mem::MaybeUninit;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use chrono::TimeDelta;
use serde::Deserialize;
use serde_json::{json, Value};

use super::bundle::{self, Unbuilt};
use super::ledger::Fault;
use super::merge::is_plain_name;
use super::meta::{self, IdCache, Stamp};
use super::{file_at, handoff, is_newer, local_version, Entry, Ledger, Status, Time};
use crate::letters::nfc;
use crate::library::NoteKind;
use crate::store::{
    extension_lowercased, file_base, is_listed_extension, preview_image_session_base, resolve, session_base, strip_derived_audio_suffix,
};
use crate::Store;

/// So many notes are queued by one pass. The next one takes the rest.
const LIMIT: usize = 200;
/// An upload writes the id into the sidecar a moment before the ledger gets its entry.
const LEGACY_SLACK: TimeDelta = TimeDelta::seconds(5);

/// The files that are being recorded now. A growing file is never sent: it would arrive cut short.
pub(crate) struct Capturing<'a>(pub(crate) &'a [String]);

impl Capturing<'_> {
    /// By the name alone, which no two notes share.
    pub(crate) fn holds(&self, file: &Path) -> bool {
        file.file_name().is_some_and(|name| self.0.iter().any(|captured| name == captured.as_str()))
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Queue {
    /// Also the notes that the ledger lacks: made while sync was off or by a program that queues nothing.
    pub(crate) untracked: bool,
    pub(crate) edits: bool,
    pub(crate) capturing: Vec<String>,
}

/// Queues what this device has to send, first of all what the iPhone's extensions left.
pub(crate) fn queue(store: &Store, asked: &Queue, now: Time) -> Result<Value, String> {
    let mut log = Vec::new();
    let capturing = Capturing(&asked.capturing);
    handoff::adopt(store)?;
    if asked.untracked {
        let queued = untracked(store, &capturing, now, &mut log)?;
        if queued > 0 {
            log.push(format!("[CloudSync] queued {queued} notes that were never synced"));
        }
    }
    if asked.edits {
        let queued = edits(store, &capturing, now)?;
        if queued > 0 {
            log.push(format!("[CloudSync] queued {queued} locally changed notes"));
        }
    }
    Ok(json!({"log": log}))
}

/// Queues a note that was just made.
pub(crate) fn add(store: &Store, file: &Path, now: Time) -> Result<Value, String> {
    let manifest = bundle::build(store, file, now).map_err(|unbuilt| in_words(&unbuilt))?.manifest;
    let upload = (manifest.sync_id.clone(), store.relative_path(file), manifest.updated_at);
    Ledger::with(store, |ledger| ledger.enqueue(&[upload], &[]))?;
    Ok(json!({"id": manifest.sync_id}))
}

/// For the log: `Unbuilt::text` names the file.
pub(super) fn in_words(unbuilt: &Unbuilt) -> String {
    match unbuilt {
        Unbuilt::Unsupported => "This file is no note that can be sent.".into(),
        Unbuilt::MissingPrimary(_) => "The note's file is not there.".into(),
        Unbuilt::MissingId => "The note has no id, and its sidecar cannot be read.".into(),
        Unbuilt::NotSaved(why) => why.clone(),
    }
}

// MARK: - Notes that the ledger lacks

/// Queues them, the oldest first, and says how many there were.
fn untracked(store: &Store, capturing: &Capturing, now: Time, log: &mut Vec<String>) -> Result<usize, Fault> {
    let recordings = store.recordings_dir();
    let Some(folder) = Folder::open(&recordings) else { return Ok(0) };
    let known: HashSet<String> = Ledger::with(store, |ledger| Ok(ledger.entries().map(|entry| entry.sync_id.clone()).collect()))?;
    let cache = IdCache::load(store);
    let listed = notes_in(&recordings);
    let visible = listed.values().filter_map(|name| Some((folder.find(name).filter(|found| !found.is_hidden)?.stamp, name)));
    let mut notes: Vec<_> = visible.map(|(stamp, name)| (stamp.seconds, stamp.nanoseconds, name)).collect();
    notes.sort_unstable();

    let mut identified = Vec::new();
    let (mut tried, mut is_complete) = (0, true);
    for (_, _, name) in notes {
        if tried == LIMIT {
            is_complete = false;
            break;
        }
        let file = recordings.join(name);
        if capturing.holds(&file) {
            continue;
        }
        let id = folder.sidecar(name).and_then(|(sidecar, found)| cache.id_of(&recordings.join(sidecar), Some(found.stamp)));
        // Each device made its own copy of a split-off note, under the same id, and there are thousands of them. The user
        // decided that they stay where they are.
        if id.is_some_and(|id| known.contains(&id)) || meta::is_split_off(&file) {
            continue;
        }
        tried += 1;
        // All ids first: each writes a sidecar, and a note's files are only collected while the folder does not change.
        if meta::assign(store, &file, now).is_ok() {
            identified.push(file);
        }
    }
    let built = identified.iter().filter_map(|file| {
        let manifest = bundle::build(store, file, now).ok()?.manifest;
        Some((manifest.sync_id, store.relative_path(file), manifest.updated_at))
    });
    let mut uploads: Vec<_> = built.collect();
    log.extend(cache.save(is_complete).err());
    Ledger::with(store, |ledger| {
        // One that was deleted meanwhile has an entry now, and that one stays.
        uploads.retain(|(id, _, _)| ledger.entry(id).is_none());
        ledger.enqueue(&uploads, &[]).map(|()| uploads.len())
    })
}

// MARK: - Edits

#[derive(Debug, PartialEq)]
enum Edit {
    None,
    /// This file is to be sent.
    Upload(PathBuf),
    /// An entry of an older build, without a version: from now on this is the one that iCloud has.
    Baseline(Time),
}

fn edits(store: &Store, capturing: &Capturing, now: Time) -> Result<usize, Fault> {
    let mut entries: Vec<Entry> = Ledger::with(store, |ledger| {
        Ok(ledger.entries().filter(|entry| matches!(entry.status, Status::Uploaded | Status::Downloaded)).cloned().collect())
    })?;
    entries.sort_by_key(|entry| entry.updated_at);
    let changed = Changed::among(store, &entries, capturing);
    changed.enqueue(store, now)
}

#[derive(Default)]
struct Changed<'a> {
    uploads: Vec<(&'a Entry, String)>,
    versions: Vec<(&'a Entry, Time)>,
}

impl<'a> Changed<'a> {
    fn among(store: &Store, entries: &'a [Entry], capturing: &Capturing) -> Changed<'a> {
        let mut scan = Scan::new(store);
        let mut changed = Changed::default();
        for entry in entries {
            if changed.uploads.len() == LIMIT {
                break;
            }
            match scan.check(entry) {
                Edit::Upload(file) if !capturing.holds(&file) => changed.uploads.push((entry, store.relative_path(&file))),
                Edit::Baseline(version) => changed.versions.push((entry, version)),
                Edit::Upload(_) | Edit::None => {}
            }
        }
        changed
    }

    /// All in one line of the journal. An entry that moved on during the scan stays: the note may be deleted by now.
    fn enqueue(self, store: &Store, now: Time) -> Result<usize, Fault> {
        Ledger::with(store, |ledger| {
            let stands = |entry: &Entry| ledger.entry(&entry.sync_id) == Some(entry);
            let uploads = self.uploads.into_iter().filter(|(entry, _)| stands(entry));
            let uploads: Vec<_> = uploads.map(|(entry, relative)| (entry.sync_id.clone(), relative, now)).collect();
            let versions = self.versions.into_iter().filter(|(entry, _)| stands(entry));
            let versions: Vec<_> = versions.map(|(entry, version)| (entry.sync_id.clone(), version)).collect();
            ledger.enqueue(&uploads, &versions).map(|()| uploads.len())
        })
    }
}

/// `version` is that of the note's files now, `file` the one to send.
fn edit(entry: &Entry, version: Option<Time>, file: impl FnOnce() -> PathBuf) -> Edit {
    let Some(version) = version else { return Edit::None };
    match entry.local_modified_at {
        Some(known) if is_newer(version, known) => Edit::Upload(file()),
        Some(_) => Edit::None,
        // `updated_at` of an upload is when it went up, so what was written later is an edit. That of a download is the
        // record's, which says nothing of the files here.
        None if entry.status == Status::Uploaded && version - entry.updated_at > LEGACY_SLACK => Edit::Upload(file()),
        None => Edit::Baseline(version),
    }
}

/// The ledger's files during one pass.
struct Scan<'a> {
    store: &'a Store,
    ids: IdCache,
    trash: PathBuf,
    /// By their spelling in the ledger. `None` for one that cannot be opened.
    folders: HashMap<String, Option<Opened>>,
}

struct Opened {
    folder: Folder,
    is_trash: bool,
    /// Read when the first file turns out to be missing.
    notes: Option<Arc<Notes>>,
}

impl<'a> Scan<'a> {
    fn new(store: &'a Store) -> Scan<'a> {
        Scan { store, ids: IdCache::load(store), trash: resolve(&store.trash_dir()), folders: HashMap::new() }
    }

    fn check(&mut self, entry: &Entry) -> Edit {
        self.check_in_folder(entry).unwrap_or_else(|| check_by_path(self.store, entry))
    }

    /// `None` for what is no plain file of a folder that can be opened.
    fn check_in_folder(&mut self, entry: &Entry) -> Option<Edit> {
        let (parent, name) = place(&entry.local_relative_path)?;
        if !self.folders.contains_key(parent) {
            // An absolute one replaces the library's.
            let folder = Folder::open(&self.store.base_dir().join(parent));
            let opened = folder.map(|folder| Opened { is_trash: resolve(&folder.path).starts_with(&self.trash), folder, notes: None });
            self.folders.insert(parent.into(), opened);
        }
        let Opened { folder, is_trash, notes } = self.folders.get_mut(parent)?.as_mut()?;
        if *is_trash {
            return Some(Edit::None);
        }
        let (own, sidecar) = (folder.find(name), folder.sidecar(name));
        if own.iter().chain(sidecar.iter().map(|(_, found)| found)).any(|found| found.is_link) {
            return None;
        }
        if let Some((sidecar, found)) = &sidecar {
            if self.ids.id_of(&folder.path.join(sidecar), Some(found.stamp)).is_some_and(|owner| owner != entry.sync_id) {
                return Some(Edit::None);
            }
        }
        let file = folder.path.join(name);
        if own.is_none() || is_preview(&file) {
            let notes = notes.get_or_insert_with(|| notes_in(&folder.path));
            if let Some(note) = other_note(notes, &file, &entry.sync_id) {
                return Some(Edit::Upload(note));
            }
        }
        // A sidecar that was left behind is nothing to send, however new it is.
        if own.is_none() {
            return Some(Edit::None);
        }
        let version = own.and_then(|found| found.modified()).max(sidecar.and_then(|(_, found)| found.modified()));
        Some(edit(entry, version, || file))
    }
}

fn check_by_path(store: &Store, entry: &Entry) -> Edit {
    let file = file_at(store, &entry.local_relative_path);
    if is_in_trash(store, &file) || is_owned_by_another(store, &file, &entry.sync_id) {
        return Edit::None;
    }
    match standing(store, entry, &file) {
        // iCloud has another file of the note, such as its screenshot.
        Standing::Moved(note) => Edit::Upload(note),
        Standing::Present => edit(entry, local_version(&file), || file.clone()),
        Standing::Settled | Standing::Lost => Edit::None,
    }
}

/// A path of the ledger as a folder and a name in it; `None` for a URL or a path that has to be worked out first.
fn place(path: &str) -> Option<(&str, &str)> {
    let (parent, name) = path.rsplit_once('/').unwrap_or(("", path));
    let folders = parent.strip_prefix('/').unwrap_or(parent);
    let is_plain = !path.contains("://")
        && is_plain_name(name)
        && (path == name || folders.split('/').all(|folder| !matches!(folder, "" | "." | "..")));
    is_plain.then_some((parent, name))
}

// MARK: - A note of the ledger on the disk

#[derive(Debug, PartialEq)]
pub(crate) enum Standing {
    Present,
    /// The ledger names a screenshot of the note, or a name that it no longer has. This file is the note.
    Moved(PathBuf),
    /// The file is gone, and iCloud has the note: there is nothing to send.
    Settled,
    /// The file is gone and was never sent.
    Lost,
}

/// `file` is where `entry` says that the note is.
pub(crate) fn standing(_store: &Store, entry: &Entry, file: &Path) -> Standing {
    let exists = file.exists();
    // `Offer.pdf` and `Offer.docx` are two notes: one that is there never gives way to the other.
    if !exists || is_preview(file) {
        let notes = file.parent().map(notes_in).unwrap_or_default();
        if let Some(note) = other_note(&notes, file, &entry.sync_id) {
            return Standing::Moved(note);
        }
    }
    match entry.cloud_change_tag {
        _ if exists => Standing::Present,
        Some(_) => Standing::Settled,
        None => Standing::Lost,
    }
}

/// The sidecar names another record. Two records with one file would be written over each other at every sync.
pub(crate) fn is_owned_by_another(_store: &Store, file: &Path, id: &str) -> bool {
    meta::id_of(file).is_some_and(|owner| owner != id)
}

/// The note changed here since it last was the same as its record, whether it is queued already or not.
pub(crate) fn is_edited(_store: &Store, entry: Option<&Entry>, file: &Path) -> bool {
    entry.is_some_and(|entry| entry.waits() || matches!(edit(entry, local_version(file), PathBuf::new), Edit::Upload(_)))
}

/// Also for a file that has left it since.
pub(crate) fn is_in_trash(store: &Store, file: &Path) -> bool {
    resolve(file).starts_with(resolve(&store.trash_dir()))
}

/// It has the name of a picture that Wimm made of a note. The note may be the picture itself.
fn is_preview(file: &Path) -> bool {
    preview_image_session_base(file).is_some_and(|base| base == session_base(&file_base(file)))
}

/// The note that `file` belongs to, when that is another file and not another record's.
fn other_note(notes: &Notes, file: &Path, id: &str) -> Option<PathBuf> {
    let name = notes.get(nfc(session_base(&file_base(file))).as_ref())?;
    let is_same = file.file_name().is_some_and(|own| nfc(&own.to_string_lossy()) == nfc(name));
    let note = file.with_file_name(name);
    (!is_same && meta::id_of(&note).is_none_or(|owner| owner == id)).then_some(note)
}

// MARK: - The notes of a folder

/// The name of the file that is the note, by the base that all files of the note share.
type Notes = HashMap<String, String>;

static NOTES: Mutex<Option<HashMap<PathBuf, (Stamp, Arc<Notes>)>>> = Mutex::new(None);

/// Read anew only after a file came, went or got another name: the ledger always names a thousand files that are gone,
/// and the folder holds tens of thousands.
pub(super) fn notes_in(folder: &Path) -> Arc<Notes> {
    // Before the names: a change during the reading makes them old.
    let stamp = Stamp::of(folder);
    let known = |stamp: Stamp| {
        let kept = NOTES.lock().unwrap_or_else(PoisonError::into_inner);
        kept.as_ref()?.get(folder).filter(|(known, _)| *known == stamp).map(|(_, notes)| notes.clone())
    };
    if let Some(notes) = stamp.and_then(known) {
        return notes;
    }
    let Ok(listed) = fs::read_dir(folder) else { return Arc::default() };
    let mut names = Vec::new();
    for entry in listed {
        // Half a list would name a screenshot as the note.
        let Ok(entry) = entry else { return Arc::default() };
        if !entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            names.push(entry.file_name().to_string_lossy().into_owned());
        }
    }
    let notes = Arc::new(notes_among(names));
    if let Some(stamp) = stamp {
        let mut kept = NOTES.lock().unwrap_or_else(PoisonError::into_inner);
        kept.get_or_insert_default().insert(folder.to_path_buf(), (stamp, notes.clone()));
    }
    notes
}

/// As the library lists them. A rule of its own once sent the screenshots of recordings without their sound.
fn notes_among(names: Vec<String>) -> Notes {
    let mut notes: HashMap<String, ((u8, String), String)> = HashMap::new();
    for name in names {
        let file = Path::new(&name);
        let (stem, ending) = (file_base(file), extension_lowercased(file));
        let is_copy = NoteKind::of(file) == NoteKind::Audio && strip_derived_audio_suffix(&stem) != stem;
        if name.starts_with('.') || !is_listed_extension(&ending) || is_copy {
            continue;
        }
        let rank = match ending.as_str() {
            "m4a" => 0,
            _ if !is_preview(file) => 1,
            _ => 2,
        };
        // Then the first by name.
        let place = (rank, nfc(&name).into_owned());
        let base = nfc(session_base(&stem)).into_owned();
        if notes.get(&base).is_none_or(|(best, _)| place < *best) {
            notes.insert(base, (place, name));
        }
    }
    notes.into_iter().map(|(base, (_, name))| (base, name)).collect()
}

// MARK: - An open folder

struct Folder {
    path: PathBuf,
    handle: File,
}

struct Found {
    stamp: Stamp,
    /// What it points at was not looked at.
    is_link: bool,
    /// In the Finder.
    is_hidden: bool,
}

impl Found {
    fn modified(&self) -> Option<Time> {
        Time::from_timestamp(self.stamp.seconds, u32::try_from(self.stamp.nanoseconds).ok()?)
    }
}

impl Folder {
    fn open(path: &Path) -> Option<Folder> {
        let handle = OpenOptions::new().read(true).custom_flags(libc::O_DIRECTORY).open(path).ok()?;
        Some(Folder { path: path.to_path_buf(), handle })
    }

    /// One system call, and none of them for the way to the folder.
    fn find(&self, name: &str) -> Option<Found> {
        let name = CString::new(name).ok()?;
        let mut found = MaybeUninit::<libc::stat>::uninit();
        // SAFETY: the descriptor is open and the name ends in a zero while the call runs; `found` is read only when the
        // call has filled it.
        let found = unsafe {
            if libc::fstatat(self.handle.as_raw_fd(), name.as_ptr(), found.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) != 0 {
                return None;
            }
            found.assume_init()
        };
        Some(Found {
            stamp: Stamp { inode: found.st_ino, size: found.st_size, seconds: found.st_mtime, nanoseconds: found.st_mtime_nsec },
            is_link: found.st_mode & libc::S_IFMT == libc::S_IFLNK,
            is_hidden: found.st_flags & libc::UF_HIDDEN != 0,
        })
    }

    /// Of the file `name`, as `store::sidecar_path` chooses it.
    fn sidecar(&self, name: &str) -> Option<(String, Found)> {
        let base = file_base(Path::new(name));
        ["meta", "metadata"].into_iter().find_map(|kind| {
            let sidecar = format!("{base}.{kind}.json");
            self.find(&sidecar).map(|found| (sidecar, found))
        })
    }
}

#[cfg(test)]
mod tests;
