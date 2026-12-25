//! What file sessions keep as evidence: every document, registry and packet once, cut into
//! compressed chunks that sessions share, in `SecretarySessionArchive/objects.sqlite3`. The caller
//! holds the archive's lock. Swift wrote the same tables, so its archives open here.
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_int, c_void, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr;

use crate::receipts::digest;

/// Data at least this long is cut where its rows or paragraphs begin, so that a small change
/// leaves the other chunks as they were.
const CHUNK: usize = 65_536;

/// One piece of data as a session's manifest names it.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Reference {
    pub(crate) sha256: String,
    pub(crate) bytes: usize,
    /// The checksum of the list of chunks; sessions of older builds have none.
    pub(crate) map: Option<String>,
}

pub(crate) struct Archive {
    database: Database,
    chunks: HashMap<String, i64>,
}

impl Archive {
    /// The archive to write to, made when there is none.
    pub(crate) fn create(root: &Path) -> Result<Archive, String> {
        let archive = Archive::opened(root, OPEN_READWRITE | OPEN_CREATE)?;
        // Before the tables: a database that has them does not take the first one any more.
        archive.database.execute("PRAGMA auto_vacuum=INCREMENTAL")?;
        archive.database.execute("PRAGMA synchronous=FULL")?;
        archive.database.execute("CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, sha TEXT UNIQUE NOT NULL, size INTEGER NOT NULL, data BLOB NOT NULL)")?;
        archive.database.execute("CREATE TABLE IF NOT EXISTS blobs(sha TEXT PRIMARY KEY, size INTEGER NOT NULL, refs BLOB NOT NULL)")?;
        Ok(archive)
    }

    /// The archive that is there. It is opened for writing even to read: only so can SQLite undo
    /// what a killed writer left half done.
    pub(crate) fn open(root: &Path) -> Result<Archive, String> {
        Archive::opened(root, OPEN_READWRITE)
    }

    fn opened(root: &Path, flags: c_int) -> Result<Archive, String> {
        Ok(Archive { database: Database::open(&root.join("objects.sqlite3"), flags)?, chunks: HashMap::new() })
    }

    /// `work` inside one transaction: all of it is kept, or nothing.
    pub(crate) fn transaction<T>(&mut self, work: impl FnOnce(&mut Archive) -> Result<T, String>) -> Result<T, String> {
        self.database.execute("BEGIN IMMEDIATE")?;
        let done = work(self).and_then(|value| self.database.execute("COMMIT").map(|()| value));
        if done.is_err() {
            let _ = self.database.execute("ROLLBACK");
            // They may name rows that are gone again.
            self.chunks.clear();
        }
        done
    }

    /// Reads of one state see the same archive, and take its lock once.
    pub(crate) fn reading<T>(&mut self, work: impl FnOnce(&mut Archive) -> Result<T, String>) -> Result<T, String> {
        self.database.execute("BEGIN")?;
        let value = work(self);
        let _ = self.database.execute("COMMIT");
        value
    }

    /// Keeps `bytes`; `boundary` is what a part of long data begins with.
    pub(crate) fn store(&mut self, bytes: &[u8], boundary: Option<&str>) -> Result<Reference, String> {
        let sha256 = digest(bytes);
        let mut known = self.database.prepare("SELECT size,refs FROM blobs WHERE sha=?")?;
        known.text(1, &sha256)?;
        if known.step()? {
            if known.integer(0) != bytes.len() as i64 {
                return Err("Invalid secretary archive object size.".into());
            }
            let map = digest(&decompressed(&known.blob(1), None)?);
            return Ok(Reference { sha256, bytes: bytes.len(), map: Some(map) });
        }
        drop(known);
        let mut ids = Vec::new();
        for part in parts(bytes, boundary) {
            ids.push(self.chunk(part)?);
        }
        let map = serde_json::to_vec(&ids).map_err(|error| error.to_string())?;
        self.database.insert("INSERT INTO blobs(sha,size,refs) VALUES(?,?,?)", &sha256, bytes.len(), &compressed(&map)?)?;
        Ok(Reference { sha256, bytes: bytes.len(), map: Some(digest(&map)) })
    }

    fn chunk(&mut self, part: &[u8]) -> Result<i64, String> {
        let sha = digest(part);
        if let Some(id) = self.chunks.get(&sha) {
            return Ok(*id);
        }
        let mut known = self.database.prepare("SELECT id FROM chunks WHERE sha=?")?;
        known.text(1, &sha)?;
        let id = if known.step()? {
            known.integer(0)
        } else {
            self.database.insert("INSERT INTO chunks(sha,size,data) VALUES(?,?,?)", &sha, part.len(), &compressed(part)?)?
        };
        self.chunks.insert(sha, id);
        Ok(id)
    }

    pub(crate) fn read(&self, reference: &Reference) -> Result<Vec<u8>, String> {
        let mut blob = self.database.prepare("SELECT size,refs FROM blobs WHERE sha=?")?;
        blob.text(1, &reference.sha256)?;
        if !blob.step()? || blob.integer(0) != reference.bytes as i64 {
            return Err("Missing secretary archive data.".into());
        }
        let map = decompressed(&blob.blob(1), None)?;
        if reference.map.as_ref().is_some_and(|expected| *expected != digest(&map)) {
            return Err("Secretary archive chunk inventory checksum mismatch.".into());
        }
        let mut bytes = Vec::with_capacity(reference.bytes);
        let mut chunk = self.database.prepare("SELECT size,data FROM chunks WHERE id=?")?;
        for id in chunk_ids(&map)? {
            chunk.reset();
            chunk.number(1, id)?;
            if !chunk.step()? {
                return Err("Missing secretary archive chunk.".into());
            }
            let size = usize::try_from(chunk.integer(0)).map_err(|_| "Invalid secretary archive chunk size.")?;
            bytes.extend(decompressed(&chunk.blob(1), Some(size))?);
        }
        // Checks every chunk at once.
        if bytes.len() != reference.bytes || digest(&bytes) != reference.sha256 {
            return Err("Secretary archive data checksum mismatch.".into());
        }
        Ok(bytes)
    }

    /// Deletes what no session names. `live` holds the references of every session; one that cannot
    /// be trusted stops the deletion.
    pub(crate) fn collect(&mut self, live: &[Reference]) -> Result<(), String> {
        let mut named: HashMap<&str, Vec<&Reference>> = HashMap::new();
        for reference in live {
            named.entry(&reference.sha256).or_default().push(reference);
        }
        self.transaction(|archive| {
            let (mut unused, mut kept, mut found) = (Vec::new(), HashSet::new(), 0);
            let mut blobs = archive.database.prepare("SELECT sha,refs FROM blobs")?;
            while blobs.step()? {
                let sha = blobs.string(0);
                let Some(references) = named.get(sha.as_str()) else {
                    unused.push(sha);
                    continue;
                };
                found += 1;
                let map = decompressed(&blobs.blob(1), None)?;
                let hash = digest(&map);
                if references.iter().any(|reference| reference.map.as_ref().is_some_and(|expected| *expected != hash)) {
                    return Err("Cannot collect archive data: chunk inventory checksum mismatch.".into());
                }
                // Nothing vouches for this list of chunks but the whole object.
                if let Some(reference) = references.iter().find(|reference| reference.map.is_none()) {
                    archive.read(reference)?;
                }
                kept.extend(chunk_ids(&map)?);
            }
            drop(blobs);
            if found != named.len() {
                return Err("Cannot collect archive data: a referenced object is missing.".into());
            }
            for sha in unused {
                let mut gone = archive.database.prepare("DELETE FROM blobs WHERE sha=?")?;
                gone.text(1, &sha)?;
                gone.step()?;
            }
            let mut rows = archive.database.prepare("SELECT id FROM chunks")?;
            let mut unused = Vec::new();
            while rows.step()? {
                unused.extend(Some(rows.integer(0)).filter(|id| !kept.contains(id)));
            }
            drop(rows);
            let mut gone = archive.database.prepare("DELETE FROM chunks WHERE id=?")?;
            for id in unused {
                gone.reset();
                gone.number(1, id)?;
                gone.step()?;
            }
            Ok(())
        })?;
        self.chunks.clear();
        self.database.execute("PRAGMA incremental_vacuum(256)")
    }
}

fn chunk_ids(map: &[u8]) -> Result<Vec<i64>, String> {
    serde_json::from_slice(map).map_err(|error| format!("The secretary archive's list of chunks cannot be read ({error})."))
}

fn parts<'a>(bytes: &'a [u8], boundary: Option<&str>) -> Vec<&'a [u8]> {
    let Some(boundary) = boundary.filter(|_| bytes.len() > CHUNK) else { return bytes.chunks(CHUNK).collect() };
    let (mut parts, mut start, mut search) = (Vec::new(), 0, 0);
    while let Some(at) = find(&bytes[search..], boundary.as_bytes()).map(|at| at + search) {
        parts.push(&bytes[start..at]);
        (start, search) = (at, at + boundary.len());
    }
    parts.push(&bytes[start..]);
    parts.retain(|part| !part.is_empty());
    parts
}

fn find(bytes: &[u8], what: &[u8]) -> Option<usize> {
    bytes.windows(what.len()).position(|window| window == what)
}

// MARK: - Compression

const LZFSE: u32 = 0x801;
/// DEFLATE without a header.
const ZLIB: u32 = 0x205;

#[link(name = "compression")]
extern "C" {
    fn compression_encode_buffer(to: *mut u8, room: usize, from: *const u8, size: usize, scratch: *mut c_void, algorithm: u32) -> usize;
    fn compression_decode_buffer(to: *mut u8, room: usize, from: *const u8, size: usize, scratch: *mut c_void, algorithm: u32) -> usize;
}

pub(crate) fn compressed(bytes: &[u8]) -> Result<Vec<u8>, String> {
    encoded(bytes, LZFSE)
}

pub(crate) fn deflated(bytes: &[u8]) -> Result<Vec<u8>, String> {
    encoded(bytes, ZLIB)
}

fn encoded(bytes: &[u8], algorithm: u32) -> Result<Vec<u8>, String> {
    let mut out = vec![0; bytes.len() + bytes.len() / 1000 + 4096];
    // SAFETY: both buffers are as long as said, and without a scratch buffer the function makes its own.
    let size = unsafe { compression_encode_buffer(out.as_mut_ptr(), out.len(), bytes.as_ptr(), bytes.len(), ptr::null_mut(), algorithm) };
    if size == 0 {
        return Err("The data could not be compressed.".into());
    }
    out.truncate(size);
    Ok(out)
}

/// `size` is that of the data where it is known. Empty data is never kept compressed.
pub(crate) fn decompressed(bytes: &[u8], size: Option<usize>) -> Result<Vec<u8>, String> {
    let found = decoded(bytes, LZFSE, size.unwrap_or(bytes.len() * 4), size.unwrap_or(usize::MAX - 1));
    found.filter(|found| size.is_none_or(|size| size == found.len())).ok_or_else(|| "Compressed secretary archive data is damaged.".into())
}

/// `None` when it is damaged or longer than `most`.
pub(crate) fn inflated(bytes: &[u8], most: usize) -> Option<Vec<u8>> {
    decoded(bytes, ZLIB, bytes.len() * 8, most)
}

fn decoded(bytes: &[u8], algorithm: u32, likely: usize, most: usize) -> Option<Vec<u8>> {
    let mut room = likely.max(64).min(most) + 1;
    loop {
        let mut out = vec![0; room];
        // SAFETY: both buffers are as long as said, and without a scratch buffer the function makes its own.
        let written = unsafe { compression_decode_buffer(out.as_mut_ptr(), room, bytes.as_ptr(), bytes.len(), ptr::null_mut(), algorithm) };
        // A full buffer may have cut the rest off.
        if written < room {
            out.truncate(written);
            return (written > 0).then_some(out);
        }
        if room > most {
            return None;
        }
        room = room.saturating_mul(4).min(most + 1);
    }
}

// MARK: - SQLite, the system's own

const OPEN_READWRITE: c_int = 0x2;
const OPEN_CREATE: c_int = 0x4;
const OK: c_int = 0;
const ROW: c_int = 100;
const DONE: c_int = 101;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(path: *const c_char, database: *mut *mut c_void, flags: c_int, vfs: *const c_char) -> c_int;
    fn sqlite3_close(database: *mut c_void) -> c_int;
    fn sqlite3_busy_timeout(database: *mut c_void, milliseconds: c_int) -> c_int;
    fn sqlite3_exec(database: *mut c_void, sql: *const c_char, row: *const c_void, context: *mut c_void, error: *mut *mut c_char) -> c_int;
    fn sqlite3_last_insert_rowid(database: *mut c_void) -> i64;
    fn sqlite3_extended_errcode(database: *mut c_void) -> c_int;
    fn sqlite3_prepare_v2(database: *mut c_void, sql: *const c_char, size: c_int, statement: *mut *mut c_void, rest: *mut *const c_char) -> c_int;
    fn sqlite3_step(statement: *mut c_void) -> c_int;
    fn sqlite3_reset(statement: *mut c_void) -> c_int;
    fn sqlite3_finalize(statement: *mut c_void) -> c_int;
    fn sqlite3_bind_text(statement: *mut c_void, index: c_int, text: *const c_char, size: c_int, release: isize) -> c_int;
    fn sqlite3_bind_blob(statement: *mut c_void, index: c_int, bytes: *const c_void, size: c_int, release: isize) -> c_int;
    fn sqlite3_bind_int64(statement: *mut c_void, index: c_int, value: i64) -> c_int;
    fn sqlite3_column_int64(statement: *mut c_void, column: c_int) -> i64;
    fn sqlite3_column_blob(statement: *mut c_void, column: c_int) -> *const c_void;
    fn sqlite3_column_bytes(statement: *mut c_void, column: c_int) -> c_int;
}

/// `SQLITE_TRANSIENT`: SQLite copies what is bound before the call returns.
const COPIED: isize = -1;

struct Database(*mut c_void);

impl Database {
    fn open(path: &Path, flags: c_int) -> Result<Database, String> {
        let name = CString::new(path.as_os_str().as_bytes()).map_err(|error| error.to_string())?;
        let mut database = Database(ptr::null_mut());
        // SAFETY: the name ends in NUL; the handle is closed once, on drop, also after a failure.
        let result = unsafe { sqlite3_open_v2(name.as_ptr(), &mut database.0, flags, ptr::null()) };
        if result != OK {
            return Err(format!("Cannot open the secretary archive database (SQLite {result})."));
        }
        // SAFETY: the handle is open.
        unsafe { sqlite3_busy_timeout(database.0, 10_000) };
        Ok(database)
    }

    fn failed(&self, what: &str) -> String {
        // SAFETY: the handle is open.
        format!("{what} (SQLite {}).", unsafe { sqlite3_extended_errcode(self.0) })
    }

    /// Runs to its end, whatever rows it returns.
    fn execute(&self, sql: &str) -> Result<(), String> {
        let sql = CString::new(sql).map_err(|error| error.to_string())?;
        // SAFETY: the text ends in NUL, and no row or error text is asked for.
        match unsafe { sqlite3_exec(self.0, sql.as_ptr(), ptr::null(), ptr::null_mut(), ptr::null_mut()) } {
            OK => Ok(()),
            _ => Err(self.failed("The secretary archive database refused a change")),
        }
    }

    fn prepare(&self, sql: &str) -> Result<Statement<'_>, String> {
        let mut statement = Statement { raw: ptr::null_mut(), database: self };
        // SAFETY: the text is as long as said; the statement is finalized once, on drop.
        let result = unsafe { sqlite3_prepare_v2(self.0, sql.as_ptr().cast(), sql.len() as c_int, &mut statement.raw, ptr::null_mut()) };
        if result != OK { Err(self.failed("A secretary archive query failed")) } else { Ok(statement) }
    }

    fn insert(&self, sql: &str, sha: &str, size: usize, bytes: &[u8]) -> Result<i64, String> {
        let mut statement = self.prepare(sql)?;
        statement.text(1, sha)?;
        statement.number(2, size as i64)?;
        statement.bytes(3, bytes)?;
        statement.step()?;
        // SAFETY: the handle is open.
        Ok(unsafe { sqlite3_last_insert_rowid(self.0) })
    }
}

impl Drop for Database {
    fn drop(&mut self) {
        // SAFETY: every statement borrows the database, so none is left. NULL is allowed.
        unsafe { sqlite3_close(self.0) };
    }
}

struct Statement<'a> {
    raw: *mut c_void,
    database: &'a Database,
}

/// SAFETY of all calls below: the statement is prepared, and what is bound is copied.
impl Statement<'_> {
    fn bound(&self, result: c_int) -> Result<(), String> {
        if result == OK { Ok(()) } else { Err(self.database.failed("A secretary archive query failed")) }
    }

    fn text(&mut self, index: c_int, text: &str) -> Result<(), String> {
        self.bound(unsafe { sqlite3_bind_text(self.raw, index, text.as_ptr().cast(), text.len() as c_int, COPIED) })
    }

    fn bytes(&mut self, index: c_int, bytes: &[u8]) -> Result<(), String> {
        let size = c_int::try_from(bytes.len()).map_err(|_| "The data is too long for the secretary archive.")?;
        self.bound(unsafe { sqlite3_bind_blob(self.raw, index, bytes.as_ptr().cast(), size, COPIED) })
    }

    fn number(&mut self, index: c_int, value: i64) -> Result<(), String> {
        self.bound(unsafe { sqlite3_bind_int64(self.raw, index, value) })
    }

    /// Whether there is another row.
    fn step(&mut self) -> Result<bool, String> {
        match unsafe { sqlite3_step(self.raw) } {
            ROW => Ok(true),
            DONE => Ok(false),
            _ => Err(self.database.failed("The secretary archive could not be read or written")),
        }
    }

    fn reset(&mut self) {
        unsafe { sqlite3_reset(self.raw) };
    }

    fn integer(&self, column: c_int) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, column) }
    }

    fn blob(&self, column: c_int) -> Vec<u8> {
        unsafe {
            let bytes: *const u8 = sqlite3_column_blob(self.raw, column).cast();
            let size = sqlite3_column_bytes(self.raw, column);
            if bytes.is_null() { Vec::new() } else { std::slice::from_raw_parts(bytes, size as usize).to_vec() }
        }
    }

    fn string(&self, column: c_int) -> String {
        String::from_utf8_lossy(&self.blob(column)).into_owned()
    }
}

impl Drop for Statement<'_> {
    fn drop(&mut self) {
        unsafe { sqlite3_finalize(self.raw) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn registry(changed: usize) -> Vec<u8> {
        let row = |n: usize| format!("    {{\"id\":\"S{n}\",\"why\":\"{}{}\"}}", "Ёж 🦔 хранит текст. ".repeat(8), if n == changed { "new" } else { "old" });
        format!("{{\n  \"sources\": [\n{}\n  ]\n}}", (0..1000).map(row).collect::<Vec<_>>().join(",\n")).into_bytes()
    }

    fn count(archive: &Archive, table: &str) -> i64 {
        let mut rows = archive.database.prepare(&format!("SELECT count(*) FROM {table}")).unwrap();
        assert!(rows.step().unwrap());
        rows.integer(0)
    }

    #[test]
    fn data_comes_back_and_a_changed_row_adds_one_chunk() {
        let root = tempfile::tempdir().unwrap();
        let mut archive = Archive::create(root.path()).unwrap();
        let rows = Some("\n    {");
        let noise: Vec<u8> = (0..200_000u64).map(|n| (n.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8).collect();
        let kept = [(registry(1000), rows), (Vec::new(), None), (noise, None), (b"text".to_vec(), Some("\n\n"))];
        let references: Vec<Reference> =
            archive.transaction(|archive| kept.iter().map(|(bytes, boundary)| archive.store(bytes, *boundary)).collect()).unwrap();
        for (reference, (bytes, _)) in references.iter().zip(&kept) {
            assert_eq!(archive.read(reference).unwrap(), *bytes);
        }
        let before = count(&archive, "chunks");
        archive.transaction(|archive| archive.store(&registry(500), rows)).unwrap();
        assert_eq!(count(&archive, "chunks"), before + 1);
        // Known data is not kept twice, also by another opening of the archive.
        drop(archive);
        let mut again = Archive::create(root.path()).unwrap();
        assert_eq!(again.store(&kept[0].0, rows).unwrap(), references[0]);
        assert_eq!(count(&again, "blobs"), 5);
    }

    #[test]
    fn collecting_keeps_what_is_named_and_stops_at_what_it_cannot_trust() {
        let root = tempfile::tempdir().unwrap();
        let mut archive = Archive::create(root.path()).unwrap();
        let rows = Some("\n    {");
        let first = archive.store(&registry(1), rows).unwrap();
        let second = archive.store(&registry(2), rows).unwrap();
        let old = Reference { map: None, ..first.clone() };
        let missing = Reference { sha256: "0".repeat(64), ..first.clone() };
        let wrong = Reference { map: Some("0".repeat(64)), ..first.clone() };
        for refused in [missing, wrong] {
            archive.collect(&[first.clone(), refused]).unwrap_err();
            assert_eq!((count(&archive, "blobs"), archive.read(&second).unwrap()), (2, registry(2)));
        }
        archive.collect(&[first.clone(), old.clone()]).unwrap();
        assert_eq!((archive.read(&first).unwrap(), archive.read(&old).unwrap()), (registry(1), registry(1)));
        archive.read(&second).unwrap_err();
        let second = archive.store(&registry(2), rows).unwrap();
        assert_eq!(archive.read(&second).unwrap(), registry(2));
    }

    #[test]
    fn compressed_data_opens_again_whatever_its_size() {
        let noise: Vec<u8> = (0..100_000u64).map(|n| (n.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8).collect();
        for bytes in ["{}".as_bytes(), "строка\n".repeat(20_000).as_bytes(), &noise] {
            let packed = compressed(bytes).unwrap();
            assert_eq!(decompressed(&packed, None).unwrap(), bytes);
            assert_eq!(decompressed(&packed, Some(bytes.len())).unwrap(), bytes);
        }
    }

    #[test]
    fn damage_is_noticed_and_a_failed_transaction_leaves_nothing() {
        let root = tempfile::tempdir().unwrap();
        Archive::open(root.path()).err().unwrap();
        let mut archive = Archive::create(root.path()).unwrap();
        let failed: Result<(), String> = archive.transaction(|archive| archive.store(b"gone", None).and(Err("stop".into())));
        assert_eq!((failed.unwrap_err().as_str(), count(&archive, "chunks")), ("stop", 0));
        let kept = archive.store(b"kept", None).unwrap();
        let other = compressed(b"cept").unwrap();
        archive.database.insert("UPDATE chunks SET sha=?,size=?,data=?", "x", 4, &other).unwrap();
        assert!(archive.read(&kept).unwrap_err().contains("checksum"));
        archive.database.insert("UPDATE chunks SET sha=?,size=?,data=?", "x", 9, &other).unwrap();
        assert!(archive.read(&kept).unwrap_err().contains("damaged"));
    }
}
