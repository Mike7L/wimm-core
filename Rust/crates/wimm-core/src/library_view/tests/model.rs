//! Random changes to a small library, and what a window knows after them against one plain reading of every note.

use super::*;
use crate::letters::nfc;

/// Xorshift: the same steps for the same seed.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 20) as usize % sides
    }

    fn pick<T: Copy>(&mut self, of: &[T]) -> T {
        of[self.roll(of.len())]
    }
}

/// Few names, so that they meet: with and without a date, and one letter in both of its spellings.
const BASES: [&str; 7] = [
    "Wimm_2026-06-01_10-00-00_AAAAAAAA", "Wimm_2026-06-02_10-00-00_BBBBBBBB", "Wimm_2026-06-02_10-00-00_CCCCCCCC", "plain", "old",
    "\u{439}од", "\u{438}\u{306}од",
];
const ENDS: [&str; 11] =
    [".txt", ".txt", ".m4a", ".m4a", ".pdf", ".heic", ".mp3", "_screen1.heic", "_mini.m4a", "_micro.m4a", ".zip"];
const TEXTS: [&str; 6] = ["Купить лак", "# Лодка\nдоски и лак", "", "no speech detected", "Мо\u{438}\u{306} маяк", "User: привет"];

fn name(dice: &mut Dice) -> String {
    format!("{}{}", dice.pick(&BASES), dice.pick(&ENDS))
}

fn sidecar(dice: &mut Dice) -> String {
    let created = dice.pick(&["2020-01-02T03:04:05Z", "2026-06-02T01:00:00Z", "2031-01-01T00:00:00Z", "вчера"]);
    let text = dice.pick(&TEXTS);
    match dice.roll(8) {
        0 => json!({"isCanceled":true}).to_string(),
        1 => json!({"createdAt":created, "isCanceled":dice.roll(2) == 0}).to_string(),
        2 => json!({"noteCard":{"refined_text":text, "summary":"Про лодку"}}).to_string(),
        3 => json!({"transcription":{"transcript":text, "provider":"gemini"}, "duration":dice.roll(100)}).to_string(),
        4 => json!({"origin":{"source":"agent-session"}, "createdAt":created}).to_string(),
        // The first half of one.
        5 => r#"{"createdAt":"2020-01-02T03:04:05Z","noteCa"#.to_string(),
        _ => json!({"createdAt":created, "transcription":{"localTranscript":text}}).to_string(),
    }
}

/// Files whose rows a change of this one can touch, as a caller knows them: by the name before the ending.
fn of_base(folder: &Path, base: &str) -> Vec<String> {
    let entries = fs::read_dir(folder).unwrap().map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned());
    entries.filter(|name| !name.contains(".meta") && nfc(&file_base(Path::new(name))) == nfc(base)).collect()
}

/// Changes something, and says which files of `Recordings/` and of `Trash/`.
fn change(store: &Store, dice: &mut Dice) -> [Vec<String>; 2] {
    let (folder, trash) = (store.recordings_dir(), store.trash_dir());
    let name = name(dice);
    let (path, base) = (folder.join(&name), file_base(Path::new(&name)));
    let meta = |folder: &Path| folder.join(format!("{base}.meta.json"));
    match dice.roll(12) {
        0..=2 => crate::sidecar::write_atomically(&path, dice.pick(&TEXTS).as_bytes(), None).unwrap(),
        3 => fs::write(&path, dice.pick(&TEXTS)).unwrap(),
        4 => drop(fs::remove_file(&path)),
        5 => {
            let other = self::name(dice);
            let _ = fs::rename(&path, folder.join(&other));
            return [vec![name, other], vec![]];
        }
        6..=8 => {
            crate::sidecar::write_atomically(&meta(&folder), sidecar(dice).as_bytes(), None).unwrap();
            return [of_base(&folder, &base), vec![]];
        }
        9 => {
            let _ = fs::remove_file(meta(&folder));
            return [of_base(&folder, &base), vec![]];
        }
        way => {
            let (from, to) = if way == 10 { (&folder, &trash) } else { (&trash, &folder) };
            let mut touched = [of_base(&folder, &base), of_base(&trash, &base)];
            let _ = (fs::rename(from.join(&name), to.join(&name)), fs::rename(meta(from), meta(to)));
            touched.iter_mut().for_each(|names| names.push(name.clone()));
            return touched;
        }
    }
    [vec![name], vec![]]
}

/// Every note of a folder, newest first, by reading each of them once.
struct Plain {
    rows: Vec<Value>,
    words: Vec<(String, String)>,
}

fn plain(store: &Store, folder: Folder) -> Plain {
    let files = if folder == Folder::Trash { trashed_files(store).unwrap() } else { files_with_media(store).unwrap() };
    let wanted = Wanted { trashed_at: folder == Folder::Trash, folded: true };
    let mut notes: Vec<(i64, String, Value, String)> = files.iter().filter_map(|(path, file)| {
        let (name, reading) = (path.file_name().unwrap().to_string_lossy().into_owned(), view::read(path, file, wanted));
        let face = reading.face?;
        Some((reading.date, name.clone(), row(&stable_id(store, path), &name, reading.date, &face), face.folded.unwrap()))
    }).collect();
    notes.sort_by(|a, b| (b.0, &b.1).cmp(&(a.0, &a.1)));
    Plain { words: notes.iter().map(|note| (note.1.clone(), note.3.clone())).collect(), rows: notes.into_iter().map(|note| note.2).collect() }
}

fn admits(only: Only, row: &Value) -> bool {
    let (kind, is_chat) = (row["kind"].as_str().unwrap(), row.get("chat").is_some());
    match only {
        Only::All => true,
        Only::Voice => kind == "audio",
        Only::Photo => kind == "image",
        Only::Scan => kind == "pdf",
        Only::Text => ["text", "document"].contains(&kind) && !is_chat,
        Only::Chat => is_chat,
        Only::Untranscribed => row.get("needs_run").is_some(),
    }
}

/// A view, what its window holds, and the changes nobody has told it of.
struct Seat {
    view: View,
    folder: Folder,
    window: Window,
    newest: Vec<Value>,
    revision: u64,
    untold: Vec<String>,
    /// Whether one of them was rewritten in place.
    is_silent: bool,
    is_paged: bool,
    is_kept: bool,
}

impl Seat {
    fn new(lib: &Lib, folder: Folder, keep: Keep, is_paged: bool) -> Seat {
        let view = View::new(lib.store.clone(), folder, keep, !is_paged);
        Seat { view, folder, window: Window::default(), newest: Vec::new(), revision: 0, untold: Vec::new(), is_silent: false, is_paged, is_kept: false }
    }

    /// One that starts with what the one before it left on the disk.
    fn kept(lib: &Lib) -> Seat {
        Seat { view: lib.kept(), is_kept: true, ..Seat::new(lib, Folder::Recordings, Keep::All, false) }
    }

    /// Studio quits and starts again.
    fn reopen(&mut self, lib: &Lib) {
        written(&mut self.view);
        *self = Seat::kept(lib);
    }

    fn look(&mut self, look: &Look) -> Value {
        if self.is_kept {
            written(&mut self.view);
        }
        let answer = self.view.look(look).unwrap();
        self.window.take(&answer);
        if let Some(newest) = answer["newest"].as_array() {
            self.newest = newest.clone();
        }
        let says = !answer["newest"].is_null() || [&answer["rows"], &answer["gone"]].iter().any(|told| !told.as_array().unwrap().is_empty());
        assert_eq!(answer["revision"], self.revision + says as u64, "{look:?}");
        self.revision += says as u64;
        answer
    }

    /// Whether it holds every note as a plain reading has it, and nothing of those that are gone.
    fn check(&self, plain: &Plain) {
        let held: Vec<Value> = self.window.names().iter().map(|name| self.window.0[*name].clone()).collect();
        assert_eq!(held, plain.rows);
        let view = &self.view;
        assert!(view.changed.is_empty() && view.items.len() == view.dates.len());
        assert_eq!(view.told.len(), held.len());
    }

    /// One round of a window: asks, then reads the rest, all of it or until something else happens.
    fn round(&mut self, lib: &Lib, dice: &mut Dice) {
        let since = [None, None, Some(midnight(6, 2)), Some(midnight(1, 1))];
        let newest = (dice.roll(4) > 0).then(|| Newest { least: dice.roll(6), since: dice.pick(&since) });
        let (mut rows, mut only) = (None, None);
        if self.is_paged {
            rows = Some(dice.roll(6));
            only = Some(dice.pick(&[Only::All, Only::Voice, Only::Photo, Only::Scan, Only::Text, Only::Chat, Only::Untranscribed]));
        }
        let ask = match dice.roll(6) {
            0 if dice.roll(2) == 0 => Ask::Hurry,
            0 => Ask::Step,
            1 => Ask::All,
            2 => Ask::Moved,
            _ => Ask::Files(self.untold.clone()),
        };
        // A file rewritten in place does not move its folder.
        if !matches!(ask, Ask::Step | Ask::Hurry) && !(ask == Ask::Moved && self.is_silent) {
            self.untold.clear();
            self.is_silent = false;
        }
        let look = Look { ask: ask.clone(), newest, rows, only };
        let mut answer = self.look(&look);
        // What nobody has told it, it cannot know.
        if !self.untold.is_empty() || self.view.listed.is_none() {
            return;
        }
        let plain = plain(&lib.store, self.folder);
        if let Some(asked) = newest {
            let is_in = |(at, row): &(usize, &Value)| *at < asked.least || asked.since.is_some_and(|since| row["date"].as_i64().unwrap() >= since);
            let names: Vec<&str> = plain.rows.iter().enumerate().take_while(is_in).map(|(_, row)| row["file"].as_str().unwrap()).collect();
            assert_eq!(told(&json!({"newest":self.newest}), "newest"), names, "{look:?}");
            assert_eq!(answer["has_older"], plain.rows.len() > names.len(), "{look:?}");
            for (note, row) in self.newest.iter().zip(&plain.rows) {
                let path = self.view.path().join(row["file"].as_str().unwrap());
                let pictures: Vec<String> = note["pictures"].as_array().unwrap().iter().map(|name| name.as_str().unwrap().to_string()).collect();
                assert_eq!(Some(note), view::note(&lib.store, &path, &pictures, false).as_ref(), "{look:?}");
                assert_eq!([&note["date"], &note["preview"]], [&row["date"], &row["preview"]]);
                if row["kind"] == "audio" {
                    let name = row["file"].as_str().unwrap();
                    assert_eq!(pictures, screenshot_names(&self.view.path(), &[name]).into_values().next().unwrap(), "{look:?}");
                }
            }
        }
        if self.view.keep == Keep::Newest || dice.roll(4) == 0 {
            return;
        }
        for _ in 0..200 {
            if answer["left"] == 0 {
                break;
            }
            let ask = if dice.roll(2) == 0 { Ask::Hurry } else { Ask::Step };
            answer = self.look(&Look { ask, newest: None, rows, only });
        }
        assert_eq!(answer["left"], 0, "{look:?} {answer} {:?}", self.view.unread(&look, 1));
        // Below its page a window holds some of the rows, and none that is wrong.
        if let (Some(rows), Some(only)) = (rows, only) {
            let mut held: Vec<Value> = self.window.names().iter().map(|name| self.window.0[*name].clone()).collect();
            let mut rest = plain.rows.clone();
            assert!(held.iter().all(|row| rest.contains(row)), "{look:?}");
            for list in [&mut held, &mut rest] {
                list.retain(|row| admits(only, row));
                list.truncate(rows);
            }
            assert_eq!(held, rest, "{look:?}");
        } else {
            self.check(&plain);
            assert_eq!(answer["total"], plain.rows.len());
            if self.is_kept {
                return;
            }
            let query = dice.pick(&["лак", "мой", "plain", "йод", "лодк"]);
            let found = plain.words.iter().filter(|(_, words)| view::holds(words, &view::fold(query))).map(|(name, _)| name.clone()).collect();
            assert_eq!(self.view.find(query), Some((found, 0)));
        }
    }
}

fn play(seed: u64, rounds: usize) {
    let (lib, mut dice) = (library(), Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1));
    let mut seats = [
        Seat::new(&lib, Folder::Recordings, Keep::All, false), Seat::new(&lib, Folder::Recordings, Keep::All, true),
        Seat::new(&lib, Folder::Recordings, Keep::Newest, false), Seat::new(&lib, Folder::Trash, Keep::All, false),
        Seat::kept(&lib),
    ];
    for _ in 0..rounds {
        let moved = || FolderStamp::of(&lib.store.recordings_dir());
        let before = moved();
        let [recordings, trash] = change(&lib.store, &mut dice);
        for seat in &mut seats {
            seat.untold.extend(if seat.folder == Folder::Trash { trash.clone() } else { recordings.clone() });
            seat.is_silent |= seat.folder == Folder::Recordings && before == moved();
            if seat.is_kept && dice.roll(4) == 0 {
                seat.reopen(&lib);
            }
            if dice.roll(3) > 0 {
                seat.round(&lib, &mut dice);
            }
        }
    }
}

#[test]
fn a_window_knows_what_a_plain_reading_finds() {
    (1..=8).for_each(|seed| play(seed, 60));
}

/// Windows that ask while everything changes: each knows all of it once it is quiet.
#[test]
fn windows_catch_up_with_a_library_that_never_rests() {
    let lib = library();
    let is_done = std::sync::atomic::AtomicBool::new(false);
    let done = std::sync::atomic::Ordering::SeqCst;
    std::thread::scope(|scope| {
        for number in 1..=3 {
            let (lib, is_done) = (&lib, &is_done);
            scope.spawn(move || {
                let (mut dice, mut seat) = (Dice(number), Seat::new(lib, Folder::Recordings, Keep::All, false));
                while !is_done.load(done) {
                    let asked = [Ask::Step, Ask::All, Ask::Moved, Ask::Files(vec![name(&mut dice), name(&mut dice)])];
                    seat.look(&ask(asked[dice.roll(4)].clone(), least(dice.roll(9))));
                }
                let mut left = seat.look(&ask(Ask::All, least(5)))["left"].clone();
                while left != 0 {
                    left = seat.look(&ask(Ask::Step, None))["left"].clone();
                }
                let plain = plain(&lib.store, Folder::Recordings);
                seat.check(&plain);
                let newest: Vec<&Value> = seat.newest.iter().map(|note| &note["preview"]).collect();
                assert_eq!(newest, plain.rows.iter().take(5).map(|row| &row["preview"]).collect::<Vec<_>>());
            });
        }
        let mut dice = Dice(7);
        (0..1_500).for_each(|_| drop(change(&lib.store, &mut dice)));
        is_done.store(true, done);
    });
}
