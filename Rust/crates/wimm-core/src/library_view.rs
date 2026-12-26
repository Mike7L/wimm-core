//! The library as a window shows it, kept between calls: what a window has been told, and what changed since.
//!
//! The newest notes come first and at once; the rest is read in small steps, so that a saved note never waits for the
//! whole library. Everything runs on the caller's thread, whose priority is the caller's choice. A view has a lock of
//! its own for the length of a call, and takes no other: the sidecars it reads are replaced whole by their writers.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::ErrorKind;
use std::ops::Bound::{Excluded, Unbounded};
use std::os::unix::fs::MetadataExt;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime};

use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::letters::nfc;
use crate::library::{files_with_media, is_derived_audio, stable_id, trashed_files, NoteFile, NoteKind, SnapshotError, Stamp};
use crate::pictures::screenshot_names;
use crate::store::{extension_lowercased, file_base, is_listed_extension, session_base, Store};
use crate::view::{self, Face, Reading, Wanted, LARGE_SIDECAR};

/// Notes of one step.
const STEP: usize = 128;
/// Notes of one step while somebody waits for the whole list, and how many threads read them.
const HURRIED_STEP: usize = 1024;
const HURRIED_READERS: usize = 4;
/// A file rewritten in place does not move its folder; after this long the files are looked at again.
const LISTING_AGE: Duration = Duration::from_secs(30 * 60);
/// What changed since only has to be read at the next start, so the rows are not written after every note.
const SAVING_AGE: Duration = Duration::from_secs(30 * 60);

mod kept;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Folder {
    Recordings,
    Trash,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Keep {
    /// A row of every note, and the newest ones in full.
    All,
    /// Only the newest ones, for a window that has no list.
    Newest,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Ask {
    /// `All`, if the folder has moved or was last listed long ago.
    Moved,
    All,
    /// The next of the notes not read yet.
    Step,
    /// More of them at once, by several threads: for a window on the screen that does not have the whole list yet.
    Hurry,
    /// These have changed.
    Files(Vec<String>),
}

/// The newest notes: at least so many, and all since a time in milliseconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Newest {
    least: usize,
    since: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Only {
    All,
    Voice,
    Photo,
    Scan,
    Text,
    Chat,
    Untranscribed,
}

impl Only {
    /// Whether a note of this name can pass at all. If not, it need not be opened.
    fn may_admit(self, name: &str) -> bool {
        // Asked of every note at every step.
        if self == Only::All {
            return true;
        }
        let kind = NoteKind::of(Path::new(name));
        match self {
            Only::All => true,
            Only::Voice | Only::Untranscribed => kind == NoteKind::Audio,
            Only::Photo => kind == NoteKind::Image,
            Only::Scan => kind == NoteKind::Pdf,
            Only::Text => matches!(kind, NoteKind::Text | NoteKind::Document),
            Only::Chat => kind == NoteKind::Text,
        }
    }

    fn admits(self, name: &str, face: &Face) -> bool {
        self.may_admit(name)
            && match self {
                Only::Text => !face.is_chat,
                Only::Chat => face.is_chat,
                Only::Untranscribed => face.needs_run,
                _ => true,
            }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Look {
    pub ask: Ask,
    pub newest: Option<Newest>,
    /// How many rows to read, from the newest. Without it, all.
    pub rows: Option<usize>,
    /// What counts as one of `rows`.
    pub only: Option<Only>,
}

/// The windows' views. Numbers are not reused.
#[derive(Default)]
pub(crate) struct Views {
    last: u64,
    open: HashMap<u64, Arc<Mutex<View>>>,
}

fn locked<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn open(views: &Mutex<Views>, view: View) -> u64 {
    let mut views = locked(views);
    views.last += 1;
    let number = views.last;
    views.open.insert(number, Arc::new(Mutex::new(view)));
    number
}

pub(crate) fn close(views: &Mutex<Views>, number: u64) {
    locked(views).open.remove(&number);
}

/// Works on one view. The others stay free meanwhile.
pub(crate) fn with<T>(views: &Mutex<Views>, number: u64, work: impl FnOnce(&mut View) -> T) -> Option<T> {
    let view = locked(views).open.get(&number).cloned()?;
    let mut view = locked(&view);
    Some(work(&mut view))
}

/// Tells whether a file was added, removed or replaced since.
#[derive(Debug, Clone, PartialEq, Eq)]
struct FolderStamp(u64, i64, i64, i64, i64);

impl FolderStamp {
    fn of(folder: &Path) -> Option<FolderStamp> {
        let meta = fs::metadata(folder).ok()?;
        Some(FolderStamp(meta.ino(), meta.mtime(), meta.mtime_nsec(), meta.ctime(), meta.ctime_nsec()))
    }
}

/// The offsets of a day in winter and of one in summer, which say what the dates in names mean here.
type Zone = [i32; 2];

fn zone() -> Zone {
    [1_767_225_600, 1_782_864_000].map(|at| DateTime::from_timestamp(at, 0).unwrap_or_default().with_timezone(&Local).offset().local_minus_utc())
}

enum Known {
    /// Not read yet, or changed since.
    Unread,
    /// A canceled recording, or a note whose reading broke off.
    Hidden,
    Row(Box<Face>),
}

struct Item {
    /// Of the files before they were read: a change during the reading makes it old. `None` has them read again.
    stamp: Option<Stamp>,
    /// Which reading it is of the view's.
    reading: u64,
    known: Known,
}

/// One of the newest notes as it was last told.
struct Held {
    name: Arc<str>,
    reading: u64,
    pictures: Vec<String>,
    note: Value,
}

/// The rows on the disk.
#[derive(Default)]
struct Disk {
    /// Not compared with the files yet. Empty after the first listing.
    kept: kept::Kept,
    /// They say something else than the view.
    is_old: bool,
    saved: Option<Instant>,
    saving: Option<JoinHandle<()>>,
}

pub(crate) struct View {
    store: Store,
    folder: Folder,
    keep: Keep,
    wanted: Wanted,
    /// By date, then by name. A date is in milliseconds and, until the note is read, the latest it can be.
    items: BTreeMap<(i64, Arc<str>), Item>,
    dates: HashMap<Arc<str>, i64>,
    /// Rows the window has.
    told: HashSet<Arc<str>>,
    /// Rows it has to hear about.
    changed: HashSet<Arc<str>>,
    newest: Vec<Held>,
    /// `None` before `newest` was asked for.
    has_older: Option<bool>,
    /// The folder when the pictures of `newest` were looked for.
    pictures_at: Option<FolderStamp>,
    listed: Option<(Option<FolderStamp>, SystemTime, Zone)>,
    readings: u64,
    revision: u64,
    /// `None` for a view that leaves nothing on the disk.
    disk: Option<Disk>,
    read: fn(&Path, &NoteFile, Wanted) -> Reading,
    zone: fn() -> Zone,
}

impl View {
    /// Reads nothing yet. `is_searched` keeps the texts that `find` looks through.
    pub(crate) fn new(store: Store, folder: Folder, keep: Keep, is_searched: bool) -> View {
        let wanted = Wanted { trashed_at: folder == Folder::Trash, folded: is_searched };
        View {
            store, folder, keep, wanted, items: BTreeMap::new(), dates: HashMap::new(), told: HashSet::new(), changed: HashSet::new(),
            newest: Vec::new(), has_older: None, pictures_at: None, listed: None, readings: 0, revision: 0, disk: None, read: view::read, zone,
        }
    }

    /// Takes over what the last one of its kind had read, and leaves the same for the next. Only for a list of all
    /// recordings: one that is searched keeps whole texts.
    pub(crate) fn kept_on_disk(mut self) -> Option<View> {
        let is_list = self.folder == Folder::Recordings && self.keep == Keep::All && !self.wanted.folded;
        self.disk = is_list.then(Disk::default);
        is_list.then_some(self)
    }

    pub(crate) fn look(&mut self, look: &Look) -> Result<Value, SnapshotError> {
        let mut is_listed = false;
        if self.folder == Folder::Recordings {
            // Away for a moment: otherwise every note would be told as gone.
            fs::metadata(self.path()).map_err(|error| match error.kind() {
                ErrorKind::NotFound => SnapshotError::Missing,
                _ => SnapshotError::Unreadable,
            })?;
        }
        let is_abroad = self.listed.as_ref().is_some_and(|(_, _, zone)| *zone != (self.zone)());
        if is_abroad && !matches!(look.ask, Ask::Moved | Ask::All) {
            // Rows with the dates of two zones do not go together, least of all on the disk.
            self.list()?;
            is_listed = true;
        }
        match &look.ask {
            Ask::Moved if !self.is_due() => {}
            Ask::Moved | Ask::All => {
                self.list()?;
                is_listed = true;
            }
            Ask::Step => self.step(look),
            Ask::Hurry => self.hurry(look),
            Ask::Files(names) => is_listed |= self.reload(names)?,
        }
        let newest = look.newest.and_then(|asked| self.tell_newest(asked));
        let (rows, gone) = self.tell_rows();
        if newest.is_some() || !rows.is_empty() || !gone.is_empty() {
            self.revision += 1;
        }
        let hidden = self.items.values().filter(|item| matches!(item.known, Known::Hidden)).count();
        self.save();
        Ok(json!({
            "revision":self.revision,
            "moved":is_listed,
            "rows":rows,
            "gone":gone,
            "newest":newest,
            "has_older":self.has_older.filter(|_| look.newest.is_some()),
            "left":self.unread(look, 0).1,
            "total":self.items.len() - hidden,
        }))
    }

    // MARK: Files

    fn path(&self) -> PathBuf {
        match self.folder {
            Folder::Recordings => self.store.recordings_dir(),
            Folder::Trash => self.store.trash_dir(),
        }
    }

    fn is_due(&self) -> bool {
        let Some((stamp, at, zone)) = &self.listed else { return true };
        // A clock set back says nothing about the age.
        *stamp != FolderStamp::of(&self.path()) || *zone != (self.zone)() || at.elapsed().map_or(true, |age| age >= LISTING_AGE)
    }

    /// Drops what is gone and marks what is new or changed. Reads no note.
    fn list(&mut self) -> Result<(), SnapshotError> {
        // Before the listing: a file that arrives during it moves the folder once more.
        let listed = (FolderStamp::of(&self.path()), SystemTime::now(), (self.zone)());
        let files = match self.folder {
            Folder::Recordings => files_with_media(&self.store)?,
            Folder::Trash => trashed_files(&self.store).map_err(|_| SnapshotError::Unreadable)?,
        };
        if self.listed.as_ref().is_some_and(|before| before.2 != listed.2) {
            // On a journey the same names mean other moments.
            self.items.values_mut().for_each(|item| item.known = Known::Unread);
        }
        if let (None, Some(disk)) = (&self.listed, &mut self.disk) {
            disk.kept = kept::load(&self.store, listed.2);
        }
        let mut gone: HashSet<Arc<str>> = self.dates.keys().cloned().collect();
        for (path, file) in files {
            let Some(name) = path.file_name().map(|name| name.to_string_lossy()) else { continue };
            gone.remove(&*name);
            self.mark(&name, &file);
        }
        gone.iter().for_each(|name| self.remove(name));
        if let Some(disk) = &mut self.disk {
            // What is left there has no file any more, or another one.
            disk.is_old |= !std::mem::take(&mut disk.kept).is_empty();
        }
        self.listed = Some(listed);
        Ok(())
    }

    fn mark(&mut self, name: &str, file: &NoteFile) {
        let known = self.key(name);
        if let Some(item) = known.as_ref().and_then(|key| self.items.get(key)) {
            let is_read = |file: &NoteFile| item.stamp.as_ref() == Some(&file.stamp());
            // A reading finds a sidecar in other letters too, which the listing does not pair with the file.
            if !matches!(item.known, Known::Unread) && (is_read(file) || is_read(&NoteFile::of(self.path().join(name)))) {
                return;
            }
        }
        if known.is_none() && self.take_over(name, file) {
            return;
        }
        // Its date can have changed as well, and the newest notes are looked for by date.
        let date = file.latest_date().timestamp_millis();
        let name = match known {
            Some(key) => {
                self.items.remove(&key);
                key.1
            }
            None => Arc::from(name),
        };
        self.dates.insert(name.clone(), date);
        self.items.insert((date, name), Item { stamp: None, reading: 0, known: Known::Unread });
    }

    /// Whether the disk has the note as its files are now.
    fn take_over(&mut self, name: &str, file: &NoteFile) -> bool {
        let Some(disk) = &mut self.disk else { return false };
        let Some(kept) = disk.kept.get(name) else { return false };
        // Paired as in `mark`.
        let stamps = [|_: &Path, file: &NoteFile| file.stamp(), |path: &Path, _: &NoteFile| NoteFile::of(path.to_path_buf()).stamp()];
        let path = self.store.recordings_dir().join(name);
        let Some(stamp) = stamps.iter().map(|stamp| stamp(&path, file)).find(|stamp| kept.is_of(stamp)) else { return false };
        let Some(kept) = disk.kept.remove(name) else { return false };
        self.readings += 1;
        let name: Arc<str> = Arc::from(name);
        let known = kept.face.map_or(Known::Hidden, |face| Known::Row(Box::new(face)));
        self.dates.insert(name.clone(), kept.date);
        self.changed.insert(name.clone());
        self.items.insert((kept.date, name), Item { stamp: Some(stamp), reading: self.readings, known });
        true
    }

    /// Leaves the rows on the disk once all are read.
    fn save(&mut self) {
        let Some(disk) = &mut self.disk else { return };
        let Some((_, _, zone)) = self.listed.as_ref().filter(|_| disk.is_old) else { return };
        let is_due = disk.saved.is_none_or(|at| at.elapsed() >= SAVING_AGE);
        // The zone can change while notes are read: the next call lists them again.
        if !is_due || (self.zone)() != *zone || self.items.values().any(|item| matches!(item.known, Known::Unread)) {
            return;
        }
        let rows = self.items.iter().filter_map(|((date, name), item)| {
            let face = if let Known::Row(face) = &item.known { Some(&**face) } else { None };
            Some(kept::Row::new(&**name, item.stamp.as_ref()?, *date, face))
        });
        disk.saving = kept::save(&self.store, *zone, rows.collect());
        disk.is_old = false;
        disk.saved = Some(Instant::now());
    }

    fn remove(&mut self, name: &str) {
        if let Some(key) = self.key(name) {
            self.outdate();
            self.items.remove(&key);
            self.dates.remove(name);
            self.changed.insert(key.1);
        }
    }

    fn outdate(&mut self) {
        if let Some(disk) = &mut self.disk {
            disk.is_old = true;
        }
    }

    fn key(&self, name: &str) -> Option<(i64, Arc<str>)> {
        self.dates.get_key_value(name).map(|(name, date)| (*date, name.clone()))
    }

    fn item(&self, name: &str) -> Option<&Item> {
        self.items.get(&self.key(name)?)
    }

    /// The name by which the view has a file, which can spell a letter the other way.
    fn known(&self, name: &str) -> Option<Arc<str>> {
        let other = || self.dates.keys().find(|known| nfc(known) == nfc(name)).cloned();
        self.key(name).map(|key| key.1).or_else(|| if name.is_ascii() { None } else { other() })
    }

    /// Reads these notes at once, without listing the folder unless another file could stand for one of them. Tells whether it did.
    fn reload(&mut self, names: &[String]) -> Result<bool, SnapshotError> {
        let folder = self.path();
        let is_listed = |name: &&String| {
            let path = Path::new(name);
            let is_note = self.folder == Folder::Recordings || !is_derived_audio(path);
            is_note && !name.starts_with('.') && is_listed_extension(&extension_lowercased(path))
        };
        let mut files = Vec::new();
        // Of files that came or went: how many files the note has when nothing else is a file of it.
        let mut alone: HashMap<String, usize> = HashMap::new();
        for name in names.iter().filter(is_listed) {
            let there = name_on_disk(&folder, name);
            let known = self.known(there.as_deref().unwrap_or(name));
            if there.as_deref() != known.as_deref() {
                let count = alone.entry(session(name)).or_insert(1);
                *count = (*count).min(there.iter().count());
            }
            files.push((there, known));
        }
        let is_shared = !alone.is_empty() && has_others(&folder, alone);
        if is_shared {
            self.list()?;
        }
        for (there, known) in files {
            if let Some(known) = known.filter(|known| there.as_deref() != Some(&**known)) {
                self.remove(&known);
            }
            let Some(name) = there else { continue };
            if !is_shared {
                self.mark(&name, &NoteFile::of(folder.join(&name)));
            }
            let is_unread = self.item(&name).is_some_and(|item| matches!(item.known, Known::Unread));
            // Without a list only the newest are read, by `tell_newest`.
            if is_unread && self.keep == Keep::All {
                self.read(&name);
            }
        }
        Ok(is_shared)
    }

    // MARK: Reading

    fn open(&self, name: &str) -> (PathBuf, NoteFile, Stamp) {
        let path = self.path().join(name);
        let file = NoteFile::of(path.clone());
        let stamp = file.stamp();
        (path, file, stamp)
    }

    fn read(&mut self, name: &str) {
        let (path, file, stamp) = self.open(name);
        self.read_file(name, &path, &file, stamp);
    }

    /// `stamp` is from before the reading. One note that breaks off must not take the others with it.
    fn read_file(&mut self, name: &str, path: &Path, file: &NoteFile, stamp: Stamp) {
        let reading = self.reading(path, file, &stamp);
        self.keep_reading(name, stamp, reading);
    }

    fn reading(&self, path: &Path, file: &NoteFile, stamp: &Stamp) -> Option<Reading> {
        if !stamp.has_file() {
            return None;
        }
        catch_unwind(AssertUnwindSafe(|| (self.read)(path, file, self.wanted))).ok()
    }

    fn keep_reading(&mut self, name: &str, stamp: Stamp, reading: Option<Reading>) {
        if !stamp.has_file() {
            return self.remove(name);
        }
        self.readings += 1;
        self.outdate();
        let Some((mut key, mut item)) = self.key(name).and_then(|key| self.items.remove_entry(&key)) else { return };
        item.stamp = Some(stamp).filter(|_| reading.as_ref().is_some_and(|reading| reading.is_whole));
        item.reading = self.readings;
        if let Some(reading) = &reading {
            key.0 = reading.date;
            self.dates.insert(key.1.clone(), reading.date);
        }
        item.known = reading.and_then(|reading| reading.face).map_or(Known::Hidden, |face| Known::Row(Box::new(face)));
        self.changed.insert(key.1.clone());
        self.items.insert(key, item);
    }

    /// The next notes to read for what is asked, at most `most`, and how many there are.
    fn unread(&self, look: &Look, most: usize) -> (Vec<Arc<str>>, usize) {
        let only = look.only.unwrap_or(Only::All);
        let (mut next, mut left, mut counted) = (Vec::new(), 0, 0);
        if self.keep == Keep::Newest {
            return (next, left);
        }
        for ((_, name), item) in self.items.iter().rev() {
            let is_asked = look.rows.is_none_or(|rows| counted < rows);
            match &item.known {
                // A row the window has is kept up to date, wherever it stands.
                Known::Unread if is_asked && only.may_admit(name) || self.told.contains(name) => {
                    left += 1;
                    counted += 1;
                    if next.len() < most {
                        next.push(name.clone());
                    }
                }
                Known::Row(face) if only.admits(name, face) => counted += 1,
                _ => {}
            }
        }
        (next, left)
    }

    fn step(&mut self, look: &Look) {
        for (index, name) in self.unread(look, STEP).0.iter().enumerate() {
            let (path, file, stamp) = self.open(name);
            // One of megabytes has a step of its own: a save waits no longer than for that.
            let is_large = stamp.sidecar_len() > LARGE_SIDECAR;
            if is_large && index > 0 {
                break;
            }
            self.read_file(name, &path, &file, stamp);
            if is_large {
                break;
            }
        }
    }

    /// Every thread takes each fourth note, so that the long chats of one day are not all in one of them.
    fn hurry(&mut self, look: &Look) {
        let names = self.unread(look, HURRIED_STEP).0;
        let view = &*self;
        let readings: Vec<_> = thread::scope(|scope| {
            let readers: Vec<_> = (0..HURRIED_READERS.min(names.len())).map(|first| {
                let names = names.iter().skip(first).step_by(HURRIED_READERS);
                scope.spawn(move || names.map(|name| {
                    let (path, file, stamp) = view.open(name);
                    let reading = view.reading(&path, &file, &stamp);
                    (name, stamp, reading)
                }).collect::<Vec<_>>())
            }).collect();
            // What a broken-off thread had stays unread, and is asked for again.
            readers.into_iter().flat_map(|reader| reader.join().unwrap_or_default()).collect()
        });
        for (name, stamp, reading) in readings {
            self.keep_reading(name, stamp, reading);
        }
    }

    // MARK: Telling

    /// The newest notes, newest first, and whether there is an older one. Reads those that are not read yet.
    fn window(&mut self, asked: Newest) -> (Vec<Arc<str>>, bool) {
        let mut names = Vec::new();
        let mut at: Option<(i64, Arc<str>)> = None;
        loop {
            let below = at.as_ref().map_or(Unbounded, Excluded);
            let Some((key, item)) = self.items.range((Unbounded, below)).next_back() else { return (names, false) };
            let ((date, name), mut is_row) = (key.clone(), matches!(item.known, Known::Row(_)));
            if matches!(item.known, Known::Unread) {
                self.read(&name);
                is_row = self.item(&name).is_some_and(|item| matches!(item.known, Known::Row(_)));
                match self.dates.get(&name).copied() {
                    Some(read) if read == date => {}
                    // It is newer than its files say, so it belongs further up.
                    Some(read) if read > date => {
                        (names, at) = (Vec::new(), None);
                        continue;
                    }
                    // Older, or gone: it comes later or never.
                    _ => {
                        at = Some((date, name));
                        continue;
                    }
                }
            }
            if is_row {
                if names.len() >= asked.least && asked.since.is_none_or(|since| date < since) {
                    return (names, true);
                }
                names.push(name.clone());
            }
            at = Some((date, name));
        }
    }

    /// `None` when the window has them already.
    fn tell_newest(&mut self, asked: Newest) -> Option<Vec<Value>> {
        let folder = self.path();
        let (names, has_older) = self.window(asked);
        let pictures_at = FolderStamp::of(&folder);
        let is_moved = pictures_at != self.pictures_at;
        let before: Vec<Arc<str>> = self.newest.iter().map(|held| held.name.clone()).collect();
        let mut held: HashMap<Arc<str>, Held> = self.newest.drain(..).map(|held| (held.name.clone(), held)).collect();
        let recordings: Vec<&str> = names.iter().map(|name| &**name)
            .filter(|name| NoteKind::of(Path::new(name)) == NoteKind::Audio && (is_moved || !held.contains_key(*name)))
            .collect();
        let taken = if recordings.is_empty() { HashMap::new() } else { screenshot_names(&folder, &recordings) };

        let mut is_changed = Some(has_older) != self.has_older;
        for name in &names {
            let Some(reading) = self.item(name).map(|item| item.reading) else { continue };
            let known = held.remove(name);
            let pictures = match NoteKind::of(Path::new(&**name)) {
                NoteKind::Image | NoteKind::Pdf => vec![name.to_string()],
                NoteKind::Audio => match (taken.get(session_base(&file_base(Path::new(&**name)))), &known) {
                    (Some(pictures), _) => pictures.clone(),
                    (None, Some(known)) => known.pictures.clone(),
                    (None, None) => Vec::new(),
                },
                _ => Vec::new(),
            };
            let next = match known {
                Some(known) if known.reading == reading && known.pictures == pictures => known,
                known => {
                    let (path, _, stamp) = self.open(name);
                    let note = catch_unwind(AssertUnwindSafe(|| view::note(&self.store, &path, &pictures, false))).ok().flatten();
                    // Gone since it was read: the next look will find that out.
                    let Some(note) = note else { continue };
                    is_changed |= known.is_none_or(|known| known.note != note);
                    // Changed since it was read: were it changed back, nothing would tell that this note is not that one.
                    if let Some(item) = self.key(name).and_then(|key| self.items.get_mut(&key)) {
                        item.stamp = item.stamp.take().filter(|read| *read == stamp);
                    }
                    Held { name: name.clone(), reading, pictures, note }
                }
            };
            self.newest.push(next);
        }
        is_changed |= !self.newest.iter().map(|held| &held.name).eq(&before);
        self.pictures_at = pictures_at;
        self.has_older = Some(has_older);
        is_changed.then(|| self.newest.iter().map(|held| held.note.clone()).collect())
    }

    /// The rows that differ from what the window has, newest first, and the names of those it must drop.
    fn tell_rows(&mut self) -> (Vec<Value>, Vec<String>) {
        let changed = std::mem::take(&mut self.changed);
        if self.keep == Keep::Newest {
            return (Vec::new(), Vec::new());
        }
        let folder = self.path();
        let (mut rows, mut gone) = (Vec::new(), Vec::new());
        for name in changed {
            let Some(key) = self.key(&name) else {
                gone.extend(self.told.take(&name).map(|name| name.to_string()));
                continue;
            };
            match self.items.get(&key).map(|item| &item.known) {
                Some(Known::Row(face)) => {
                    let told = row(&stable_id(&self.store, &folder.join(&*name)), &name, key.0, face);
                    self.told.insert(name);
                    rows.push((key, told));
                }
                // Read again soon; until then the window keeps the row it has.
                Some(Known::Unread) => {}
                _ => gone.extend(self.told.take(&name).map(|name| name.to_string())),
            }
        }
        rows.sort_unstable_by(|a, b| b.0.cmp(&a.0));
        gone.sort_unstable();
        (rows.into_iter().map(|(_, row)| row).collect(), gone)
    }

    /// The notes whose words hold `query`, newest first, and how many are not read yet. A plain scan. `None` for a view
    /// that keeps no words.
    pub(crate) fn find(&self, query: &str) -> Option<(Vec<String>, usize)> {
        if !self.wanted.folded || self.keep == Keep::Newest {
            return None;
        }
        let query = view::fold(query);
        let (mut found, mut left) = (Vec::new(), 0);
        for ((_, name), item) in self.items.iter().rev() {
            match &item.known {
                Known::Unread => left += 1,
                Known::Row(face) if face.folded.as_ref().is_some_and(|words| view::holds(words, &query)) => {
                    found.push(name.to_string());
                }
                _ => {}
            }
        }
        Some((found, left))
    }
}

/// What the names of all files of one note have in common.
fn session(name: &str) -> String {
    nfc(session_base(&file_base(Path::new(name)))).into_owned()
}

/// Whether a note has more files than `alone` says, so that the listing decides which of them stands for it.
fn has_others(folder: &Path, mut alone: HashMap<String, usize>) -> bool {
    // If it cannot be read, the listing says why.
    let Ok(entries) = fs::read_dir(folder) else { return true };
    entries.flatten().any(|entry| {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || !is_listed_extension(&extension_lowercased(Path::new(&name))) {
            return false;
        }
        match alone.get_mut(&session(&name)) {
            Some(0) => true,
            Some(count) => {
                *count -= 1;
                false
            }
            None => false,
        }
    })
}

/// The name of a file as its folder has it: a Mac opens it by another spelling too.
fn name_on_disk(folder: &Path, name: &str) -> Option<String> {
    let path = folder.join(name);
    if !path.is_file() {
        return None;
    }
    let real = path.canonicalize().ok().and_then(|real| Some(real.file_name()?.to_str()?.to_string()));
    // Of a link it is the name of another file.
    Some(real.filter(|real| view::fold(real) == view::fold(name)).unwrap_or_else(|| name.to_string()))
}

/// A row says what is so; what is not is left out, because there are thousands of them.
fn row(id: &str, name: &str, date: i64, face: &Face) -> Value {
    let mut row = json!({
        "file":name, "id":id, "date":date, "kind":NoteKind::of(Path::new(name)).as_str(), "preview":face.preview, "head":face.heading,
        "minutes":face.minutes, "sidecar":face.sidecar,
    });
    let further = [
        ("duration", face.duration.map(|seconds| json!(seconds))),
        ("needs_run", face.needs_run.then_some(json!(true))),
        ("chat", face.is_chat.then_some(json!(true))),
        ("trashed_at", face.trashed_at.map(|at| json!(at))),
        ("state", (face.state != view::State::Text).then(|| json!(face.state))),
    ];
    for (key, value) in further {
        if let Some(value) = value {
            row[key] = value;
        }
    }
    row
}

#[cfg(test)]
mod tests;
