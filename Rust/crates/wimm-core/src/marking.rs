//! Sets the secretary's marks and the boundary of its pass, by the rules of
//! `docs/adr-002-writes.md`. Swift programs change the same file at the same time, so every
//! change is made to what is on disk, under the lock they use.

use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File};
use std::io;
use std::path::Path;
use std::sync::Arc;

use chrono::{DateTime, Local, SubsecRound};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

use crate::changes::Cursor;
use crate::evidence::{iso, trimmed, Object, Source};
use crate::fingerprint::Fingerprint;
use crate::identity::iso8601;
use crate::letters::nfc;
use crate::library::Note;
use crate::marks::{self, MarksFile, Pass, Status};
use crate::recall;
use crate::sidecar::write_atomically;
use crate::store::{is_sidecar_name, Store};

pub const MAX_MARKS: usize = 500;

/// The marks to store by composed file name, each with the name as the folder lists it;
/// `None` clears.
type Changes = BTreeMap<String, (String, Option<Value>)>;

/// `mark_notes`: every item gets a line in the answer, and those that fit are stored in one write.
pub fn mark_notes(
    store: &Store, notes: &[Arc<Note>], arguments: &Object, now: DateTime<Local>,
) -> Result<String, String> {
    let items: Option<Vec<&Object>> =
        arguments.get("marks").and_then(Value::as_array).and_then(|items| items.iter().map(Value::as_object).collect());
    let items = items
        .filter(|items| !items.is_empty())
        .ok_or("marks is required: [{id, status, source?, comment?}].")?;
    if items.len() > MAX_MARKS {
        return Err(format!("At most {MAX_MARKS} marks per call, got {}.", items.len()));
    }
    let now = now.trunc_subsecs(0);
    // Swift does not list a sidecar left without its file, so it cannot make a reference ambiguous.
    let notes: Vec<Arc<Note>> = notes.iter().filter(|note| !is_only_sidecar(note)).cloned().collect();
    let mut changes = Changes::new();
    let mut lines = Vec::new();
    for item in &items {
        let word = |key: &str| item.get(key).and_then(Value::as_str).unwrap_or("").trim();
        let reference = word("id");
        // Read before the check: a note that is still there afterwards was there to be read.
        let found = recall::resolve(&notes, reference).ok().map(|note| (note, Source::of(note)));
        let Some((note, on_disk)) = found.filter(|(note, _)| note.path.is_file()) else {
            let reference = if reference.is_empty() { "(no id)" } else { reference };
            lines.push(format!("{reference}: no single note matches"));
            continue;
        };
        let head = format!("[{}] {}", note.id, note.file_name);
        let status = word("status").to_lowercase();
        let change = if status == "clear" {
            lines.push(format!("{head}: mark cleared"));
            None
        } else if let Some(status) = Status::parse(&status) {
            let source = limited(item.get("source"), 64);
            let shown = source.as_ref().map(|source| format!(" · {source}")).unwrap_or_default();
            lines.push(format!("{head}: {}{shown}", status.as_str()));
            Some(mark(note, &on_disk, status, source, limited(item.get("comment"), 500), now))
        } else {
            lines.push(format!("{head}: status must be applied, pending, noise, failed or clear, got \"{status}\""));
            continue;
        };
        changes.insert(nfc(&note.file_name).into_owned(), (note.file_name.clone(), change));
    }
    let count = changes.len();
    mutate(store, |file| apply(file, changes))?;
    Ok(format!(
        "{count} of {} mark(s) stored at {}. Marks never change the notes.\n\n{}",
        items.len(), iso(now), lines.join("\n")
    ))
}

/// `set_pass_boundary`: `as_of` wins over the moment of the cursor.
pub fn set_pass_boundary(
    store: &Store, as_of: Option<DateTime<Local>>, arguments: &Object, now: DateTime<Local>,
) -> Result<String, String> {
    let cursor = arguments.get("cursor").and_then(Value::as_str).unwrap_or("").trim();
    let reached = match cursor {
        "" => None,
        raw => {
            let unknown = || format!("cursor is not one this server returned: \"{raw}\".");
            Some(Cursor::parse(raw).and_then(|cursor| cursor.updated()).ok_or_else(unknown)?)
        }
    };
    let pass = Pass {
        // Cut, not rounded: the boundary must not pass a note changed in the rest of the second.
        as_of: as_of.or(reached).ok_or("Give as_of or cursor.")?.trunc_subsecs(0),
        comment: limited(arguments.get("comment"), 500),
        cursor: (!cursor.is_empty()).then(|| cursor.to_string()),
        set_at: now.trunc_subsecs(0),
    };
    mutate(store, |file| store_pass(file, &pass))?;
    Ok(format!("Pass boundary stored: {}. changed_notes with since: \"last_pass\" starts there.", pass.describe()))
}

fn store_pass(file: &mut Object, pass: &Pass) -> bool {
    let mut stored = json!({"asOf": iso8601(pass.as_of), "setAt": iso8601(pass.set_at)});
    for (key, value) in [("cursor", &pass.cursor), ("comment", &pass.comment)] {
        if let Some(value) = value {
            stored[key] = json!(value);
        }
    }
    file.insert("pass".into(), stored.clone()) != Some(stored)
}

/// Sets marks by the note's file name, in one write.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn set_marks(store: &Store, marks: Vec<(String, Value)>) -> Result<(), String> {
    let changes = marks.into_iter().map(|(name, mark)| (nfc(&name).into_owned(), (name, Some(mark)))).collect();
    mutate(store, |file| apply(file, changes))
}

/// Puts a whole marks file in the place of this library's, byte for byte: an iPhone works with the Mac's.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn replace_marks(store: &Store, bytes: &[u8]) -> Result<(), String> {
    marks::parse(bytes)?;
    let dir = marks::directory(store);
    let failed = |error: io::Error| format!("The marks were not stored ({error}).");
    fs::create_dir_all(&dir).map_err(failed)?;
    let _lock = lock(&dir, "marks").map_err(failed)?;
    write_atomically(&dir.join("marks.json"), bytes, None).map_err(failed)
}

/// Moves the boundary on to `to`, never back: another pass may have ended meanwhile.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn move_pass_on(store: &Store, to: DateTime<Local>, comment: &str, now: DateTime<Local>) -> Result<(), String> {
    // Cut, not rounded: the boundary must not pass a note changed in the rest of the second.
    let pass = Pass { as_of: to.trunc_subsecs(0), comment: Some(comment.into()), cursor: None, set_at: now.trunc_subsecs(0) };
    mutate(store, |file| {
        let now = file.get("pass").and_then(|pass| Pass::deserialize(pass).ok());
        now.is_none_or(|now| now.as_of < pass.as_of) && store_pass(file, &pass)
    })
}

/// Moves a boundary that is later than `to` back to it. Without a boundary there is nothing to move.
#[cfg(target_os = "macos")]
pub(crate) fn move_pass_back(store: &Store, to: DateTime<Local>, comment: &str, now: DateTime<Local>) -> Result<(), String> {
    let is_later = |pass: &Option<Pass>| pass.as_ref().is_some_and(|pass| to < pass.as_of);
    if !is_later(&marks::Marks::read(store)?.pass) {
        return Ok(());
    }
    let pass = Pass { as_of: to.trunc_subsecs(0), comment: Some(comment.into()), cursor: None, set_at: now.trunc_subsecs(0) };
    // Asked again under the lock: another pass may have ended meanwhile.
    mutate(store, |file| {
        let now = file.get("pass").and_then(|pass| Pass::deserialize(pass).ok());
        is_later(&now) && store_pass(file, &pass)
    })
}

pub(crate) fn is_only_sidecar(note: &Note) -> bool {
    note.path.file_name().and_then(|name| name.to_str()).is_some_and(is_sidecar_name)
}

/// Trimmed and cut to `max` characters as Swift counts them; `None` when nothing is left.
pub(crate) fn limited(value: Option<&Value>, max: usize) -> Option<String> {
    trimmed(value).map(|text| text.graphemes(true).take(max).collect())
}

/// The mark as Swift stores it. Absent fields are left out.
fn mark(
    note: &Note, on_disk: &Source, status: Status, source: Option<String>, comment: Option<String>,
    marked_at: DateTime<Local>,
) -> Value {
    let now = Fingerprint::of_source(on_disk);
    let mut mark = json!({
        "status": status.as_str(), "markedAt": iso8601(marked_at), "noteId": note.id,
        "text": now.text, "analysis": now.analysis, "wording": now.wording(),
    });
    let sidecar = on_disk.sidecar.as_ref();
    let sidecar = sidecar.map(|bytes| Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect());
    for (key, value) in [("source", source), ("comment", comment), ("sidecarSHA256", sidecar)] {
        if let Some(value) = value {
            mark[key] = Value::String(value);
        }
    }
    mark
}

/// Whether anything changed. A mark keeps the spelling its name is stored in, and one that is
/// there in both spellings becomes one.
fn apply(file: &mut Object, changes: Changes) -> bool {
    let marks = file.get_mut("marks").and_then(Value::as_object_mut).expect("checked when the file was read");
    let mut spellings: HashMap<String, Vec<String>> = HashMap::new();
    for name in marks.keys() {
        let composed = nfc(name);
        if changes.contains_key(composed.as_ref()) {
            spellings.entry(composed.into_owned()).or_default().push(name.clone());
        }
    }
    let mut changed = false;
    for (composed, (listed, mark)) in changes {
        let mut names = spellings.remove(&composed).unwrap_or_default();
        names.sort();
        let before: Vec<Value> = names.iter().filter_map(|name| marks.remove(name)).collect();
        changed |= match mark {
            None => !before.is_empty(),
            Some(mark) => {
                let is_same = before.len() == 1 && before[0] == mark;
                marks.insert(names.into_iter().next().unwrap_or(listed), mark);
                !is_same
            }
        };
    }
    changed
}

/// The one door to `marks.json`. `change` works on the JSON itself, so fields this code does not
/// know stay, and says whether it changed anything.
fn mutate(store: &Store, change: impl FnOnce(&mut Object) -> bool) -> Result<(), String> {
    match crate::outbox::directory(store) {
        Ok(None) => {}
        Ok(Some(_)) => return Err("Nothing was stored: this library is a mirror, and marks are set on the Mac.".into()),
        Err(error) => return Err(format!("Nothing was stored: {error:#}")),
    }
    let dir = marks::directory(store);
    if !dir.is_dir() {
        return Err("Nothing was stored: this library has no AgentState folder. The marks stay on the Mac; in a new \
                    library there Wimm makes the folder with its first mark, and this server does not."
            .into());
    }
    let _lock = lock(&dir, "marks").map_err(|error| format!("Nothing was stored: the marks cannot be locked ({error})."))?;
    let mut file = match marks::read_bytes(store)? {
        // Checked as strictly as for reading, then changed as plain JSON.
        Some(bytes) => {
            marks::parse(&bytes)?;
            serde_json::from_slice(&bytes).map_err(|error| marks::unreadable(&error.to_string()))?
        }
        None => Object::from_iter([("schema".into(), json!("AgentState@v1")), ("marks".into(), json!({}))]),
    };
    if !change(&mut file) {
        return Ok(());
    }
    let mut file = Value::Object(file);
    MarksFile::deserialize(&file)
        .map_err(|error| format!("Nothing was stored: the marks could not be read afterwards ({error})."))?;
    // Sorted explicitly, see `sidecar::mutate`.
    file.sort_all_objects();
    let path = dir.join("marks.json");
    let mode = fs::metadata(&path).ok().map(|now| now.permissions());
    let stored = serde_json::to_vec_pretty(&file).map_err(io::Error::from);
    stored
        .and_then(|bytes| write_atomically(&path, &bytes, mode))
        .map_err(|error| format!("The marks were not stored ({error})."))
}

/// Swift's `AgentStateLock`: `flock` on `.<name>.lock`, held until the file is dropped. Whoever
/// cannot take it does not write.
pub(crate) fn lock(dir: &Path, name: &str) -> io::Result<File> {
    lock_file(&dir.join(format!(".{name}.lock")))
}

pub(crate) fn lock_file(path: &Path) -> io::Result<File> {
    let mut options = File::options();
    options.create(true).truncate(false).read(true).write(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let file = options.open(path)?;
    loop {
        match file.lock() {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            result => return result.map(|()| file),
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::library::Library;
    use crate::recall::parse_date;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    const NOTE: &str = "Wimm_2026-12-01_10-00-00_AAAAAAAA.txt";

    fn library(names: &[&str]) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(marks::directory(&store)).unwrap();
        for name in names {
            fs::write(store.recordings_dir().join(name), "Полить цветы").unwrap();
        }
        (dir, store)
    }

    fn at(second: u32) -> DateTime<Local> {
        parse_date(&format!("2026-12-05T08:00:{second:02}Z")).unwrap()
    }

    fn set(store: &Store, id: &str, status: &str, second: u32) -> Result<String, String> {
        let arguments = json!({"marks": [{"id": id, "status": status}]});
        let mut library = Library::new(store.clone());
        mark_notes(store, library.refresh().unwrap(), arguments.as_object().unwrap(), at(second))
    }

    fn boundary(store: &Store, arguments: Value) -> Result<String, String> {
        set_pass_boundary(store, None, arguments.as_object().unwrap(), at(0))
    }

    fn file(store: &Store) -> std::path::PathBuf {
        marks::directory(store).join("marks.json")
    }

    fn stored(store: &Store) -> Value {
        serde_json::from_slice(&fs::read(file(store)).unwrap()).unwrap()
    }

    fn names(dir: &Path) -> Vec<String> {
        let mut names: Vec<_> =
            fs::read_dir(dir).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        names
    }

    #[test]
    fn unknown_fields_and_the_file_mode_stay() {
        let (_dir, store) = library(&[NOTE]);
        let before = json!({
            "schema": "AgentState@v1", "later": [1.5],
            "marks": {"other.m4a": {"status": "noise", "markedAt": "2026-12-01T10:00:00Z", "noteId": "N", "text": "t",
                                    "analysis": "a", "sidecarSHA256": "00", "later": {"a": 1}}},
            "pass": {"asOf": "2026-12-01T10:00:00Z", "setAt": "2026-12-01T10:00:00Z", "cursor": "17.x"},
        });
        fs::write(file(&store), before.to_string()).unwrap();
        fs::set_permissions(file(&store), fs::Permissions::from_mode(0o600)).unwrap();
        set(&store, NOTE, "applied", 1).unwrap();

        let mut after = stored(&store);
        assert_eq!(after["marks"].as_object_mut().unwrap().remove(NOTE).unwrap()["markedAt"], "2026-12-05T08:00:01Z");
        assert_eq!(after, before);
        assert_eq!(fs::metadata(file(&store)).unwrap().mode() & 0o777, 0o600);
        assert_eq!(names(&marks::directory(&store)), [".marks.lock", "marks.json"]);
    }

    #[test]
    fn nothing_is_written_when_nothing_changed() {
        let (_dir, store) = library(&[NOTE]);
        set(&store, NOTE, "clear", 1).unwrap();
        assert!(!file(&store).exists());
        set(&store, NOTE, "noise", 1).unwrap();
        let inode = fs::metadata(file(&store)).unwrap().ino();
        set(&store, NOTE, "noise", 1).unwrap();
        assert_eq!(fs::metadata(file(&store)).unwrap().ino(), inode);
        set(&store, NOTE, "clear", 2).unwrap();
        assert_eq!(stored(&store)["marks"], json!({}));
    }

    /// `й` as one character and as two is one name.
    #[test]
    fn a_name_has_one_mark_in_the_stored_spelling() {
        let (one, two) = ("Wimm_2026-12-01_10-00-00_чай.txt", "Wimm_2026-12-01_10-00-00_чаи\u{306}.txt");
        for (on_disk, before, after) in
            [(two, vec![one], one), (one, vec![two], two), (two, vec![], two), (two, vec![one, two], two)]
        {
            let (_dir, store) = library(&[on_disk]);
            let old = json!({"status": "noise", "markedAt": "2026-12-01T10:00:00Z", "noteId": "N", "text": "t", "analysis": "a"});
            let marks: Object = before.into_iter().map(|name| (name.to_string(), old.clone())).collect();
            fs::write(file(&store), json!({"schema": "AgentState@v1", "marks": marks}).to_string()).unwrap();
            set(&store, one, "applied", 1).unwrap();
            let marks = stored(&store)["marks"].as_object().unwrap().clone();
            assert_eq!(marks.keys().collect::<Vec<_>>(), [after]);
            assert_eq!(marks[after]["status"], "applied");
            set(&store, two, "clear", 2).unwrap();
            assert_eq!(stored(&store)["marks"], json!({}));
        }
    }

    #[test]
    fn a_mirror_and_a_library_without_the_folder_are_refused() {
        let (dir, store) = library(&[NOTE]);
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        assert!(set(&store, NOTE, "applied", 1).unwrap_err().contains("mirror"));
        assert!(boundary(&store, json!({"cursor": "1700000000000000.-.A"})).unwrap_err().contains("mirror"));
        assert!(names(&marks::directory(&store)).is_empty(), "not even a lock file");

        fs::remove_file(dir.path().join(".wimm-outbox")).unwrap();
        fs::remove_dir(marks::directory(&store)).unwrap();
        assert!(set(&store, NOTE, "applied", 1).unwrap_err().contains("no AgentState folder"));
        assert!(!marks::directory(&store).exists());
    }

    #[test]
    fn nothing_is_written_without_the_lock() {
        let (_dir, store) = library(&[NOTE]);
        fs::create_dir(marks::directory(&store).join(".marks.lock")).unwrap();
        assert!(set(&store, NOTE, "applied", 1).unwrap_err().contains("cannot be locked"));
        assert!(boundary(&store, json!({"cursor": "1700000000000000.-.A"})).unwrap_err().contains("cannot be locked"));
        assert_eq!(names(&marks::directory(&store)), [".marks.lock"]);
    }

    /// The media file is gone, or the start of an id fits two notes.
    #[test]
    fn a_note_must_be_one_and_have_its_file() {
        let names: Vec<String> = (0..17).map(|n| format!("Wimm_2026-12-01_10-00-00_{n:08}.txt")).collect();
        let (_dir, store) = library(&names.iter().map(String::as_str).collect::<Vec<_>>());
        fs::write(store.recordings_dir().join("Wimm_2026-12-02_10-00-00_C.meta.json"), r#"{"fileExtension":"m4a"}"#).unwrap();
        let mut library = Library::new(store.clone());
        let mut starts: Vec<String> = library.refresh().unwrap().iter().map(|note| note.id[..1].to_string()).collect();
        starts.sort();
        // 18 ids and 16 digits: two begin alike.
        let shared = starts.windows(2).find(|pair| pair[0] == pair[1]).unwrap()[0].clone();
        for id in [shared.as_str(), "Wimm_2026-12-02_10-00-00_C.m4a", "nowhere", " "] {
            let answer = set(&store, id, "applied", 1).unwrap();
            assert!(answer.starts_with("0 of 1 mark(s)") && answer.ends_with("no single note matches"), "{id}: {answer}");
        }
        assert!(!file(&store).exists());
    }

    /// A year of five digits is no date to either reader: storing it would make every mark
    /// unreadable.
    #[test]
    fn a_boundary_nobody_could_read_is_not_stored() {
        let (_dir, store) = library(&[]);
        for cursor in ["300000000000000000.-.A", "-99999999999999999.-.A", "9223372036854775807.-.A"] {
            assert!(boundary(&store, json!({"cursor": cursor})).is_err(), "{cursor}");
        }
        let far = Some(parse_date("+12026-12-05").unwrap());
        let refused = set_pass_boundary(&store, far, &Object::new(), at(0)).unwrap_err();
        assert!(refused.contains("could not be read afterwards"), "{refused}");
        assert!(!file(&store).exists());
        boundary(&store, json!({"cursor": "1700000000900000.-.A"})).unwrap();
        assert_eq!(stored(&store)["pass"]["asOf"], "2023-11-14T22:13:20Z");
    }

    #[test]
    fn the_note_is_read_once_and_must_still_be_there() {
        let (_dir, store) = library(&[NOTE]);
        let mut library = Library::new(store.clone());
        let notes = library.refresh().unwrap();
        let set = |on_disk: &Source| mark(&notes[0], on_disk, Status::Applied, None, None, at(1));
        let read = Source::of(&notes[0]);
        let before = set(&read);
        fs::write(&notes[0].path, "Другое").unwrap();
        assert_eq!(set(&read), before);
        assert_ne!(set(&Source::of(&notes[0])), before);

        fs::remove_file(&notes[0].path).unwrap();
        let arguments = json!({"marks": [{"id": NOTE, "status": "applied"}]});
        let answer = mark_notes(&store, notes, arguments.as_object().unwrap(), at(1)).unwrap();
        assert!(answer.ends_with("no single note matches"), "{answer}");
        assert!(!file(&store).exists());
    }

    /// A link to itself: whether this is a mirror cannot be told.
    #[test]
    fn nothing_is_written_when_the_place_is_unknown() {
        let (dir, store) = library(&[]);
        std::os::unix::fs::symlink(".wimm-outbox", dir.path().join(".wimm-outbox")).unwrap();
        let refused = boundary(&store, json!({"cursor": "1700000000000000.-.A"})).unwrap_err();
        assert!(refused.starts_with("Nothing was stored"), "{refused}");
        assert!(names(&marks::directory(&store)).is_empty());
    }

    /// Two servers in one process: `flock` belongs to the opened file, not to the process.
    #[test]
    fn writers_at_the_same_time_lose_nothing() {
        let names: Vec<String> = (0..40).map(|n| format!("Wimm_2026-12-01_10-00-00_{n:08}.txt")).collect();
        let (_dir, store) = library(&names.iter().map(String::as_str).collect::<Vec<_>>());
        std::thread::scope(|scope| {
            for part in names.chunks(10) {
                let store = &store;
                scope.spawn(move || part.iter().for_each(|name| drop(set(store, name, "applied", 1).unwrap())));
            }
        });
        assert_eq!(stored(&store)["marks"].as_object().unwrap().len(), 40);
    }
}
