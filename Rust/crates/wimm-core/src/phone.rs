//! The notes as the iPhone's notification extension reads them. It has 24 MB of
//! memory, so it cannot open the library: the app writes one file, the
//! extension maps it and copies only what it answers with.
//!
//! The file, all numbers little-endian: a header of 64 bytes, the notes' texts,
//! the same texts folded for search, then one row of fixed size per file, newest
//! note first. It is replaced by a rename and never changed in place: a mapped
//! page that disappears would end the extension.
//!
//! A note is answered only while its file and sidecar are the ones it was read
//! from. What changed since waits for the app.

use std::cell::Cell;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufWriter, Seek, SeekFrom, Write};
use std::ops::{Deref, Range};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use chrono::{DateTime, Utc};
use serde_json::{json, Value};

use crate::document::sorted;
use crate::identity::date_from_file_name;
use crate::library::{awaits_transcript, files_with_media, listed_note, NoteFile, SnapshotError};
use crate::phone_create;
use crate::recall::{excerpt, query_stems, score_folded, FoldedText};
use crate::store::sidecar_path;
use crate::{Note, Store};

const MAGIC: &[u8; 8] = b"WIMMNOTE";
const FORMAT: u32 = 1;
/// What a note is read into. **Raise it with any change that gives unchanged
/// files another text, date, folding or idea of an empty note**: the rows of the
/// old file are taken over as they are.
const RULES: u32 = 1;
const HEADER: usize = 64;
const ROW: usize = 204;

const LISTED: u32 = 1;
/// Nothing worth listing: silence, or a recording without its transcript.
const EMPTY: u32 = 2;
const AWAITS_TRANSCRIPT: u32 = 4;
const HAS_SIDECAR: u32 = 8;

const MAX_LIST_BYTES: usize = 23_500;
pub(crate) const MAX_NOTE_BYTES: usize = 12_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PhoneError {
    /// The app has not written the file yet.
    Missing,
    /// Before the first unlock after a restart.
    Locked,
    /// Another version, or damaged. The app writes it anew.
    Outdated,
    NotWritten,
    InvalidRequest,
    LibraryMissing,
    LibraryUnreadable,
    /// Drafts are switched off on the phone.
    CreateDisabled,
    /// A new note could not be written whole.
    NotSaved,
}

fn file(store: &Store) -> PathBuf {
    store.base_dir().join("Cache/VoiceSearch/notes-v1.snapshot")
}

// MARK: - Rows

/// Inode, size, and the times of the last write and the last change.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
struct Stamp([i64; 6]);

impl Stamp {
    /// `None` when there is no such file.
    fn of(path: &Path) -> io::Result<Option<Stamp>> {
        match fs::metadata(path) {
            Ok(m) => Ok(Some(Stamp([
                m.ino() as i64, m.size() as i64, m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(),
            ]))),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
}

/// A note's file and its sidecar, `None` for no sidecar.
type Stamps = (Stamp, Option<Stamp>);

fn stamps(file: &Path) -> Option<Stamps> {
    stamps_with(file, &sidecar_path(file))
}

fn stamps_with(file: &Path, sidecar: &Path) -> Option<Stamps> {
    Some((Stamp::of(file).ok()??, Stamp::of(sidecar).ok()?))
}

/// File name, title, summary, text, text in the picture, live transcript.
const TEXTS: usize = 6;
/// Title, summary, text, text in the picture, live transcript.
const FOLDED: usize = 5;

#[derive(Debug, Clone, PartialEq)]
struct Row {
    /// As printed. Zeros for a file that is no note, such as a canceled recording.
    id: [u8; 36],
    flags: u32,
    /// Milliseconds since 1970.
    date: i64,
    stamps: Stamps,
    texts_at: u64,
    folded_at: u64,
    texts: [u32; TEXTS],
    folded: [u32; FOLDED],
}

impl Row {
    fn write(&self, out: &mut Vec<u8>) {
        let start = out.len();
        out.extend(self.id);
        let sidecar = if self.stamps.1.is_some() { HAS_SIDECAR } else { 0 };
        out.extend((self.flags | sidecar).to_le_bytes());
        out.extend(self.date.to_le_bytes());
        for value in self.stamps.0 .0.into_iter().chain(self.stamps.1.unwrap_or_default().0) {
            out.extend(value.to_le_bytes());
        }
        out.extend(self.texts_at.to_le_bytes());
        out.extend(self.folded_at.to_le_bytes());
        for length in self.texts.into_iter().chain(self.folded) {
            out.extend(length.to_le_bytes());
        }
        debug_assert_eq!(out.len() - start, ROW);
    }

    fn read(bytes: &[u8]) -> Option<Row> {
        let mut input = Input(bytes);
        let id = input.take()?;
        let flags = input.u32()?;
        let date = input.i64()?;
        let mut stamp = || Some(Stamp([input.i64()?, input.i64()?, input.i64()?, input.i64()?, input.i64()?, input.i64()?]));
        let (media, sidecar) = (stamp()?, stamp()?);
        let mut row = Row {
            id, date,
            flags: flags & !HAS_SIDECAR,
            stamps: (media, (flags & HAS_SIDECAR != 0).then_some(sidecar)),
            texts_at: input.i64()? as u64,
            folded_at: input.i64()? as u64,
            texts: [0; TEXTS],
            folded: [0; FOLDED],
        };
        for length in row.texts.iter_mut().chain(&mut row.folded) {
            *length = input.u32()?;
        }
        Some(row)
    }

    fn is(&self, flag: u32) -> bool {
        self.flags & flag != 0
    }
}

struct Input<'a>(&'a [u8]);

impl Input<'_> {
    fn take<const N: usize>(&mut self) -> Option<[u8; N]> {
        let (head, rest) = self.0.split_first_chunk::<N>()?;
        self.0 = rest;
        Some(*head)
    }
    fn u32(&mut self) -> Option<u32> {
        self.take().map(u32::from_le_bytes)
    }
    fn i64(&mut self) -> Option<i64> {
        self.take().map(i64::from_le_bytes)
    }
}

// MARK: - The mapped file

struct Mapping {
    at: *mut libc::c_void,
    length: usize,
}

impl Mapping {
    fn of(file: &File) -> io::Result<Mapping> {
        let length = file.metadata()?.len() as usize;
        if length < HEADER {
            return Err(io::ErrorKind::InvalidData.into());
        }
        // SAFETY: a new private read-only mapping of an open file. The file is
        // only ever replaced by another one, so its pages stay.
        let at = unsafe {
            libc::mmap(std::ptr::null_mut(), length, libc::PROT_READ, libc::MAP_PRIVATE, file.as_raw_fd(), 0)
        };
        if at == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        Ok(Mapping { at, length })
    }
}

impl Deref for Mapping {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        // SAFETY: mapped for reading with this length until `drop`.
        unsafe { std::slice::from_raw_parts(self.at.cast(), self.length) }
    }
}

impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: the mapping made in `of`, once.
        unsafe { libc::munmap(self.at, self.length) };
    }
}

struct Snapshot {
    map: Mapping,
    texts: Range<usize>,
    folded: Range<usize>,
    rows: Range<usize>,
}

impl Snapshot {
    fn open(store: &Store) -> Result<Snapshot, PhoneError> {
        let map = File::open(file(store)).and_then(|file| Mapping::of(&file)).map_err(|error| match error.kind() {
            io::ErrorKind::NotFound => PhoneError::Missing,
            io::ErrorKind::PermissionDenied => PhoneError::Locked,
            _ => PhoneError::Outdated,
        })?;
        let (texts, folded, rows) = Snapshot::layout(&map).ok_or(PhoneError::Outdated)?;
        Ok(Snapshot { map, texts, folded, rows })
    }

    /// The three blocks, which fill the file exactly.
    fn layout(map: &[u8]) -> Option<(Range<usize>, Range<usize>, Range<usize>)> {
        let mut input = Input(map);
        if &input.take::<8>()? != MAGIC || input.u32()? != FORMAT || input.u32()? != RULES {
            return None;
        }
        let mut number = || usize::try_from(input.i64()?).ok();
        let (length, texts, folded, count) = (number()?, number()?, number()?, number()?);
        let folded_at = HEADER.checked_add(texts)?;
        let rows_at = folded_at.checked_add(folded)?;
        let end = rows_at.checked_add(count.checked_mul(ROW)?)?;
        (length == map.len() && end == length).then_some((HEADER..folded_at, folded_at..rows_at, rows_at..end))
    }

    fn len(&self) -> usize {
        self.rows.len() / ROW
    }

    fn row(&self, index: usize) -> Result<Row, PhoneError> {
        let row = self.map[self.rows.clone()].chunks_exact(ROW).nth(index).and_then(Row::read);
        row.ok_or(PhoneError::Outdated)
    }

    fn rows(&self) -> impl Iterator<Item = Result<Row, PhoneError>> + '_ {
        (0..self.len()).map(|index| self.row(index))
    }

    /// The name of the note's file, without a look at its texts.
    fn name(&self, row: &Row) -> Result<&str, PhoneError> {
        let [name] = split(&self.map[self.texts.clone()], row.texts_at, &[row.texts[0]]).ok_or(PhoneError::Outdated)?;
        Ok(name)
    }

    fn texts(&self, row: &Row) -> Result<[&str; TEXTS], PhoneError> {
        split(&self.map[self.texts.clone()], row.texts_at, &row.texts).ok_or(PhoneError::Outdated)
    }

    fn folded(&self, row: &Row) -> Result<[&str; FOLDED], PhoneError> {
        split(&self.map[self.folded.clone()], row.folded_at, &row.folded).ok_or(PhoneError::Outdated)
    }
}

fn split<'a, const N: usize>(block: &'a [u8], at: u64, lengths: &[u32; N]) -> Option<[&'a str; N]> {
    let mut rest = block.get(usize::try_from(at).ok()?..)?;
    let mut out = [""; N];
    for (text, length) in out.iter_mut().zip(lengths) {
        let (head, tail) = rest.split_at_checked(*length as usize)?;
        *text = std::str::from_utf8(head).ok()?;
        rest = tail;
    }
    Some(out)
}

// MARK: - Writing, in the app

pub(crate) struct Published {
    pub notes: usize,
    /// Files that could not be read. They are tried again next time.
    pub failed: usize,
    /// Files read, the others were taken over.
    pub read: usize,
    pub written: bool,
    pub path: PathBuf,
}

/// Whether the extension could read the file now.
pub(crate) fn is_ready(store: &Store) -> bool {
    Snapshot::open(store).is_ok()
}

struct Built {
    row: Row,
    texts: [String; TEXTS],
    folded: [String; FOLDED],
}

/// Files read at once, and so the texts held in memory.
const BATCH: usize = 256;
const WORKERS: usize = 4;

/// Brings the file up to date. Only changed notes are read again. The library is
/// not kept in memory, and Alyona's cache is not touched.
pub(crate) fn publish(store: &Store) -> Result<Published, PhoneError> {
    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(PoisonError::into_inner);

    let files = files_with_media(store).map_err(|error| match error {
        SnapshotError::Missing => PhoneError::LibraryMissing,
        SnapshotError::Unreadable => PhoneError::LibraryUnreadable,
    })?;
    publish_files(store, files)
}

fn publish_files(store: &Store, files: Vec<(PathBuf, NoteFile)>) -> Result<Published, PhoneError> {
    let old = Snapshot::open(store).ok();
    // Only the names: the texts are hundreds of megabytes, and the app asks at every opening.
    let mut known: HashMap<&str, Row> = old.as_ref().and_then(|old| {
        old.rows().map(|row| {
            let row = row.ok()?;
            Some((old.name(&row).ok()?, row))
        }).collect()
    }).unwrap_or_default();

    let (mut kept, mut changed, mut failed, mut moved) = (Vec::new(), Vec::new(), 0, false);
    for (path, mut file) in files {
        // Before the note is read: a change in between must not pass for this version.
        // The sidecar may have come after the listing: the one stamped is the one read.
        let sidecar = sidecar_path(&path);
        let Some(stamps) = stamps_with(&path, &sidecar) else {
            failed += usize::from(path.exists());
            continue;
        };
        file.set_sidecar(stamps.1.is_some().then_some(sidecar));
        match path.file_name().and_then(|name| known.remove(name.to_str()?)) {
            Some(mut row) if row.stamps == stamps => {
                // The time in a file name is local, and the iPhone travels.
                let date = date_from_file_name(&path).map(|date| date.timestamp_millis());
                if let Some(date) = date.filter(|date| row.is(LISTED) && *date != row.date) {
                    row.date = date;
                    moved = true;
                }
                kept.push((row, path, file));
            }
            _ => changed.push((path, file, stamps)),
        }
    }
    let path = file(store);
    if changed.is_empty() && !moved && old.as_ref().is_some_and(|old| kept.len() == old.len()) {
        let notes = kept.iter().filter(|(row, ..)| row.is(LISTED)).count();
        return Ok(Published { notes, failed, read: 0, written: false, path });
    }

    // Damaged anywhere: read everything again.
    let sound = old.as_ref().is_some_and(|old| {
        kept.iter().all(|(row, ..)| old.texts(row).is_ok() && old.folded(row).is_ok())
    });
    if !sound {
        changed.extend(kept.drain(..).map(|(row, path, file)| (path, file, row.stamps)));
    }

    let read = changed.len();
    let written = Writer::create(&path).and_then(|mut writer| {
        for (row, ..) in kept {
            // `kept` is empty without an old file, and its texts were checked above.
            let texts = old.as_ref().and_then(|old| Some((old.texts(&row).ok()?, old.folded(&row).ok()?)));
            let (texts, folded) = texts.ok_or(io::ErrorKind::InvalidData)?;
            writer.add(row, texts, folded)?;
        }
        for batch in changed.chunks(BATCH) {
            for built in build(store, batch) {
                match built {
                    Some(b) => writer.add(b.row, b.texts.each_ref().map(String::as_str), b.folded.each_ref().map(String::as_str))?,
                    None => failed += 1,
                }
            }
        }
        writer.finish()
    });
    match written {
        Ok(notes) => Ok(Published { notes, failed, read, written: true, path }),
        Err(_) => {
            remove_unfinished(&path);
            Err(PhoneError::NotWritten)
        }
    }
}

/// `None` for a file that could not be read.
fn build(store: &Store, batch: &[(PathBuf, NoteFile, Stamps)]) -> Vec<Option<Built>> {
    let part = batch.len().div_ceil(WORKERS).max(1);
    std::thread::scope(|scope| {
        let workers: Vec<_> = batch.chunks(part).map(|part| (part.len(), scope.spawn(move || {
            // The interface and a recording come first.
            // SAFETY: only sets the priority of this thread.
            unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0) };
            part.iter().map(|(path, file, stamps)| {
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let note = listed_note(store, file);
                    if !file.is_readable() { None } else { built(path, note, *stamps) }
                })).ok().flatten()
            }).collect::<Vec<_>>()
        }))).collect();
        workers.into_iter()
            .flat_map(|(count, worker)| worker.join().unwrap_or_else(|_| (0..count).map(|_| None).collect()))
            .collect()
    })
}

fn built(path: &Path, note: Option<Note>, stamps: Stamps) -> Option<Built> {
    let name = path.file_name()?.to_str()?.to_string();
    let mut row = Row {
        id: [0; 36], flags: 0, date: i64::MIN, stamps,
        texts_at: 0, folded_at: 0, texts: [0; TEXTS], folded: [0; FOLDED],
    };
    let Some(note) = note else {
        let mut texts: [String; TEXTS] = Default::default();
        texts[0] = name;
        return Some(Built { row, texts, folded: Default::default() });
    };
    row.id = note.id.as_bytes().try_into().ok()?;
    row.date = note.date.timestamp_millis();
    row.flags = LISTED;
    if note.is_empty() {
        row.flags |= EMPTY;
    }
    if awaits_transcript(note.kind, note.speech.as_deref()) {
        row.flags |= AWAITS_TRANSCRIPT;
    }
    let folded = FoldedText::new(&note);
    Some(Built {
        row,
        folded: [folded.title, folded.summary, folded.body, folded.ocr.unwrap_or_default(), folded.live.unwrap_or_default()],
        texts: [
            name, note.title.unwrap_or_default(), note.summary.unwrap_or_default(), note.text,
            note.ocr_text.unwrap_or_default(), note.live_text.unwrap_or_default(),
        ],
    })
}

/// The two blocks grow side by side in two hidden files. A new run writes over
/// what a killed one left.
struct Writer {
    path: PathBuf,
    texts: BufWriter<File>,
    folded: BufWriter<File>,
    texts_length: u64,
    folded_length: u64,
    rows: Vec<Row>,
}

fn unfinished(path: &Path) -> [PathBuf; 2] {
    [path.with_file_name(".notes-v1.new"), path.with_file_name(".notes-v1.folded")]
}

fn remove_unfinished(path: &Path) {
    for file in unfinished(path) {
        let _ = fs::remove_file(file);
    }
}

fn append<const N: usize>(out: &mut impl Write, length: &mut u64, texts: [&str; N]) -> io::Result<(u64, [u32; N])> {
    let at = *length;
    let mut lengths = [0; N];
    for (text, size) in texts.into_iter().zip(&mut lengths) {
        *size = u32::try_from(text.len()).map_err(|_| io::ErrorKind::InvalidData)?;
        out.write_all(text.as_bytes())?;
        *length += u64::from(*size);
    }
    Ok((at, lengths))
}

impl Writer {
    fn create(path: &Path) -> io::Result<Writer> {
        let dir = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
        fs::create_dir_all(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        let open = |path: &PathBuf| {
            let file = File::options().read(true).write(true).create(true).truncate(true).open(path)?;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
            io::Result::Ok(file)
        };
        let [texts, folded] = unfinished(path);
        let mut writer = Writer {
            path: path.to_path_buf(),
            texts: BufWriter::new(open(&texts)?), folded: BufWriter::new(open(&folded)?),
            texts_length: 0, folded_length: 0, rows: Vec::new(),
        };
        writer.texts.write_all(&[0; HEADER])?;
        Ok(writer)
    }

    fn add(&mut self, mut row: Row, texts: [&str; TEXTS], folded: [&str; FOLDED]) -> io::Result<()> {
        (row.texts_at, row.texts) = append(&mut self.texts, &mut self.texts_length, texts)?;
        (row.folded_at, row.folded) = append(&mut self.folded, &mut self.folded_length, folded)?;
        self.rows.push(row);
        Ok(())
    }

    /// The number of notes.
    fn finish(mut self) -> io::Result<usize> {
        self.rows.sort_by(|a, b| b.date.cmp(&a.date).then_with(|| a.id.cmp(&b.id)));
        let mut folded = self.folded.into_inner().map_err(|error| error.into_error())?;
        folded.seek(SeekFrom::Start(0))?;
        io::copy(&mut folded, &mut self.texts)?;
        let mut bytes = Vec::with_capacity(ROW);
        for row in &self.rows {
            bytes.clear();
            row.write(&mut bytes);
            self.texts.write_all(&bytes)?;
        }

        let length = HEADER as u64 + self.texts_length + self.folded_length + (self.rows.len() * ROW) as u64;
        let mut header = MAGIC.to_vec();
        header.extend(FORMAT.to_le_bytes());
        header.extend(RULES.to_le_bytes());
        for number in [length, self.texts_length, self.folded_length, self.rows.len() as u64] {
            header.extend(number.to_le_bytes());
        }
        let mut out = self.texts.into_inner().map_err(|error| error.into_error())?;
        out.seek(SeekFrom::Start(0))?;
        out.write_all(&header)?;
        out.sync_all()?;
        let [new, folded] = unfinished(&self.path);
        fs::rename(new, &self.path)?;
        let _ = fs::remove_file(folded);
        Ok(self.rows.iter().filter(|row| row.is(LISTED)).count())
    }
}

// MARK: - Reading, in the extension

/// Milliseconds since 1970, `until` not included.
#[derive(Default, Clone, Copy)]
pub(crate) struct Dates {
    pub since: Option<i64>,
    pub until: Option<i64>,
}

impl Dates {
    fn contain(&self, row: &Row) -> bool {
        self.since.is_none_or(|since| row.date >= since) && self.until.is_none_or(|until| row.date < until)
    }
}

/// Answers from the file, on this thread only and without opening the library.
struct Reader<'a> {
    snapshot: Snapshot,
    store: &'a Store,
    /// Notes left out because their files changed after the app wrote this.
    stale: Cell<usize>,
}

impl<'a> Reader<'a> {
    fn open(store: &'a Store) -> Result<Reader<'a>, PhoneError> {
        Ok(Reader { snapshot: Snapshot::open(store)?, store, stale: Cell::new(0) })
    }

    /// The note's texts, if its files are still the ones they were read from.
    fn current(&self, row: &Row) -> Result<Option<[&str; TEXTS]>, PhoneError> {
        let texts = self.snapshot.texts(row)?;
        if stamps(&self.store.recordings_dir().join(texts[0])) == Some(row.stamps) {
            return Ok(Some(texts));
        }
        self.stale.set(self.stale.get() + 1);
        Ok(None)
    }
}

pub(crate) fn search(store: &Store, query: &str, dates: Dates, limit: Option<i64>) -> Result<Value, PhoneError> {
    let stems = query_stems(query);
    let longest = stems.iter().map(|stem| stem.chars().count()).max().unwrap_or(0);
    if query.len() > 512 || stems.len() > 12 || longest < 2 {
        return Err(PhoneError::InvalidRequest);
    }
    let limit = limit.unwrap_or(5).clamp(1, 8) as usize;
    // The longest word says most: the excerpt is all the assistant sees of a hit.
    let mut telling = stems.clone();
    telling.sort_by_key(|stem| std::cmp::Reverse(stem.chars().count()));
    let reader = Reader::open(store)?;
    // Numbers of rows: a common word is in thousands of notes.
    let mut found: Vec<(usize, usize)> = Vec::new();
    for (index, row) in reader.snapshot.rows().enumerate() {
        let row = row?;
        if !row.is(LISTED) || !dates.contain(&row) {
            continue;
        }
        let [title, summary, body, ocr, live] = reader.snapshot.folded(&row)?;
        if let Some(score) = score_folded(title, summary, [body, ocr, live], None, &stems) {
            found.push((score, index));
        }
    }
    // Stable: equal scores stay newest first, as the rows are.
    found.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
    let mut items = Vec::new();
    for (_, index) in found {
        if items.len() == limit {
            break;
        }
        let row = reader.snapshot.row(index)?;
        if let Some([_, title, summary, text, ocr, live]) = reader.current(&row)? {
            let around = telling.iter()
                .find_map(|stem| [text, ocr, live].into_iter().find_map(|text| excerpt(text, std::slice::from_ref(stem))));
            items.push(Item::of(&row, around.unwrap_or_else(|| heading(title, summary, text))));
        }
    }
    Ok(list(items, reader.stale.get()))
}

pub(crate) fn recent(store: &Store, dates: Dates, limit: Option<i64>) -> Result<Value, PhoneError> {
    let limit = limit.unwrap_or(8).clamp(1, 15) as usize;
    let reader = Reader::open(store)?;
    let mut items = Vec::new();
    for row in reader.snapshot.rows() {
        if items.len() == limit {
            break;
        }
        let row = row?;
        // A recording that still waits for its transcript is listed as such.
        let silent = row.is(EMPTY) && !row.is(AWAITS_TRANSCRIPT);
        if !row.is(LISTED) || !dates.contain(&row) || silent {
            continue;
        }
        if let Some(texts) = reader.current(&row)? {
            if let Some(body) = body(&row, &texts) {
                items.push(Item::of(&row, one_line(body, 300)));
            }
        }
    }
    Ok(list(items, reader.stale.get()))
}

/// The note with this ID or the only one whose ID starts so.
pub(crate) fn note(store: &Store, id: &str) -> Result<Value, PhoneError> {
    let wanted = id.trim().to_uppercase();
    if wanted.is_empty() || wanted.len() > 128 {
        return Err(PhoneError::InvalidRequest);
    }
    if let Some(note) = phone_create::saved_note(store, &wanted) {
        return Ok(json!({"text":sorted(&note), "count":1, "snippets":[one_line(note["text"].as_str().unwrap_or(""), 300)], "stale":0}));
    }
    let reader = Reader::open(store)?;
    let mut matching = Vec::new();
    for row in reader.snapshot.rows() {
        let row = row?;
        if row.is(LISTED) && row.id.starts_with(wanted.as_bytes()) {
            matching.push(row);
        }
    }
    // Decided before the files are looked at: a changed note still makes the
    // start of an ID ambiguous.
    let mut answer = Value::Null;
    if let [row] = &matching[..] {
        if let Some(texts) = reader.current(row)? {
            let whole = body(row, &texts).unwrap_or("(no text)");
            let text = start(whole, MAX_NOTE_BYTES);
            let item = Item::of(row, text.to_string());
            answer = json!({"id":item.id, "date":item.date, "text":item.text, "truncated":text.len() < whole.len()});
        }
    }
    let snippets: Vec<_> = answer["text"].as_str().map(|text| one_line(text, 300)).into_iter().collect();
    let text = answer.is_object().then(|| answer.to_string());
    Ok(json!({"text":text, "count":snippets.len(), "snippets":snippets, "stale":reader.stale.get()}))
}

/// What there is to read of a note.
fn body<'a>(row: &Row, [_, _, _, text, ocr, live]: &[&'a str; TEXTS]) -> Option<&'a str> {
    if row.is(AWAITS_TRANSCRIPT) {
        return Some(if live.is_empty() { "(no transcript yet)" } else { *live });
    }
    [text, ocr, live].into_iter().copied().find(|text| !text.is_empty())
}

struct Item {
    id: String,
    date: String,
    text: String,
}

impl Item {
    fn of(row: &Row, text: String) -> Item {
        let date = DateTime::<Utc>::from_timestamp_millis(row.date).unwrap_or_default();
        Item { id: String::from_utf8_lossy(&row.id).into_owned(), date: date.format("%Y-%m-%dT%H:%M:%SZ").to_string(), text }
    }
}

/// The finished answer for the relay, and what the notification shows of it.
fn list(items: Vec<Item>, stale: usize) -> Value {
    let mut encoded: Vec<Value> =
        items.iter().map(|item| json!({"id":item.id, "date":item.date, "text":item.text})).collect();
    let mut text = Value::from(encoded.clone()).to_string();
    while text.len() > MAX_LIST_BYTES && encoded.len() > 1 {
        encoded.pop();
        text = Value::from(encoded.clone()).to_string();
    }
    let snippets: Vec<_> = items.iter().take(encoded.len().min(2)).map(|item| item.text.as_str()).collect();
    json!({"text":text, "count":encoded.len(), "snippets":snippets, "stale":stale})
}

/// For a hit in the title or summary only: both, then the start of the text.
fn heading(title: &str, summary: &str, text: &str) -> String {
    let opening = one_line(start(text, 600), usize::MAX);
    let parts: Vec<_> = [title, summary, &opening].into_iter().filter(|part| !part.is_empty()).collect();
    let whole = one_line(&parts.join(" · "), usize::MAX);
    if whole.len() <= 600 { whole } else { format!("{}…", start(&whole, 597)) }
}

/// The first `bytes` of a text, never half a character.
pub(crate) fn start(text: &str, bytes: usize) -> &str {
    let mut end = text.len().min(bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

pub(crate) fn one_line(text: &str, characters: usize) -> String {
    let text = text.trim();
    let end = text.char_indices().nth(characters).map_or(text.len(), |(index, _)| index);
    let mut out = text[..end].replace('\n', " ");
    if end < text.len() {
        out.push('…');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recall::{self, Window};
    use crate::sidecar;

    struct Lib {
        _dir: tempfile::TempDir,
        store: Store,
    }

    impl Lib {
        fn new() -> Lib {
            let dir = tempfile::tempdir().unwrap();
            let store = Store::at(dir.path());
            store.ensure_dirs().unwrap();
            Lib { _dir: dir, store }
        }
        fn path(&self, name: &str) -> PathBuf {
            self.store.recordings_dir().join(name)
        }
        fn put(&self, name: &str, text: &str, meta: Value) -> &Self {
            fs::write(self.path(name), text).unwrap();
            if let Value::Object(fields) = meta {
                sidecar::mutate(&sidecar_path(&self.path(name)), |meta| {
                    meta.extend(fields);
                    true
                }).unwrap();
            }
            self
        }
        fn publish(&self) -> Published {
            publish(&self.store).unwrap_or_else(|error| panic!("{error:?}"))
        }
        fn search(&self, query: &str) -> (Vec<Value>, usize) {
            items(search(&self.store, query, Dates::default(), Some(8)).unwrap())
        }
        fn recent(&self) -> (Vec<Value>, usize) {
            items(recent(&self.store, Dates::default(), Some(15)).unwrap())
        }
        fn note(&self, id: &str) -> Value {
            let answer = note(&self.store, id).unwrap();
            answer["text"].as_str().map_or(Value::Null, |text| serde_json::from_str(text).unwrap())
        }
        fn id(&self, name: &str) -> String {
            crate::library::stable_id(&self.store, &self.path(name))
        }
    }

    fn items(answer: Value) -> (Vec<Value>, usize) {
        let items: Vec<Value> = serde_json::from_str(answer["text"].as_str().unwrap()).unwrap();
        assert_eq!(answer["count"], items.len());
        (items, answer["stale"].as_u64().unwrap() as usize)
    }

    fn texts(items: &[Value]) -> Vec<&str> {
        items.iter().map(|item| item["text"].as_str().unwrap()).collect()
    }

    const A: &str = "Wimm_2026-11-01_10-00-00_AAAAAAAA.md";
    const B: &str = "Wimm_2026-11-02_10-00-00_BBBBBBBB.m4a";
    const C: &str = "Wimm_2026-11-03_10-00-00_CCCCCCCC.heic";
    const D: &str = "Wimm_2026-11-04_10-00-00_DDDDDDDD.m4a";
    const E: &str = "Wimm_2026-11-05_10-00-00_EEEEEEEE.m4a";
    const F: &str = "Wimm_2026-11-06_10-00-00_FFFFFFFF.m4a";

    fn library() -> Lib {
        let lib = Lib::new();
        lib.put(A, "Ёлка у калитки, чаи\u{306}\nи маяк", json!({"title":"Про берег"}))
            .put(B, "", json!({"transcription":{"transcript":"маяк, маяк и маяк","localTranscript":"фонарь"}}))
            .put(C, "", json!({"ocr":{"text":"вывеска маяк"}, "noteCard":{"summary":"снимок берега"}}))
            .put(D, "", json!({"transcription":{"transcript":"No speech detected","speechStatus":"noSpeech"}}))
            .put(E, "", json!({}))
            .put(F, "", json!({"isCanceled":true}));
        lib
    }

    #[test]
    fn answers_as_the_library_does() {
        let lib = library();
        let published = lib.publish();
        assert_eq!((published.notes, published.failed, published.read, published.written), (5, 0, 6, true));
        assert_eq!(fs::metadata(&published.path).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(fs::read_dir(published.path.parent().unwrap()).unwrap().count(), 1, "nothing unfinished is left");

        let mut whole = crate::Library::new(lib.store.clone());
        let notes = whole.refresh().unwrap();
        for query in ["маяк", "елка", "ЁЛКА маяк", "чай", "берег", "фонарь", "вывеска", "нет такого"] {
            let expected = recall::search(notes, query, &Window::default(), 0, 8);
            let (found, stale) = lib.search(query);
            let ids = |found: &[Value]| found.iter().map(|item| item["id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
            assert_eq!(ids(&found), expected.items.iter().map(|hit| hit.note.id.clone()).collect::<Vec<_>>(), "{query}");
            assert_eq!(stale, 0);
        }
        assert_eq!(texts(&lib.search("чай").0), ["Ёлка у калитки, чай и маяк"]);
        // Found only above the text.
        assert_eq!(texts(&lib.search("берег").0), ["Про берег · Ёлка у калитки, чаи\u{306} и маяк", "снимок берега"]);

        let (recent, _) = lib.recent();
        assert_eq!(texts(&recent), ["(no transcript yet)", "вывеска маяк", "маяк, маяк и маяк", "Ёлка у калитки, чаи\u{306} и маяк"]);
        let date = recent[0]["date"].as_str().unwrap();
        assert_eq!(date, crate::identity::date_from_file_name(Path::new(E)).unwrap().with_timezone(&Utc).format("%Y-%m-%dT%H:%M:%SZ").to_string());

        let id = lib.id(B);
        for wanted in [&id[..], &id.to_lowercase(), &format!(" {} ", &id[..12])] {
            assert_eq!(lib.note(wanted), json!({"id":id, "date":recent[2]["date"], "text":"маяк, маяк и маяк", "truncated":false}));
        }
        assert_eq!(lib.note(&lib.id(E))["text"], "(no transcript yet)");
        assert_eq!(lib.note(&lib.id(F)), Value::Null, "a canceled recording is no note");
        assert_eq!(lib.note("ZZZ"), Value::Null);
    }

    #[test]
    fn dates_and_limits_hold() {
        let lib = library();
        for i in 0..20 {
            lib.put(&format!("Wimm_2026-10-01_10-00-{i:02}_{i:08}.md"), &format!("{i} порт {}", "я".repeat(9_000)), Value::Null);
        }
        lib.publish();
        let day = |name: &str| crate::identity::date_from_file_name(Path::new(name)).unwrap().timestamp_millis();
        let within = Dates { since: Some(day(A)), until: Some(day(C)) };
        let (found, _) = items(search(&lib.store, "маяк", within, None).unwrap());
        assert_eq!(found.len(), 2, "the end is not included");
        assert_eq!(items(recent(&lib.store, within, None).unwrap()).0.len(), 2);

        let count = |limit| items(search(&lib.store, "порт", Dates::default(), limit).unwrap()).0.len();
        assert_eq!((count(None), count(Some(-3)), count(Some(99))), (5, 1, 8));
        let count = |limit| items(recent(&lib.store, Dates::default(), limit).unwrap()).0.len();
        assert_eq!((count(None), count(Some(0)), count(Some(99))), (8, 1, 15));
        let long = &lib.recent().0[14]["text"];
        assert_eq!(long.as_str().unwrap().chars().count(), 301);

        let note = lib.note(&lib.id("Wimm_2026-10-01_10-00-07_00000007.md"));
        assert_eq!(note["truncated"], true);
        assert_eq!(note["text"].as_str().unwrap().len(), 11_999, "no half letter");

        for query in ["", "?!", "я", &"слово ".repeat(13), &"я".repeat(257)] {
            assert_eq!(search(&lib.store, query, Dates::default(), None).unwrap_err(), PhoneError::InvalidRequest, "{query}");
        }
        for id in ["", " ", &"A".repeat(129)] {
            assert_eq!(note_error(&lib, id), PhoneError::InvalidRequest);
        }
        // Six bytes in JSON for one here.
        let items: Vec<Item> = (0..15).map(|_| Item { id: String::new(), date: String::new(), text: "\u{1}".repeat(600) }).collect();
        let answer = list(items, 0);
        assert!(answer["text"].as_str().unwrap().len() <= MAX_LIST_BYTES);
        assert_eq!(answer["count"], 6);
    }

    fn note_error(lib: &Lib, id: &str) -> PhoneError {
        note(&lib.store, id).unwrap_err()
    }

    /// Whatever happens to a note's files, it is not answered until the next run.
    #[test]
    fn a_changed_note_waits_for_the_app() {
        type Change = fn(&Lib);
        let changes: [(&str, Change); 6] = [
            ("text", |lib| fs::write(lib.path(A), "маяк погас").unwrap()),
            ("same size and time", |lib| {
                let old = fs::metadata(lib.path(A)).unwrap();
                fs::write(lib.path(".new"), "x".repeat(old.len() as usize)).unwrap();
                File::options().write(true).open(lib.path(".new")).unwrap().set_modified(old.modified().unwrap()).unwrap();
                fs::rename(lib.path(".new"), lib.path(A)).unwrap();
            }),
            ("sidecar", |lib| { lib.put_meta(A, json!({"title":"Другое"})); }),
            ("sidecar gone", |lib| fs::remove_file(sidecar_path(&lib.path(A))).unwrap()),
            ("canceled", |lib| { lib.put_meta(A, json!({"isCanceled":true})); }),
            ("gone", |lib| fs::remove_file(lib.path(A)).unwrap()),
        ];
        for (what, change) in changes {
            let lib = library();
            lib.publish();
            change(&lib);
            let (found, stale) = lib.search("елка");
            assert_eq!((found.len(), stale), (0, 1), "{what}");
            assert_eq!((lib.recent().0.len(), lib.recent().1), (3, 1), "{what}");
            assert_eq!(lib.note(&lib.id(A)), Value::Null, "{what}");
            let published = lib.publish();
            assert!(published.written && published.read <= 1, "{what}");
            assert_eq!(lib.recent().1, 0, "{what}");
        }

        // A sidecar that appears, and a new one beside an old one.
        let lib = Lib::new();
        lib.put(A, "маяк", Value::Null).put("b.md", "маяк", Value::Null);
        fs::write(lib.path("b.metadata.json"), r#"{"title":"Старое"}"#).unwrap();
        lib.publish();
        assert_eq!(lib.search("маяк").0.len(), 2);
        fs::write(sidecar_path(&lib.path(A)), r#"{"title":"Новое"}"#).unwrap();
        fs::write(lib.path("b.meta.json"), r#"{"title":"Новое"}"#).unwrap();
        assert_eq!(lib.search("маяк"), (vec![], 2));
        lib.publish();
        assert_eq!(lib.search("новое").0.len(), 2);
    }

    impl Lib {
        fn put_meta(&self, name: &str, fields: Value) {
            sidecar::mutate(&sidecar_path(&self.path(name)), |meta| {
                meta.extend(fields.as_object().unwrap().clone());
                true
            }).unwrap();
        }
    }

    #[test]
    fn an_ambiguous_start_of_an_id_stays_ambiguous() {
        let lib = Lib::new();
        for i in 0..40 {
            lib.put(&format!("{i}.md"), "маяк", Value::Null);
        }
        lib.publish();
        let mut ids: Vec<_> = (0..40).map(|i| (lib.id(&format!("{i}.md")), i)).collect();
        ids.sort();
        let pair = ids.windows(2).find(|pair| pair[0].0[..1] == pair[1].0[..1]).unwrap();
        let shared = pair[0].0.chars().zip(pair[1].0.chars()).take_while(|(a, b)| a == b).count();
        let prefix = &pair[0].0[..shared];
        assert_eq!(lib.note(prefix), Value::Null);
        fs::write(lib.path(&format!("{}.md", pair[1].1)), "другое").unwrap();
        assert_eq!(lib.note(prefix), Value::Null, "the changed note still counts");
        assert_eq!(lib.note(&pair[0].0)["text"], "маяк");
    }

    /// Reading only what changed gives the file a full run would write.
    #[test]
    fn an_update_reads_only_what_changed() {
        let lib = library();
        lib.publish();
        let again = lib.publish();
        assert_eq!((again.written, again.read, again.notes), (false, 0, 5));
        lib.put(A, "новый текст", Value::Null).put("Wimm_2026-11-07_10-00-00_ABABABAB.md", "ещё один", Value::Null);
        fs::remove_file(lib.path(C)).unwrap();
        let update = lib.publish();
        assert_eq!((update.written, update.read, update.notes), (true, 2, 5));
        let answers = |lib: &Lib| (lib.recent(), lib.search("текст"), lib.search("маяк"), rows(lib));
        let updated = answers(&lib);
        fs::remove_file(&update.path).unwrap();
        assert_eq!(lib.publish().read, 6);
        assert_eq!(answers(&lib), updated);

        fs::remove_file(lib.path(D)).unwrap();
        let removed = lib.publish();
        assert_eq!((removed.written, removed.read, removed.notes), (true, 0, 4));
    }

    /// Every row without the places of its texts, which follow the order of reading.
    fn rows(lib: &Lib) -> Vec<(Row, Vec<String>)> {
        let snapshot = Snapshot::open(&lib.store).unwrap();
        let rows = snapshot.rows().map(|row| {
            let row = row.unwrap();
            let texts = snapshot.texts(&row).unwrap().into_iter().chain(snapshot.folded(&row).unwrap()).map(String::from).collect();
            (Row { texts_at: 0, folded_at: 0, ..row }, texts)
        });
        rows.collect()
    }

    #[test]
    fn a_short_or_foreign_file_is_an_error() {
        let lib = library();
        let path = lib.publish().path;
        let whole = fs::read(&path).unwrap();
        let answers = |bytes: &[u8]| {
            fs::write(&path, bytes).unwrap();
            let store = &lib.store;
            [search(store, "маяк", Dates::default(), None), recent(store, Dates::default(), None), note(store, &lib.id(B))]
        };
        for length in 0..whole.len() {
            for answer in answers(&whole[..length]) {
                assert_eq!(answer.unwrap_err(), PhoneError::Outdated, "{length} bytes");
            }
        }
        let good = answers(&whole).map(Result::unwrap);
        for at in (0..48).chain(whole.len() - 6 * ROW..whole.len()) {
            let mut bytes = whole.clone();
            bytes[at] ^= 0xff;
            let damaged = answers(&bytes);
            if at < 48 {
                assert!(damaged.iter().all(|answer| answer == &Err(PhoneError::Outdated)), "header byte {at}");
            }
        }
        // Half a character in a text.
        let at = whole.windows(4).position(|bytes| bytes == "ма".as_bytes()).unwrap();
        let mut bytes = whole.clone();
        bytes[at] = 0xff;
        assert!(answers(&bytes).contains(&Err(PhoneError::Outdated)));
        assert!(!is_ready(&Lib::new().store));
        // An update without a change does not look at the texts. The next one reads everything again.
        assert!(!lib.publish().written);
        // A note without the damaged word, or its new reading alone would repair the file.
        lib.put_meta(D, json!({"seen":true}));
        let published = lib.publish();
        assert_eq!((published.written, published.read), (true, 6));
        assert_eq!(answers(&fs::read(&path).unwrap()).map(Result::unwrap), good);
    }

    /// Sync writes a recording first and its sidecar a moment later.
    #[test]
    fn a_sidecar_that_comes_after_the_listing_is_read() {
        let lib = Lib::new();
        lib.put(B, "", Value::Null).put("b.md", "маяк", Value::Null);
        fs::write(lib.path("b.metadata.json"), r#"{"title":"Старое"}"#).unwrap();
        let listed = files_with_media(&lib.store).unwrap();
        lib.put_meta(B, json!({"transcription":{"transcript":"маяк у берега"}}));
        fs::write(lib.path("b.meta.json"), r#"{"title":"Новое"}"#).unwrap();
        publish_files(&lib.store, listed).unwrap();
        assert_eq!((lib.search("берега").0.len(), lib.search("новое").0.len()), (1, 1));
        assert_eq!(lib.publish().read, 0);
    }

    #[test]
    fn dates_follow_the_time_zone_without_reading_notes_again() {
        let lib = library();
        let path = lib.publish().path;
        let good = rows(&lib);
        let mut bytes = fs::read(&path).unwrap();
        // The newest note's date, as another zone would have it.
        let at = bytes.len() - 6 * ROW + 40;
        bytes[at..at + 8].copy_from_slice(&(good[0].0.date - 30 * 86_400_000).to_le_bytes());
        fs::write(&path, bytes).unwrap();
        assert_ne!(rows(&lib), good);
        let published = lib.publish();
        assert_eq!((published.written, published.read, published.notes), (true, 0, 5));
        assert_eq!(rows(&lib), good);
        assert!(!lib.publish().written);
    }

    #[test]
    fn an_excerpt_shows_the_longest_word() {
        let lib = Lib::new();
        lib.put(A, &format!("И на берегу. {}Договор аренды", "Река течёт. ".repeat(100)), Value::Null);
        lib.publish();
        let (found, _) = lib.search("на договор и");
        assert!(texts(&found)[0].ends_with("Договор аренды"), "{found:?}");
    }

    #[test]
    fn a_missing_library_keeps_the_old_file() {
        let lib = library();
        assert_eq!(search(&lib.store, "маяк", Dates::default(), None).unwrap_err(), PhoneError::Missing);
        let path = lib.publish().path;
        let before = fs::read(&path).unwrap();
        let (folder, away) = (lib.store.recordings_dir(), lib.store.base_dir().join("away"));
        fs::rename(&folder, &away).unwrap();
        assert_eq!(publish(&lib.store).err(), Some(PhoneError::LibraryMissing));
        fs::write(&folder, "a file").unwrap();
        assert_eq!(publish(&lib.store).err(), Some(PhoneError::LibraryUnreadable));
        assert_eq!(fs::read(&path).unwrap(), before);
        fs::remove_file(&folder).unwrap();
        fs::create_dir(&folder).unwrap();
        assert_eq!(lib.publish().notes, 0);
        assert_eq!(lib.recent(), (vec![], 0), "an empty library is an answer");
    }

    #[test]
    fn an_unreadable_note_is_counted_and_tried_again() {
        let lib = library();
        let mode = |mode| fs::set_permissions(lib.path(A), fs::Permissions::from_mode(mode)).unwrap();
        mode(0o000);
        if fs::read(lib.path(A)).is_ok() {
            return; // root reads everything
        }
        for _ in 0..2 {
            let published = lib.publish();
            assert_eq!((published.notes, published.failed), (4, 1));
        }
        mode(0o600);
        let published = lib.publish();
        assert_eq!((published.notes, published.failed, published.read), (5, 0, 1));
    }

    #[test]
    fn reading_goes_on_while_the_file_is_replaced() {
        let lib = library();
        lib.publish();
        std::thread::scope(|scope| {
            let writing = scope.spawn(|| {
                for i in 0..60 {
                    lib.put("Wimm_2026-12-01_10-00-00_ABABABAB.md", &format!("номер {i}"), Value::Null);
                    lib.publish();
                }
            });
            while !writing.is_finished() {
                assert_eq!(lib.search("маяк").0.len(), 3);
                assert!(lib.recent().0.len() >= 4);
            }
            writing.join().unwrap();
        });
        // What a killed run leaves is written over.
        let [new, folded] = unfinished(&file(&lib.store));
        for left in [&new, &folded] {
            fs::write(left, "x".repeat(100_000)).unwrap();
        }
        assert_eq!(lib.search("маяк").0.len(), 3);
        lib.put(A, "маяк снова", Value::Null).publish();
        assert_eq!(lib.search("снова").0.len(), 1);
        assert!(!new.exists() && !folded.exists());
    }

    /// When this fails because notes are read differently on purpose, raise `RULES`
    /// and put the new hash here.
    #[test]
    fn the_rules_number_goes_with_what_a_note_is_read_into() {
        use sha2::{Digest, Sha256};
        let mut hash = Sha256::new();
        let lib = library();
        lib.publish();
        for (row, texts) in rows(&lib) {
            hash.update(row.id);
            hash.update(row.flags.to_le_bytes());
            hash.update(texts.join("\u{0}"));
        }
        let hash: String = hash.finalize().iter().take(8).map(|byte| format!("{byte:02x}")).collect();
        assert_eq!((RULES, hash.as_str()), (1, "d1ca21432c1dc578"));
    }
}
