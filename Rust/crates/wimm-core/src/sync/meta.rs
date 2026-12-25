//! Under which id a note is in iCloud, and how this device names itself there.
//!
//! The id stands in the sidecar. A pass asks for it for every note of the library, and some sidecars hold megabytes of
//! text, so what one said is kept for as long as its stamp stays, also between two starts (`sync/sync_id_cache.tsv`).

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, MutexGuard};

use chrono::{SecondsFormat, TimeDelta};
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::{json, Value};
use uuid::Uuid;

use super::scan::notes_in;
use super::Time;
use crate::identity::RECORDING_ID_KEY;
use crate::letters::swift_trim;
use crate::registry::percent_decoded;
use crate::sidecar::{self, write_atomically, Refusal, Sidecar};
use crate::store::{move_new, sidecar_path};
use crate::Store;

const ID: &str = "syncId";
const UPDATED_AT: &str = "syncUpdatedAt";
/// Of a note that every device made itself out of another note's file, under the same id.
const SPLIT_OFF: [&str; 2] = ["splitFrom", "sameBaseSplit"];

// MARK: - Paths

/// The file that a stored path names: relative to the library, absolute, or a URL.
pub(crate) fn resolve_stored_path(store: &Store, path: &str) -> PathBuf {
    if let Some(at) = path.split_once("://").and_then(|(_, rest)| rest.find('/').map(|slash| &rest[slash..])) {
        let at = at.split(['?', '#']).next().unwrap_or(at);
        return PathBuf::from(percent_decoded(at).unwrap_or_else(|| at.to_string()));
    }
    let file = store.base_dir().join(path);
    if let Some(name) = path.strip_prefix("Recordings/").and_then(portable_name).filter(|_| !file.exists()) {
        let renamed = store.recordings_dir().join(name);
        if renamed.exists() {
            return renamed;
        }
    }
    file
}

/// `recording_2026-07-22T22:19:11Z.m4a` with `-` for each `:`: old iPhone files got new names, the ledger kept the old.
fn portable_name(name: &str) -> Option<String> {
    let stamp = name.strip_prefix("recording_")?.get(..20)?;
    let fits = stamp.bytes().zip(*b"0000-00-00T00:00:00Z").all(|(byte, wanted)| match wanted {
        b'0' => byte.is_ascii_digit(),
        _ => byte == wanted,
    });
    let rest = &name["recording_".len() + 20..];
    let is_whole = fits && !name.contains('/') && (rest.is_empty() || rest.starts_with(['.', '_']));
    is_whole.then(|| format!("recording_{}{rest}", stamp.replace(':', "-")))
}

// MARK: - The id

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct SyncId {
    pub(crate) id: String,
    /// It is the sidecar's `syncId`. Otherwise it is the id that every note gets when it is made, and tells nothing of a
    /// record in iCloud.
    pub(crate) is_explicit: bool,
}

/// Reads the sidecar once in every process, for `is_explicit`. A pass over many notes asks `id_of`.
pub(crate) fn sync_id(_store: &Store, file: &Path) -> Option<SyncId> {
    let sidecar = sidecar_path(file);
    let facts = facts(&sidecar, Stamp::of(&sidecar), true)?;
    Some(SyncId { id: facts.id?, is_explicit: facts.is_explicit == Some(true) })
}

pub(crate) fn id_of(file: &Path) -> Option<String> {
    let sidecar = sidecar_path(file);
    facts(&sidecar, Stamp::of(&sidecar), false)?.id
}

/// Such notes stay on the device until they are edited: the others have their own.
pub(crate) fn is_split_off(file: &Path) -> bool {
    let sidecar = sidecar_path(file);
    facts(&sidecar, Stamp::of(&sidecar), false).is_some_and(|facts| facts.is_split_off)
}

/// The note's id, written down as its `syncId` if it was not yet.
pub(crate) fn assign(_store: &Store, file: &Path, now: Time) -> Result<String, Refusal> {
    let sidecar = sidecar_path(file);
    let locked = sidecar::lock_existing(file, &sidecar)?;
    let text = |key: &str| locked.fields.get(key).and_then(Value::as_str).map(String::from);
    let known = Facts::new(text(ID), text(RECORDING_ID_KEY), false);
    // A blank `syncId` is there too, and is none.
    let is_written = known.id.is_some() && known.is_explicit == Some(true);
    let id = known.id.unwrap_or_else(|| Uuid::new_v4().to_string().to_uppercase());
    if !is_written {
        locked.store(identified(&locked.fields, &id, now))?;
    }
    Ok(id)
}

/// Makes the note the one that is `id` in iCloud.
pub(crate) fn set(file: &Path, id: &str, updated: Time) -> Result<(), Refusal> {
    let sidecar = sidecar_path(file);
    let locked = sidecar::lock_existing(file, &sidecar)?;
    locked.store(identified(&locked.fields, id, updated)).map(|_| ())
}

fn identified(fields: &Sidecar, id: &str, updated: Time) -> Sidecar {
    let mut fields = fields.clone();
    // Rounded, as Swift's formatter does.
    let updated = (updated + TimeDelta::microseconds(500)).to_rfc3339_opts(SecondsFormat::Millis, true);
    fields.insert(ID.into(), json!(id));
    fields.insert(UPDATED_AT.into(), json!(updated));
    // 36 characters: `Uuid` also reads spellings that Swift does not.
    if !fields.contains_key(RECORDING_ID_KEY) && id.len() == 36 && Uuid::try_parse(id).is_ok() {
        fields.insert(RECORDING_ID_KEY.into(), json!(id));
    }
    fields
}

/// The notes of the library by id. Of two with one id, the first by name.
pub(crate) fn ids_on_disk(store: &Store) -> HashMap<String, PathBuf> {
    let cache = IdCache::load(store);
    let recordings = store.recordings_dir();
    // Not as the library lists them: a note that the Finder hides is here all the same.
    let mut files: Vec<PathBuf> = notes_in(&recordings).values().map(|name| recordings.join(name)).collect();
    files.sort_by(|one, other| one.file_name().cmp(&other.file_name()));
    let mut ids = HashMap::with_capacity(files.len());
    for file in files {
        let sidecar = sidecar_path(&file);
        if let Some(id) = cache.id_of(&sidecar, Stamp::of(&sidecar)) {
            ids.entry(id).or_insert(file);
        }
    }
    ids
}

// MARK: - What a sidecar says

#[derive(Debug, Clone, PartialEq)]
struct Facts {
    /// As it is written, never blank.
    id: Option<String>,
    /// `None`: this comes from the file of the cache, which does not say.
    is_explicit: Option<bool>,
    is_split_off: bool,
}

impl Facts {
    /// A blank `syncId` is no id, and hides the note's own.
    fn new(sync: Option<String>, note: Option<String>, is_split_off: bool) -> Facts {
        let is_explicit = Some(sync.is_some());
        Facts { id: sync.or(note).filter(|id| !swift_trim(id).is_empty()), is_explicit, is_split_off }
    }
}

/// Skips over the rest of the sidecar without keeping it: a pass may have to read all of them.
impl<'de> Deserialize<'de> for Facts {
    fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Facts, D::Error> {
        struct Keys;
        impl<'de> Visitor<'de> for Keys {
            type Value = Facts;

            fn expecting(&self, to: &mut fmt::Formatter) -> fmt::Result {
                to.write_str("a sidecar")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Facts, A::Error> {
                let (mut sync, mut note, mut is_split_off) = (None, None, false);
                while let Some(key) = map.next_key::<String>()? {
                    // What is no text is no id.
                    match key.as_str() {
                        ID => sync = map.next_value::<Value>()?.as_str().map(String::from),
                        RECORDING_ID_KEY => note = map.next_value::<Value>()?.as_str().map(String::from),
                        key => {
                            is_split_off |= SPLIT_OFF.contains(&key);
                            map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Facts::new(sync, note, is_split_off))
            }
        }
        from.deserialize_map(Keys)
    }
}

/// `stamp` is the sidecar's own now. `None` if it cannot be read.
fn facts(sidecar: &Path, stamp: Option<Stamp>, with_origin: bool) -> Option<Facts> {
    if let Some(known) = stamp.and_then(|stamp| cache().answer(sidecar, stamp)) {
        if !with_origin || known.id.is_none() || known.is_explicit.is_some() {
            return Some(known);
        }
    }
    let facts: Facts = serde_json::from_slice(&fs::read(sidecar).ok()?).ok()?;
    // Only if nobody wrote it meanwhile.
    if let Some(stamp) = stamp.filter(|stamp| Stamp::of(sidecar) == Some(*stamp)) {
        cache().keep(sidecar, stamp, facts.clone());
    }
    Some(facts)
}

// MARK: - The cache

/// A file or folder with the same stamp has not changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Stamp {
    pub(crate) inode: u64,
    pub(crate) size: i64,
    pub(crate) seconds: i64,
    pub(crate) nanoseconds: i64,
}

impl Stamp {
    /// A link counts as its target.
    pub(crate) fn of(path: &Path) -> Option<Stamp> {
        let entry = fs::metadata(path).ok()?;
        Some(Stamp { inode: entry.ino(), size: entry.size() as i64, seconds: entry.mtime(), nanoseconds: entry.mtime_nsec() })
    }
}

struct Known {
    stamp: Stamp,
    facts: Facts,
    /// By this process. Nobody asks for a note that is gone.
    is_asked: bool,
    is_saved: bool,
}

/// By the sidecar's path, of all libraries of this process.
#[derive(Default)]
struct Cache {
    known: HashMap<PathBuf, Known>,
    loaded: HashSet<PathBuf>,
}

impl Cache {
    fn answer(&mut self, sidecar: &Path, stamp: Stamp) -> Option<Facts> {
        let known = self.known.get_mut(sidecar).filter(|known| known.stamp == stamp)?;
        known.is_asked = true;
        Some(known.facts.clone())
    }

    fn keep(&mut self, sidecar: &Path, stamp: Stamp, facts: Facts) {
        let is_saved = self.known.get(sidecar).is_some_and(|known| known.is_saved && known.stamp == stamp);
        self.known.insert(sidecar.to_path_buf(), Known { stamp, facts, is_asked: true, is_saved });
    }
}

static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Mutex::default);

fn cache() -> MutexGuard<'static, Cache> {
    CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Another first line means another format: everything is read again.
const HEADER: &str = "wimm-sync-id-cache 1";
const HAS_ID: u8 = 2;
const IS_SPLIT_OFF: u8 = 1;

/// The cache of one library, with what the last process saved.
pub(crate) struct IdCache {
    library: PathBuf,
}

impl IdCache {
    /// Reads the file at the first call of a process. A damaged one only means that the sidecars are read again.
    pub(crate) fn load(store: &Store) -> IdCache {
        let library = store.base_dir().to_path_buf();
        let mut cache = cache();
        if cache.loaded.insert(library.clone()) {
            let saved = fs::read(file(&library)).unwrap_or_default();
            let mut lines = saved.split(|byte| *byte == b'\n').map(String::from_utf8_lossy);
            if lines.next().is_some_and(|line| line == HEADER) {
                for (relative, known) in lines.filter_map(|line| parsed(&line)) {
                    // What this process read itself is newer.
                    cache.known.entry(library.join(relative)).or_insert(known);
                }
            }
        }
        IdCache { library }
    }

    /// For a pass that holds the sidecar's stamp already: an unchanged one then costs no system call.
    pub(crate) fn id_of(&self, sidecar: &Path, stamp: Option<Stamp>) -> Option<String> {
        facts(sidecar, stamp, false)?.id
    }

    /// Writes only what the file does not hold yet. `is_complete`: the pass asked for every note of the library, so what
    /// nobody asked for is of notes that are gone, and is dropped. An error is a line for the log.
    pub(crate) fn save(&self, is_complete: bool) -> Result<(), String> {
        let text = {
            let mut cache = cache();
            let ours = |path: &Path| path.starts_with(&self.library);
            let is_stale = |known: &Known| is_complete && !known.is_asked;
            if !cache.known.iter().any(|(path, known)| ours(path) && (!known.is_saved || is_stale(known))) {
                return Ok(());
            }
            cache.known.retain(|path, known| !ours(path) || !is_stale(known));
            let mut text = format!("{HEADER}\n");
            for (path, known) in cache.known.iter_mut() {
                let Ok(relative) = path.strip_prefix(&self.library) else { continue };
                known.is_saved = true;
                text.extend(relative.to_str().and_then(|relative| line(relative, known)));
            }
            text
        };
        let file = file(&self.library);
        let written = file.parent().map_or(Ok(()), fs::create_dir_all).and_then(|()| write_atomically(&file, text.as_bytes(), None));
        written.map_err(|error| {
            for (_, known) in cache().known.iter_mut().filter(|(path, _)| path.starts_with(&self.library)) {
                known.is_saved = false;
            }
            format!("[CloudSync] sync id cache not saved: {error}")
        })
    }
}

fn file(library: &Path) -> PathBuf {
    library.join("sync/sync_id_cache.tsv")
}

/// `None` for a name or an id that would break the line: it is read again next time.
fn line(relative: &str, known: &Known) -> Option<String> {
    let Known { stamp, facts, .. } = known;
    let id = facts.id.as_deref().unwrap_or_default();
    if relative.is_empty() || [relative, id].iter().any(|field| field.contains(['\t', '\n', '\r'])) {
        return None;
    }
    let flags = if facts.is_split_off { IS_SPLIT_OFF } else { 0 } | if facts.id.is_some() { HAS_ID } else { 0 };
    Some(format!("{}\t{}\t{}\t{}\t{flags}\t{id}\t{relative}\n", stamp.inode, stamp.size, stamp.seconds, stamp.nanoseconds))
}

fn parsed(line: &str) -> Option<(String, Known)> {
    let fields: Vec<&str> = line.splitn(7, '\t').collect();
    let [inode, size, seconds, nanoseconds, flags, id, relative] = fields[..] else { return None };
    let stamp = Stamp {
        inode: inode.parse().ok()?,
        size: size.parse().ok()?,
        seconds: seconds.parse().ok()?,
        nanoseconds: nanoseconds.parse().ok()?,
    };
    let flags: u8 = flags.parse().ok()?;
    let facts = Facts { id: (flags & HAS_ID != 0).then(|| id.to_string()), is_explicit: None, is_split_off: flags & IS_SPLIT_OFF != 0 };
    let is_plain = !relative.is_empty() && !relative.starts_with('/');
    is_plain.then(|| (relative.to_string(), Known { stamp, facts, is_asked: false, is_saved: true }))
}

// MARK: - This device

/// `sync/device_id.txt`, made at the first call. Two programs that make it at once agree on one.
/// `None` while the file is there and cannot be read or written.
pub(crate) fn known_device_id(store: &Store) -> Option<String> {
    let folder = store.base_dir().join("sync");
    let file = folder.join("device_id.txt");
    let new = Uuid::new_v4().to_string().to_uppercase();
    for _ in 0..3 {
        let made = match fs::read(&file) {
            Ok(bytes) => match std::str::from_utf8(&bytes).map(swift_trim) {
                Ok(id) if !id.is_empty() => return Some(id.to_string()),
                _ => write_atomically(&file, new.as_bytes(), None),
            },
            // Whole before it has its name: nobody reads half an id.
            Err(error) if error.kind() == ErrorKind::NotFound => {
                let whole = folder.join(format!(".device_id-{new}"));
                let written = fs::create_dir_all(&folder).and_then(|()| fs::write(&whole, &new));
                let moved = written.and_then(|()| move_new(&whole, &file));
                if moved.is_err() {
                    let _ = fs::remove_file(&whole);
                }
                moved
            }
            // It is there. An iPhone that was not unlocked yet cannot read it.
            Err(_) => break,
        };
        if made.is_err_and(|error| error.kind() != ErrorKind::AlreadyExists) {
            break;
        }
    }
    None
}

/// Another one for this call alone where the lasting one cannot be had.
pub(crate) fn device_id(store: &Store) -> String {
    known_device_id(store).unwrap_or_else(|| Uuid::new_v4().to_string().to_uppercase())
}

#[cfg(test)]
mod tests;
