//! What a view has read, left on the disk for the next start of the app.
//!
//! A row is taken over only while the files it was read from are the same ones, the clock is in the same zone and the
//! code is the code that wrote it. Anything else, and a file that is damaged or missing, only means reading again.

use std::collections::HashMap;
use std::fs;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::thread::{self, JoinHandle};

use serde::{Deserialize, Serialize};

use super::Zone;
use crate::library::Stamp;
use crate::sidecar::write_atomically;
use crate::store::Store;
use crate::view::Face;

const CODE: &str = env!("WIMM_CORE_CODE");

#[derive(Serialize, Deserialize)]
struct Page<Rows> {
    code: String,
    zone: Zone,
    rows: Rows,
}

/// A note, or `None` for a file that no list shows.
#[derive(Serialize, Deserialize)]
pub(super) struct Row<Name, Of> {
    pub name: Name,
    stamp: u64,
    pub date: i64,
    pub face: Option<Of>,
}

fn brief(stamp: &Stamp) -> u64 {
    let mut hasher = DefaultHasher::new();
    stamp.hash(&mut hasher);
    hasher.finish()
}

impl<Name, Of> Row<Name, Of> {
    pub(super) fn new(name: Name, stamp: &Stamp, date: i64, face: Option<Of>) -> Row<Name, Of> {
        Row { name, stamp: brief(stamp), date, face }
    }

    pub(super) fn is_of(&self, stamp: &Stamp) -> bool {
        self.stamp == brief(stamp)
    }
}

pub(super) type Kept = HashMap<String, Row<String, Face>>;

pub(super) fn file(store: &Store) -> PathBuf {
    store.base_dir().join("Cache/StudioLibrary/rows.json")
}

/// By name. Empty when there is nothing to take over.
pub(super) fn load(store: &Store, zone: Zone) -> Kept {
    let page = fs::read(file(store)).ok().and_then(|bytes| serde_json::from_slice::<Page<Vec<Row<String, Face>>>>(&bytes).ok());
    let page = page.filter(|page| page.code == CODE && page.zone == zone);
    page.map(|page| page.rows.into_iter().map(|row| (row.name.clone(), row)).collect()).unwrap_or_default()
}

/// Writes on a thread of its own: the answer that has the last rows does not wait for the disk.
pub(super) fn save(store: &Store, zone: Zone, rows: Vec<Row<&str, &Face>>) -> Option<JoinHandle<()>> {
    let file = file(store);
    let page = serde_json::to_vec(&Page { code: CODE.to_string(), zone, rows }).ok()?;
    // Without the file the next start only takes longer.
    thread::Builder::new().spawn(move || drop(write(&file, &page))).ok()
}

/// For the owner only: the first words of every note are in it.
fn write(file: &Path, page: &[u8]) -> io::Result<()> {
    if let Some(folder) = file.parent() {
        fs::create_dir_all(folder)?;
        fs::set_permissions(folder, fs::Permissions::from_mode(0o700))?;
    }
    write_atomically(file, page, Some(fs::Permissions::from_mode(0o600)))
}
