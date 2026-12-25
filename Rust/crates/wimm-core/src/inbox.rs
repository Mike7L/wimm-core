//! What changed in the notes since an agent's session last looked: the few lines that a hook puts
//! before its turn. The library is only read. What is written is the reader's own cursor, which is
//! neither a mark nor the boundary of the secretary's pass.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::{fs, io};

use chrono::{DateTime, Datelike, Local, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use crate::evidence::{is_placeholder, iso, Source};
use crate::fingerprint::ChangeKind;
use crate::letters::swift_trim;
use crate::library::{files_with_media, load_note, Note, NoteKind, SnapshotError};
use crate::marking::lock;
use crate::marks::{self, read_state};
use crate::recall::format_date;
use crate::sidecar::write_atomically;
use crate::store::Store;

const FILE: &str = "inbox-cursors.json";
/// A reader with no cursor yet sees this far back.
const FIRST_WINDOW: i64 = 3600;
/// Seconds after which a reader is forgotten: a session's id is used for one conversation only.
const FORGET_AFTER: f64 = 30.0 * 86_400.0;
/// The digest stands before every turn, so it stays short. All counted as Swift counts characters.
const MAX_ITEMS: usize = 8;
const PREVIEW_CHARS: usize = 120;
const MAX_CHARS: usize = 1800;
/// Kept free for the line that says how many more there are.
const ROOM_FOR_MORE: usize = 120;

pub(crate) struct Digest {
    /// Empty when nothing changed.
    pub text: String,
    /// How many notes changed, shown or not.
    pub total: usize,
}

struct Item {
    id: String,
    date: DateTime<Local>,
    kind: NoteKind,
    changes: Vec<&'static str>,
    preview: String,
}

/// The name a cursor is kept under; `None` when nothing is left of it.
pub(crate) fn reader(name: &str) -> Option<String> {
    let name: String = swift_trim(name).graphemes(true).take(200).collect();
    (!name.is_empty()).then_some(name)
}

/// What changed for `reader` before `now`. The cursor stays: the caller moves it with `seen` when the
/// text is written out, so a digest that got lost is offered again.
pub(crate) fn digest(store: &Store, reader: &str, now: DateTime<Utc>) -> Result<Digest, SnapshotError> {
    let since = cursor(store, reader).unwrap_or(now - TimeDelta::seconds(FIRST_WINDOW));
    let changed = changed(store, since, now)?;
    let items: Vec<Item> = changed.iter().rev().filter_map(|(path, changes)| {
        let note = load_note(store, path)?;
        Some(Item { preview: preview(&note), id: note.id, date: note.date, kind: note.kind, changes: changes.clone() })
    }).take(MAX_ITEMS).collect();
    Ok(Digest { text: render(&items, changed.len(), since.with_timezone(&Local)), total: changed.len() })
}

/// The notes that changed in `[since, now)` in a way worth a line, oldest change first: new on this
/// Mac, transcribed, or edited by a person. What sync or a status wrote is no news.
fn changed(store: &Store, since: DateTime<Utc>, now: DateTime<Utc>) -> Result<Vec<(PathBuf, Vec<&'static str>)>, SnapshotError> {
    let mut changed = Vec::new();
    for (path, file) in files_with_media(store)? {
        let modified = |path| fs::metadata(path).and_then(|file| file.modified()).ok().map(DateTime::<Utc>::from);
        let at = modified(path.as_path()).max(file.sidecar().and_then(modified));
        let Some(at) = at.filter(|at| (since..now).contains(at)) else { continue };
        let kind = NoteKind::of(&path);
        let source = Source::of_file(&path, kind);
        if source.is_canceled() {
            continue;
        }
        let born = fs::symlink_metadata(&path).and_then(|file| file.created());
        let is_new = born.is_ok_and(|born| DateTime::<Utc>::from(born) >= since);
        let kinds = ChangeKind::of_source(&source, &path, kind, since);
        let changes = [
            (is_new, "new"),
            (kinds.contains(&ChangeKind::Transcript), "transcript"),
            (kinds.contains(&ChangeKind::Edited) && !is_new, "edited"),
        ];
        let changes: Vec<_> = changes.into_iter().filter(|(holds, _)| *holds).map(|(_, name)| name).collect();
        if !changes.is_empty() {
            changed.push((at, path, changes));
        }
    }
    changed.sort();
    Ok(changed.into_iter().map(|(_, path, changes)| (path, changes)).collect())
}

/// The start of the summary, else of the text, on one line.
fn preview(note: &Note) -> String {
    // A recording judged silent can still hold words that were made up over the silence.
    let is_silent = note.speech.as_deref() == Some("no_speech");
    let source = note.summary.as_deref().unwrap_or(if is_silent { "" } else { &note.text });
    if is_placeholder(source) {
        return String::new();
    }
    let flat = source.split_whitespace().collect::<Vec<_>>().join(" ");
    match flat.grapheme_indices(true).nth(PREVIEW_CHARS) {
        Some((end, _)) => format!("{}…", &flat[..end]),
        None => flat,
    }
}

/// `items` newest first; `total` counts those that are not among them too.
fn render(items: &[Item], total: usize, since: DateTime<Local>) -> String {
    if items.is_empty() {
        return String::new();
    }
    let chars = |text: &str| text.graphemes(true).count();
    let mut out = format!(
        "Wimm inbox: {total} note(s) new or changed since {}. One-line previews only; read a note in full with the wimm \
         MCP tool get_note (id in brackets).",
        format_date(since, false)
    );
    let mut used = chars(&out);
    let mut shown = 0;
    for item in items {
        let mut line = format!("[{}] {} · {} · {}", item.id, format_date(item.date, false), item.kind.as_str(), item.changes.join(", "));
        if !item.preview.is_empty() {
            line += &format!(" — {}", item.preview);
        }
        used += chars(&line) + 1;
        if used > MAX_CHARS - ROOM_FOR_MORE {
            break;
        }
        out += &format!("\n{line}");
        shown += 1;
    }
    if total > shown {
        out += &format!("\n… and {} more: wimm MCP changed_notes since: \"{}\".", total - shown, iso(since));
    }
    out + "\n"
}

// MARK: - Cursors

/// Dates are seconds since 2001, with their fraction.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Reader {
    read_to: f64,
    seen_at: f64,
}

#[derive(Serialize, Deserialize)]
struct Cursors {
    schema: String,
    readers: BTreeMap<String, Reader>,
}

const MICROS_TO_2001: i64 = 978_307_200_000_000;

/// A file that cannot be read is no cursors: readers then see the last hour once more, while an
/// error would keep every session without news until somebody repaired the file.
fn read(store: &Store) -> Cursors {
    let stored = read_state(store, FILE).ok().flatten().and_then(|bytes| serde_json::from_slice(&bytes).ok());
    stored.unwrap_or_else(|| Cursors { schema: "AgentInbox@v1".into(), readers: BTreeMap::new() })
}

fn cursor(store: &Store, reader: &str) -> Option<DateTime<Utc>> {
    let read_to = read(store).readers.get(reader)?.read_to;
    let date = DateTime::from_timestamp_micros(((read_to * 1e6).round() as i64).saturating_add(MICROS_TO_2001));
    date.filter(|date| (1..=9999).contains(&date.year()))
}

/// Moves the cursor of `reader`, and forgets those who have not looked for a month.
pub(crate) fn seen(store: &Store, reader: &str, to: DateTime<Utc>) -> Result<(), String> {
    let store_it = || -> io::Result<()> {
        let dir = marks::directory(store);
        fs::create_dir_all(&dir)?;
        let _lock = lock(&dir, "inbox-cursors")?;
        let mut cursors = read(store);
        let to = (to.timestamp_micros() - MICROS_TO_2001) as f64 / 1e6;
        cursors.readers.retain(|_, reader| to - reader.seen_at < FORGET_AFTER);
        cursors.readers.insert(reader.into(), Reader { read_to: to, seen_at: to });
        let path = dir.join(FILE);
        let mode = fs::metadata(&path).ok().map(|file| file.permissions());
        write_atomically(&path, &serde_json::to_vec(&cursors)?, mode)
    };
    store_it().map_err(|error| format!("The cursor of the inbox was not stored ({error})."))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::fs::{File, FileTimes};
    use std::path::Path;
    use std::time::SystemTime;

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        (dir, store)
    }

    /// The files of a test are made now, so its clock runs a little ahead.
    fn now() -> DateTime<Utc> {
        DateTime::from_timestamp_millis(Utc::now().timestamp_millis() + 5_000).unwrap()
    }

    fn after(date: DateTime<Utc>, seconds: i64) -> DateTime<Utc> {
        date + TimeDelta::seconds(seconds)
    }

    fn touch(path: &Path, changed: DateTime<Utc>, born: DateTime<Utc>) {
        use std::os::darwin::fs::FileTimesExt;
        let times = FileTimes::new().set_modified(SystemTime::from(changed)).set_created(SystemTime::from(born));
        File::options().write(true).open(path).unwrap().set_times(times).unwrap();
    }

    fn write(store: &Store, name: &str, text: &str, changed: DateTime<Utc>, born: DateTime<Utc>) -> PathBuf {
        let path = store.recordings_dir().join(name);
        fs::write(&path, text).unwrap();
        touch(&path, changed, born);
        path
    }

    /// Reads and, as a hook does after printing, moves the cursor.
    fn look(store: &Store, reader: &str, now: DateTime<Utc>) -> Digest {
        let digest = digest(store, reader, now).unwrap();
        seen(store, reader, now).unwrap();
        digest
    }

    fn stored(store: &Store) -> Value {
        serde_json::from_slice(&fs::read(marks::directory(store).join(FILE)).unwrap()).unwrap()
    }

    #[test]
    fn a_new_note_is_told_once_to_each_reader() {
        let (_dir, store) = library();
        let now = now();
        write(&store, "Wimm_2026-11-18_09-00-00_AAAA0001.txt", "Старая заметка", after(now, -7200), after(now, -7200));
        let first = look(&store, "a", now);
        assert_eq!((first.text.as_str(), first.total), ("", 0));
        write(&store, "Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Купить рассаду\n и позвонить", after(now, 10), after(now, 10));
        let second = look(&store, "a", after(now, 60));
        let note = load_note(&store, &store.recordings_dir().join("Wimm_2026-11-20_10-00-00_BBBB0002.txt")).unwrap();
        let line = format!("[{}] 2026-11-20 10:00 · text · new — Купить рассаду и позвонить\n", note.id);
        assert!(second.text.starts_with("Wimm inbox: 1 note(s) new or changed since 20"), "{}", second.text);
        assert!(second.text.ends_with(&format!("(id in brackets).\n{line}")), "{}", second.text);
        assert_eq!(look(&store, "a", after(now, 120)).total, 0);
        // Another reader has a cursor of its own, and without one sees the last hour.
        assert_eq!(look(&store, "b", after(now, 120)).total, 1);
        assert_eq!(look(&store, "c", after(now, 3611)).total, 0);
    }

    #[test]
    fn a_digest_that_was_not_written_out_comes_again() {
        let (_dir, store) = library();
        let now = now();
        write(&store, "Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Мысль", after(now, -60), after(now, -60));
        assert_eq!(digest(&store, "a", now).unwrap().total, 1);
        assert!(!marks::directory(&store).exists(), "reading writes nothing");
        assert_eq!(digest(&store, "a", after(now, 60)).unwrap().total, 1);
    }

    #[test]
    fn the_window_ends_before_now() {
        let (_dir, store) = library();
        let now = now();
        write(&store, "Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Мысль", now, now);
        assert_eq!(look(&store, "a", now).total, 0);
        assert_eq!(look(&store, "a", after(now, 1)).total, 1);
        assert_eq!(look(&store, "a", after(now, 2)).total, 0);
    }

    #[test]
    fn a_transcript_and_an_edit_are_news_and_a_status_is_not() {
        let (_dir, store) = library();
        let now = now();
        let (old, recent) = (after(now, -7200), after(now, -60));
        let stamp = crate::identity::iso8601(recent);
        let run = json!({"transcript": "Разговор про сад", "provider": "parakeet", "startedAt": stamp, "speechStatus": "speech"});
        let sidecars = [
            ("AAAA0001", json!({"transcription": run})),
            ("AAAA0002", json!({"status": "done", "syncUpdatedAt": stamp})),
            ("AAAA0003", json!({"transcription": run, "isCanceled": true})),
            ("AAAA0004", json!({"transcription": {"transcript": "Продолжение следует", "startedAt": stamp, "speechStatus": "no_speech"}})),
            ("AAAA0005", json!({"transcription": run, "noteCard": {"summary": "Transcription failed (network)"}})),
        ];
        for (id, sidecar) in &sidecars {
            write(&store, &format!("Wimm_2026-11-18_09-00-00_{id}.m4a"), "", old, old);
            write(&store, &format!("Wimm_2026-11-18_09-00-00_{id}.meta.json"), &sidecar.to_string(), recent, old);
        }
        write(&store, "Wimm_2026-11-18_09-00-00_AAAA0001_micro.m4a", "", recent, recent);
        write(&store, "Wimm_2026-11-18_08-00-00_AAAA0006.txt", "Черновик, дописанный позже", recent, old);
        let text = digest(&store, "a", now).unwrap().text;
        let mut rows: Vec<&str> = text.lines().skip(1).map(|line| line.split_once("] ").unwrap().1).collect();
        rows.sort();
        assert_eq!(rows, [
            "2026-11-18 08:00 · text · edited — Черновик, дописанный позже",
            "2026-11-18 09:00 · audio · transcript",
            "2026-11-18 09:00 · audio · transcript",
            "2026-11-18 09:00 · audio · transcript — Разговор про сад",
        ]);
    }

    #[test]
    fn of_many_the_newest_are_shown_and_the_rest_counted() {
        let (_dir, store) = library();
        let now = now();
        for n in 0..11 {
            let at = after(now, n - 60);
            write(&store, &format!("Wimm_2026-11-20_10-00-{n:02}_BBBB0002.txt"), &format!("Мысль {n}"), at, at);
        }
        let text = digest(&store, "a", now).unwrap().text;
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 1 + MAX_ITEMS + 1);
        assert!(lines[1].ends_with("— Мысль 10") && lines[8].ends_with("— Мысль 3"), "{text}");
        assert!(lines[9].starts_with("… and 3 more: wimm MCP changed_notes since: \"20"), "{text}");
    }

    #[test]
    fn the_digest_keeps_within_its_size() {
        let since = DateTime::from_timestamp(1_796_457_600, 0).unwrap().with_timezone(&Local);
        let item = |n: usize| Item {
            id: format!("{n:036}"), date: since, kind: NoteKind::Audio, changes: vec!["new", "transcript"], preview: "сло\u{301}во".repeat(24),
        };
        let items: Vec<Item> = (0..MAX_ITEMS).map(item).collect();
        let text = render(&items, 75, since);
        assert!(text.graphemes(true).count() <= MAX_CHARS, "{text}");
        // The eighth would take the room of the last line.
        assert!(text.contains("… and 68 more"), "{text}");
        assert_eq!(render(&[], 0, since), "");
    }

    #[test]
    fn a_preview_is_cut_by_characters_as_the_reader_sees_them() {
        let (_dir, store) = library();
        let path = write(&store, "Wimm_2026-11-20_10-00-00_BBBB0002.txt", &"и\u{306}".repeat(121), now(), now());
        assert_eq!(preview(&load_note(&store, &path).unwrap()), format!("{}…", "и\u{306}".repeat(120)));
        fs::write(&path, "и\u{306}".repeat(120)).unwrap();
        assert!(!preview(&load_note(&store, &path).unwrap()).contains('…'));
    }

    #[test]
    fn cursors_are_seconds_since_2001_and_old_readers_go() {
        let (_dir, store) = library();
        fs::create_dir(marks::directory(&store)).unwrap();
        let file = marks::directory(&store).join(FILE);
        let day = 86_400.0;
        let at = |days: f64| json!({"readTo": 820_000_000.25 - days * day, "seenAt": 820_000_000.25 - days * day});
        fs::write(&file, json!({"schema": "AgentInbox@v1", "readers": {"old": at(30.0), "kept": at(29.9)}}).to_string()).unwrap();
        let to = DateTime::from_timestamp_millis(978_307_200_000 + 820_000_000_250).unwrap();
        seen(&store, "a", to).unwrap();
        assert_eq!(stored(&store), json!({"schema": "AgentInbox@v1", "readers": {"a": at(0.0), "kept": at(29.9)}}));
        assert_eq!(cursor(&store, "a"), Some(to));
        // Broken, it is begun anew.
        for broken in ["{", r#"{"readers":{}}"#, r#"{"schema":"AgentInbox@v1","readers":{"a":{"readTo":"x","seenAt":1}}}"#] {
            fs::write(&file, broken).unwrap();
            assert_eq!(cursor(&store, "a"), None);
        }
        seen(&store, "b", to).unwrap();
        assert_eq!(stored(&store)["readers"], json!({"b": at(0.0)}));
        let names: Vec<_> = fs::read_dir(marks::directory(&store)).unwrap().map(|file| file.unwrap().file_name()).collect();
        assert_eq!(names.len(), 2, "the cursors and their lock: {names:?}");
    }

    #[test]
    fn a_reader_has_a_name() {
        assert_eq!(reader(" session \n").as_deref(), Some("session"));
        assert_eq!(reader(" \u{200B}"), None);
        assert_eq!(reader(&"й".repeat(300)).unwrap().chars().count(), 200);
    }
}
