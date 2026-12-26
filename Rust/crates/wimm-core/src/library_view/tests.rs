use std::fs::FileTimes;

use chrono::{Local, NaiveDate, TimeZone};

use super::*;
use crate::library::load_note;

struct Lib {
    _dir: tempfile::TempDir,
    store: Store,
}

fn library() -> Lib {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap());
    store.ensure_dirs().unwrap();
    Lib { _dir: dir, store }
}

/// `06-15_10` as a typed note of that hour.
fn typed(hour: &str) -> String {
    format!("Wimm_2026-{hour}-00-00.txt")
}

fn midnight(month: u32, day: u32) -> i64 {
    Local.from_local_datetime(&NaiveDate::from_ymd_opt(2026, month, day).unwrap().and_hms_opt(0, 0, 0).unwrap()).unwrap().timestamp_millis()
}

impl Lib {
    fn put(&self, name: &str, text: &str) {
        fs::write(self.store.recordings_dir().join(name), text).unwrap();
    }

    fn meta(&self, name: &str, meta: Value) {
        crate::sidecar::upsert(&self.store.recordings_dir().join(name).with_extension("meta.json"), meta.as_object().unwrap().clone()).unwrap();
    }

    fn drop(&self, name: &str) {
        fs::remove_file(self.store.recordings_dir().join(name)).unwrap();
    }

    fn view(&self, keep: Keep) -> View {
        View::new(self.store.clone(), Folder::Recordings, keep, false)
    }

    /// As Studio opens its list.
    fn kept(&self) -> View {
        self.view(Keep::All).kept_on_disk().unwrap()
    }

    /// Eight typed notes of June.
    fn june(&self) -> Vec<String> {
        let names: Vec<String> = (1..=8).map(|day| typed(&format!("06-{day:02}_10"))).collect();
        names.iter().for_each(|name| self.put(name, &format!("Заметка {name}")));
        names
    }

    /// Notes of June, a canceled one among the newest, and one without a date in its name, which is the newest.
    fn hud(&self) {
        let earlier = (5..=12).map(|day| format!("06-{day:02}_10"));
        for hour in earlier.chain((9..=12).map(|hour| format!("06-15_{hour:02}"))) {
            self.put(&typed(&hour), &hour);
        }
        self.meta(&typed("06-15_12"), json!({"isCanceled":true}));
        self.put("plain.txt", "без даты");
    }
}

/// The rows a window would hold after the answers so far.
#[derive(Default)]
struct Window(HashMap<String, Value>);

impl Window {
    fn take(&mut self, answer: &Value) {
        for name in answer["gone"].as_array().unwrap() {
            assert!(self.0.remove(name.as_str().unwrap()).is_some(), "{name} was never told");
        }
        for row in answer["rows"].as_array().unwrap() {
            self.0.insert(row["file"].as_str().unwrap().to_string(), row.clone());
        }
    }

    fn names(&self) -> Vec<&str> {
        let mut rows: Vec<&Value> = self.0.values().collect();
        rows.sort_by_key(|row| std::cmp::Reverse((row["date"].as_i64(), row["file"].as_str())));
        rows.iter().map(|row| row["file"].as_str().unwrap()).collect()
    }
}

fn ask(ask: Ask, newest: Option<Newest>) -> Look {
    Look { ask, newest, rows: None, only: None }
}

fn least(least: usize) -> Option<Newest> {
    Some(Newest { least, since: None })
}

fn files(names: &[&str]) -> Ask {
    Ask::Files(names.iter().map(|name| name.to_string()).collect())
}

fn told(answer: &Value, key: &str) -> Vec<String> {
    let name = |value: &Value| value["file"].as_str().or(value.as_str()).unwrap().to_string();
    answer[key].as_array().unwrap_or_else(|| panic!("no {key}: {answer}")).iter().map(name).collect()
}

/// Waits until the rows are on the disk, and lets the next call write them again.
fn written(view: &mut View) {
    let disk = view.disk.as_mut().unwrap();
    if let Some(saving) = disk.saving.take() {
        saving.join().unwrap();
    }
    disk.saved = None;
}

/// Lists and reads everything.
fn fresh(lib: &Lib) -> Window {
    whole(&mut lib.view(Keep::All))
}

fn whole(view: &mut View) -> Window {
    let mut window = Window::default();
    let mut answer = view.look(&ask(Ask::All, None)).unwrap();
    loop {
        window.take(&answer);
        if answer["left"] == 0 {
            return window;
        }
        answer = view.look(&ask(Ask::Step, None)).unwrap();
    }
}

#[test]
fn incremental_updates_deletion_and_bounded_projection() {
    let lib = library();
    let names: Vec<String> = (0..5).map(|i| typed(&format!("06-0{}_10", i + 1))).collect();
    for name in &names {
        lib.put(name, &"large text ".repeat(10_000));
        lib.meta(name, json!({"manualTitle":"Old", "noteCard":{"title":"T", "summary":"S"}}));
    }
    let all: Vec<&str> = names.iter().map(String::as_str).collect();
    let mut view = lib.view(Keep::All);
    let first = view.look(&ask(files(&all), least(2))).unwrap();
    assert_eq!((told(&first, "rows").len(), told(&first, "newest").len(), view.readings), (5, 2, 5));
    for row in first["rows"].as_array().unwrap() {
        let preview = row["preview"].as_str().unwrap();
        assert!(preview.starts_with("large text ") && preview.ends_with('…') && row["minutes"].as_f64().unwrap() > 1.0);
        assert!(row.get("needs_run").is_none() && row.get("state").is_none());
    }
    let same = view.look(&ask(files(&all), least(2))).unwrap();
    assert_eq!((&same["rows"], &same["newest"], &same["revision"], view.readings), (&json!([]), &Value::Null, &json!(1), 5));

    lib.put(&names[0], "Changed text");
    let changed = view.look(&ask(files(&all[..1]), least(2))).unwrap();
    assert_eq!((&changed["rows"][0]["preview"], &changed["newest"], view.readings), (&json!("Changed text"), &Value::Null, 6));

    lib.drop(&names[4]);
    let deleted = view.look(&ask(files(&all[4..]), least(2))).unwrap();
    assert_eq!((told(&deleted, "gone"), &deleted["total"]), (vec![names[4].clone()], &json!(4)));
    assert_eq!(told(&deleted, "newest"), [names[3].clone(), names[2].clone()]);
}

#[test]
fn reloads_coalesce_and_later_changes_update() {
    let lib = library();
    let name = typed("06-01_10");
    lib.put(&name, "one");
    let mut view = lib.view(Keep::All);
    for _ in 0..20 {
        view.look(&ask(files(&[&name]), least(1))).unwrap();
    }
    assert_eq!((view.readings, view.revision), (1, 1));
    lib.put(&name, "two");
    let answer = view.look(&ask(files(&[&name]), least(1))).unwrap();
    assert_eq!((&answer["newest"][0]["text"], view.readings, &answer["revision"]), (&json!("two"), 2, &json!(2)));
}

#[test]
fn hud_keeps_today_or_the_last_thirty_and_grows_by_pages() {
    let lib = library();
    let names = lib.june();
    let mut view = lib.view(Keep::All);
    let first = view.look(&ask(Ask::All, least(2))).unwrap();
    assert_eq!(told(&first, "newest"), [names[7].clone(), names[6].clone()]);
    let read = view.readings;
    let grown = view.look(&ask(files(&[]), least(4))).unwrap();
    assert_eq!((told(&grown, "newest").len(), view.readings - read, &grown["has_older"]), (4, 2, &json!(true)));
    let today = Newest { least: 2, since: Some(midnight(6, 4)) };
    assert_eq!(told(&view.look(&ask(files(&[]), Some(today))).unwrap(), "newest").len(), 5);
}

#[test]
fn hud_window_counts_today_from_the_newest_end() {
    let lib = library();
    for hour in ["06-13_10", "06-14_23", "06-15_01", "06-15_02", "06-15_03"] {
        lib.put(&typed(hour), hour);
    }
    let mut view = lib.view(Keep::Newest);
    let mut count = |least: usize, since: Option<i64>| {
        view.look(&ask(Ask::All, Some(Newest { least, since }))).unwrap();
        view.newest.len()
    };
    let today = Some(midnight(6, 15));
    assert_eq!([count(2, today), count(4, today), count(9, today), count(1, None), count(0, None)], [3, 4, 5, 1, 0]);
}

#[test]
fn hud_only_matches_full_projection_and_skips_canceled_notes() {
    let lib = library();
    lib.hud();
    let (mut full, mut hud) = (lib.view(Keep::All), lib.view(Keep::Newest));
    let (all, slice) = (full.look(&ask(Ask::All, least(3))).unwrap(), hud.look(&ask(Ask::All, least(3))).unwrap());
    assert_eq!((&all["newest"], &all["has_older"]), (&slice["newest"], &slice["has_older"]));
    assert_eq!(told(&slice, "newest"), ["plain.txt".to_string(), typed("06-15_11"), typed("06-15_10")]);
    assert_eq!((&slice["rows"], &slice["left"], &slice["has_older"]), (&json!([]), &json!(0), &json!(true)));
    // Three shown, the canceled one, and the one behind them that says there are older ones.
    assert_eq!(hud.readings, 5);
    let again = hud.look(&ask(Ask::All, least(3))).unwrap();
    assert_eq!((hud.readings, &again["revision"], &again["newest"]), (5, &slice["revision"], &Value::Null));
}

#[test]
fn hud_only_keeps_every_note_of_today() {
    let lib = library();
    lib.hud();
    let today = Some(Newest { least: 1, since: Some(midnight(6, 15)) });
    let slices = [Keep::All, Keep::Newest].map(|keep| lib.view(keep).look(&ask(Ask::All, today)).unwrap()["newest"].clone());
    assert_eq!(slices[0], slices[1]);
    assert_eq!(slices[0].as_array().unwrap().len(), 4);
}

#[test]
fn hud_only_shows_older_pages_building_only_the_new_notes() {
    let lib = library();
    lib.hud();
    let mut view = lib.view(Keep::Newest);
    view.look(&ask(Ask::All, least(3))).unwrap();
    let mut grow = |count: usize| {
        let before = view.readings;
        let answer = view.look(&ask(files(&[]), least(count))).unwrap();
        (told(&answer, "newest").len(), view.readings - before, answer["has_older"].clone())
    };
    // 09:00 was read already; the 12th and 11th are new, and the 10th is behind them.
    assert_eq!(grow(6), (6, 3, json!(true)));
    assert_eq!(grow(20), (12, 5, json!(false)));
    assert_eq!(grow(3), (3, 0, json!(true)));
}

#[test]
fn hud_only_targeted_reload_adds_and_removes_files() {
    let lib = library();
    lib.hud();
    let mut view = lib.view(Keep::Newest);
    view.look(&ask(Ask::All, least(3))).unwrap();
    let mut look = |name: &str| {
        let before = view.readings;
        let answer = view.look(&ask(files(&[name]), least(3))).unwrap();
        (answer["newest"].clone(), view.readings - before)
    };
    let names = |newest: &Value| told(&json!({"newest":newest}), "newest");
    let added = typed("06-16_08");
    lib.put(&added, "новая");
    let (newest, read) = look(&added);
    assert_eq!((names(&newest), read), (vec!["plain.txt".to_string(), added.clone(), typed("06-15_11")], 1));
    lib.drop("plain.txt");
    assert_eq!(names(&look("plain.txt").0), [added.clone(), typed("06-15_11"), typed("06-15_10")]);
    lib.put(&added, "другая");
    let (newest, read) = look(&added);
    assert_eq!((&newest[0]["text"], read), (&json!("другая"), 1));
}

/// The date of a row is the one the assistant and MCP give the note.
#[test]
fn hud_only_note_date_is_the_assistants_date() {
    let lib = library();
    lib.put(&typed("06-03_10"), "x");
    lib.put("copied.pdf", "x");
    lib.meta("copied.pdf", json!({"createdAt":"2020-01-02T03:04:05Z"}));
    lib.put("plain.txt", "x");
    // Copied with its old date of change.
    lib.put("moved.txt", "x");
    let old = SystemTime::UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    let moved = fs::File::options().write(true).open(lib.store.recordings_dir().join("moved.txt")).unwrap();
    moved.set_times(FileTimes::new().set_modified(old)).unwrap();
    let window = fresh(&lib);
    assert_eq!(window.0.len(), 4);
    for (name, row) in &window.0 {
        let note = load_note(&lib.store, &lib.store.recordings_dir().join(name)).unwrap();
        assert_eq!((row["date"].as_i64().unwrap(), row["id"].as_str().unwrap()), (note.date.timestamp_millis(), note.id.as_str()), "{name}");
    }
    assert_eq!(window.0["copied.pdf"]["date"], 1577934245000i64);
}

/// By date and not by name, whatever has to be read to know the date.
#[test]
fn first_load_hands_over_the_newest_notes_first() {
    let lib = library();
    lib.put("Яблоко.txt", "старое");
    lib.meta("Яблоко.txt", json!({"createdAt":"2002-01-01T10:00:00Z"}));
    for year in ["2099-01-01", "2099-01-02", "2001-01-01"] {
        lib.put(&format!("Wimm_{year}_10-00-00.txt"), year);
    }
    let mut view = lib.view(Keep::All);
    let first = view.look(&ask(Ask::All, least(2))).unwrap();
    assert_eq!(told(&first, "newest"), ["Wimm_2099-01-02_10-00-00.txt", "Wimm_2099-01-01_10-00-00.txt"]);
    let more = view.look(&ask(files(&[]), least(3))).unwrap();
    assert_eq!(told(&more, "newest")[2], "Яблоко.txt");
    assert_eq!(fresh(&lib).names().last(), Some(&"Wimm_2001-01-01_10-00-00.txt"));
}

#[test]
fn reconcile_leaves_the_rest_to_steps_a_save_gets_between() {
    let lib = library();
    let names = lib.june();
    let (mut view, mut window) = (lib.view(Keep::All), Window::default());
    let first = view.look(&ask(Ask::All, least(2))).unwrap();
    window.take(&first);
    // Two, and the one behind them.
    assert_eq!((view.readings, &first["left"], &first["total"]), (3, &json!(5), &json!(8)));

    let added = typed("06-20_10");
    lib.put(&added, "новая");
    lib.put(&names[0], "правка");
    let saved = view.look(&ask(files(&[&added, &names[0]]), least(2))).unwrap();
    window.take(&saved);
    assert_eq!((view.readings, &saved["left"], told(&saved, "newest")[0].as_str()), (5, &json!(4), added.as_str()));
    assert_eq!(told(&saved, "rows"), [added.clone(), names[0].clone()]);

    let step = view.look(&ask(Ask::Step, least(2))).unwrap();
    window.take(&step);
    assert_eq!((view.readings, &step["left"], &step["newest"]), (9, &json!(0), &Value::Null));
    assert_eq!(window.0, fresh(&lib).0);
    let nothing = view.look(&ask(Ask::Step, least(2))).unwrap();
    assert_eq!((view.readings, &nothing["rows"], &nothing["revision"]), (9, &json!([]), &step["revision"]));
}

#[test]
fn saves_patch_the_rows_as_a_listing_would_make_them() {
    let lib = library();
    let names = lib.june();
    let (mut view, mut window) = (lib.view(Keep::All), Window::default());
    window.take(&view.look(&ask(Ask::All, None)).unwrap());
    window.take(&view.look(&ask(Ask::Step, None)).unwrap());
    let mut check = |changed: &str| {
        window.take(&view.look(&ask(files(&[changed]), None)).unwrap());
        // What another file stood for until now is read in a step.
        window.take(&view.look(&ask(Ask::Step, None)).unwrap());
        assert_eq!(window.0, fresh(&lib).0, "{changed}");
        window.0.len()
    };
    lib.put(&names[3], "правка");
    assert_eq!(check(&names[3]), 8);
    lib.meta(&names[5], json!({"isCanceled":true}));
    assert_eq!(check(&names[5]), 7);
    // A recording takes the place of the picture that stood for the note.
    lib.put("Wimm_2026-07-01_10-00-00.heic", "x");
    assert_eq!(check("Wimm_2026-07-01_10-00-00.heic"), 8);
    lib.put("Wimm_2026-07-01_10-00-00.m4a", "x");
    assert_eq!(check("Wimm_2026-07-01_10-00-00.m4a"), 8);
    lib.put("Wimm_2026-07-01_10-00-00_screen1.heic", "x");
    lib.put("Wimm_2026-07-01_10-00-00_micro.m4a", "x");
    assert_eq!(check("Wimm_2026-07-01_10-00-00_screen1.heic"), 8);
    assert_eq!(check("Wimm_2026-07-01_10-00-00_micro.m4a"), 8);
    lib.drop("Wimm_2026-07-01_10-00-00.m4a");
    assert_eq!(check("Wimm_2026-07-01_10-00-00.m4a"), 9);
    lib.put("notes.zip", "x");
    assert_eq!(check("notes.zip"), 9);
}

/// A note without a date in its name moves when its file does.
#[test]
fn a_note_that_changes_its_date_is_told_once() {
    let lib = library();
    lib.june();
    lib.put("plain.txt", "без даты");
    let (mut view, mut window) = (lib.view(Keep::All), Window::default());
    window.take(&view.look(&ask(Ask::All, None)).unwrap());
    window.take(&view.look(&ask(Ask::Step, None)).unwrap());
    let afternoon = chrono::DateTime::from_timestamp_millis(midnight(6, 2) + 15 * 3_600_000).unwrap();
    lib.meta("plain.txt", json!({"createdAt":crate::identity::iso8601(afternoon)}));
    window.take(&view.look(&ask(files(&["plain.txt"]), None)).unwrap());
    assert_eq!((window.names()[6], view.items.len(), view.dates.len()), ("plain.txt", 9, 9));
    assert_eq!(window.0, fresh(&lib).0);
}

#[test]
fn updates_asked_together_run_one_after_the_other() {
    let lib = library();
    lib.june();
    let views = Mutex::new(Views::default());
    let number = open(&views, lib.view(Keep::All));
    let all = Look { ask: Ask::All, newest: least(20), rows: None, only: None };
    let rows = std::thread::scope(|scope| {
        let asked = [0, 1].map(|_| scope.spawn(|| with(&views, number, |view| view.look(&all).unwrap()).unwrap()));
        asked.map(|one| told(&one.join().unwrap(), "rows").len())
    });
    assert_eq!(rows.iter().sum::<usize>(), 8);
    assert_eq!(with(&views, number, |view| view.readings), Some(8));
    close(&views, number);
    assert_eq!(with(&views, number, |view| view.readings), None);
}

#[test]
fn gate_opens_only_when_the_folder_moved_or_too_long_ago() {
    let lib = library();
    let names = lib.june();
    let mut view = lib.view(Keep::All);
    let moved = |view: &mut View| view.look(&ask(Ask::Moved, None)).unwrap()["moved"].as_bool().unwrap();
    assert!(moved(&mut view) && !moved(&mut view));
    lib.put(&typed("06-21_10"), "чужая");
    assert!(moved(&mut view) && !moved(&mut view));
    lib.meta(&names[0], json!({"manualTitle":"Имя"}));
    assert!(moved(&mut view));
    // A save names its files: it neither opens nor closes the gate.
    view.look(&ask(files(&[&names[1]]), None)).unwrap();
    assert!(!moved(&mut view));

    // Rewritten in place: nothing moves, so it is seen once the listing is old.
    view.look(&ask(Ask::Step, None)).unwrap();
    lib.put(&names[2], "дописано");
    assert!(!moved(&mut view));
    let listed = view.listed.as_mut().unwrap();
    listed.1 = SystemTime::now() - LISTING_AGE;
    assert!(moved(&mut view));
    assert_eq!(view.look(&ask(Ask::Step, None)).unwrap()["rows"][0]["preview"], "дописано");
    // The clock was set back.
    view.listed.as_mut().unwrap().1 = SystemTime::now() + LISTING_AGE;
    assert!(moved(&mut view));
}

#[test]
fn activation_reload_runs_only_when_the_library_moved() {
    let lib = library();
    lib.june();
    let mut view = lib.view(Keep::All);
    let first = view.look(&ask(Ask::Moved, least(3))).unwrap();
    let still = view.look(&ask(Ask::Moved, least(3))).unwrap();
    assert_eq!((&still["revision"], &still["rows"], &still["newest"]), (&first["revision"], &json!([]), &Value::Null));
    let outside = typed("06-30_10");
    lib.put(&outside, "чужая");
    let moved = view.look(&ask(Ask::Moved, least(3))).unwrap();
    assert_eq!((told(&moved, "newest")[0].as_str(), &moved["total"]), (outside.as_str(), &json!(9)));
    assert!(moved["revision"].as_u64() > first["revision"].as_u64());
}

#[test]
fn a_view_does_not_wait_for_a_snapshot_or_another_view() {
    let lib = library();
    lib.june();
    let views = Mutex::new(Views::default());
    let library = Mutex::new(crate::library::StudioLibrary::new(lib.store.clone()));
    let [busy, free] = [0, 1].map(|_| open(&views, lib.view(Keep::All)));
    let answer = with(&views, busy, |_| {
        // Held as while a snapshot is taken in another thread.
        let _library = library.lock().unwrap();
        std::thread::scope(|scope| {
            let (told, answered) = std::sync::mpsc::channel();
            let views = &views;
            scope.spawn(move || told.send(with(views, free, |view| view.look(&ask(Ask::All, least(1))).unwrap())).unwrap());
            answered.recv_timeout(Duration::from_secs(20))
        })
    });
    assert_eq!(answer.unwrap().unwrap().unwrap()["total"], 8);
}

#[test]
fn a_note_written_while_it_is_read_is_read_again() {
    fn interrupted(path: &Path, file: &NoteFile, wanted: Wanted) -> Reading {
        let reading = view::read(path, file, wanted);
        // Another program, after this one has read the note.
        if reading.face.as_ref().is_some_and(|face| face.preview.as_deref() == Some("старое")) {
            crate::sidecar::write_atomically(path, "новое".as_bytes(), None).unwrap();
        }
        reading
    }
    let lib = library();
    let name = typed("06-01_10");
    lib.put(&name, "старое");
    let mut view = lib.view(Keep::All);
    view.read = interrupted;
    assert_eq!(view.look(&ask(files(&[&name]), None)).unwrap()["rows"][0]["preview"], "старое");
    view.look(&ask(Ask::All, None)).unwrap();
    assert_eq!(view.look(&ask(Ask::Step, None)).unwrap()["rows"][0]["preview"], "новое");
}

#[test]
fn a_panic_in_one_note_leaves_the_others() {
    fn broken(path: &Path, file: &NoteFile, wanted: Wanted) -> Reading {
        assert!(!path.to_string_lossy().contains("06-03"), "a note that breaks");
        view::read(path, file, wanted)
    }
    let lib = library();
    let names = lib.june();
    let mut view = lib.view(Keep::All);
    view.read = broken;
    let (mut window, first) = (Window::default(), view.look(&ask(Ask::All, least(2))).unwrap());
    window.take(&first);
    let rest = view.look(&ask(Ask::Hurry, None)).unwrap();
    window.take(&rest);
    assert_eq!((window.0.len(), window.0.contains_key(&names[2]), &rest["left"]), (7, false, &json!(0)));
    // The next listing tries it again.
    view.read = view::read;
    assert_eq!(view.look(&ask(Ask::All, None)).unwrap()["left"], 1);
    assert_eq!(told(&view.look(&ask(Ask::Step, None)).unwrap(), "rows"), [names[2].clone()]);
}

#[test]
fn a_file_that_cannot_be_opened_is_read_again() {
    use std::os::unix::fs::PermissionsExt;
    let lib = library();
    let name = typed("06-01_10");
    lib.put(&name, "текст");
    let path = lib.store.recordings_dir().join(&name);
    fs::set_permissions(&path, fs::Permissions::from_mode(0)).unwrap();
    let mut view = lib.view(Keep::All);
    assert_eq!(view.look(&ask(files(&[&name]), None)).unwrap()["rows"][0]["state"], "unreadable");
    // Opened again without a change that a stamp would show.
    view.items.values_mut().for_each(|item| assert!(item.stamp.is_none()));
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(view.look(&ask(files(&[&name]), None)).unwrap()["rows"][0]["preview"], "текст");
}

#[test]
fn a_step_takes_128_notes_or_one_large() {
    let lib = library();
    for i in 0..200 {
        lib.put(&format!("Wimm_2026-05-01_10-{:02}-{:02}.txt", i / 60, i % 60), "x");
    }
    let mut view = lib.view(Keep::All);
    let mut left = vec![view.look(&ask(Ask::All, None)).unwrap()["left"].as_u64().unwrap()];
    let large = "Wimm_2026-05-01_10-01-00.txt";
    lib.put(large, "y");
    fs::write(lib.store.recordings_dir().join(large).with_extension("meta.json"), json!({"raw":"ы".repeat(600_000)}).to_string()).unwrap();
    while *left.last().unwrap() > 0 {
        left.push(view.look(&ask(Ask::Step, None)).unwrap()["left"].as_u64().unwrap());
    }
    // 139 are newer than the large one: a full step, the rest up to it, it alone, the others.
    assert_eq!(left, [200, 72, 61, 60, 0]);

    // In a hurry the large one is read among the others, and nothing else is told than by steps.
    let (mut view, mut window) = (lib.view(Keep::All), Window::default());
    window.take(&view.look(&ask(Ask::All, None)).unwrap());
    let answer = view.look(&ask(Ask::Hurry, None)).unwrap();
    window.take(&answer);
    assert_eq!((view.readings, &answer["left"]), (200, &json!(0)));
    assert_eq!(window.0, fresh(&lib).0);
    assert_eq!(view.look(&ask(Ask::Hurry, None)).unwrap()["rows"], json!([]));
}

#[test]
fn rows_are_read_page_by_page_and_only_those_that_can_match() {
    let lib = library();
    for day in 1..=6 {
        lib.put(&format!("Wimm_2026-06-{day:02}_10-00-00.m4a"), "");
        lib.put(&format!("Wimm_2026-06-{day:02}_11-00-00.png"), "");
        lib.put(&format!("Wimm_2026-06-{day:02}_12-00-00.txt"), "x");
    }
    for day in [5, 4] {
        lib.meta(&format!("Wimm_2026-06-{day:02}_10-00-00.m4a"), json!({"transcription":{"transcript":"Да", "provider":"gemini"}}));
    }
    let mut view = lib.view(Keep::All);
    let mut page = |rows: usize, only: Only| {
        let look = |ask: Ask| Look { ask, newest: None, rows: Some(rows), only: Some(only) };
        let mut answer = view.look(&look(Ask::Moved)).unwrap();
        let mut told = told(&answer, "rows").len();
        while answer["left"] != 0 {
            answer = view.look(&look(Ask::Step)).unwrap();
            told += answer["rows"].as_array().unwrap().len();
        }
        told
    };
    assert_eq!(page(2, Only::Photo), 2);
    assert_eq!(page(4, Only::Photo), 2);
    // The 6th waits for a run, the 5th and 4th do not, the 3rd does.
    assert_eq!(page(2, Only::Untranscribed), 4);
    assert_eq!(page(3, Only::All), 1);
    assert_eq!(page(1, Only::Chat), 5);
    assert_eq!(page(100, Only::All), 4);

    // A row the window has is kept up to date below the page too.
    lib.put("Wimm_2026-06-01_12-00-00.txt", "правка");
    let answer = view.look(&Look { ask: Ask::All, newest: None, rows: Some(1), only: None }).unwrap();
    assert_eq!(answer["left"], 1);
}

#[test]
fn find_scans_what_the_iphone_shows() {
    let lib = library();
    lib.put(&typed("06-01_10"), &format!("{} Ёжик", "слово ".repeat(40)));
    lib.meta(&typed("06-01_10"), json!({"noteCard":{"summary":"Про МАЯК", "refined_text":"й"}}));
    lib.put(&typed("06-02_10"), "мои\u{306} маяк");
    lib.put(&typed("06-03_10"), "другое");
    let mut view = View::new(lib.store.clone(), Folder::Recordings, Keep::All, true);
    view.look(&ask(Ask::All, least(1))).unwrap();
    let found = |view: &View, query: &str| view.find(query);
    // The two newest are read by now.
    assert_eq!(found(&view, "маяк"), Some((vec![typed("06-02_10")], 1)));
    view.look(&ask(Ask::Step, None)).unwrap();
    assert_eq!(found(&view, " Маяк "), Some((vec![typed("06-02_10"), typed("06-01_10")], 0)));
    assert_eq!(found(&view, "МОЙ"), Some((vec![typed("06-02_10")], 0)));
    assert_eq!(found(&view, "2026-06-03"), Some((vec![typed("06-03_10")], 0)));
    // Beyond the preview, and across two fields.
    assert_eq!(found(&view, "ёжик").unwrap().0.len() + found(&view, "маяк й").unwrap().0.len() + found(&view, " ").unwrap().0.len(), 0);
    assert_eq!(found(&lib.view(Keep::All), "маяк"), None);
}

#[test]
fn the_newest_notes_have_their_pictures() {
    let lib = library();
    let voice = "Wimm_2026-06-01_10-00-00.m4a";
    lib.put(voice, "");
    lib.put("Wimm_2026-06-01_11-00-00.png", "");
    let mut view = lib.view(Keep::All);
    let first = view.look(&ask(Ask::All, least(5))).unwrap();
    assert_eq!((&first["newest"][0]["pictures"], &first["newest"][1]["pictures"]), (&json!(["Wimm_2026-06-01_11-00-00.png"]), &json!([])));
    // Taken during the recording, which does not change itself.
    lib.put("Wimm_2026-06-01_10-00-00_screen2.heic", "");
    lib.put("Wimm_2026-06-01_10-00-00_screen1.heic", "");
    let answer = view.look(&ask(files(&[voice]), least(5))).unwrap();
    assert_eq!(answer["newest"][1]["pictures"], json!(["Wimm_2026-06-01_10-00-00_screen1.heic", "Wimm_2026-06-01_10-00-00_screen2.heic"]));
    assert_eq!((view.readings, &view.look(&ask(Ask::All, least(5))).unwrap()["newest"]), (2, &Value::Null));
}

#[test]
fn the_trash_is_a_view_of_its_own() {
    let lib = library();
    let put = |name: &str, meta: Value| {
        fs::write(lib.store.trash_dir().join(name), "текст").unwrap();
        fs::write(lib.store.trash_dir().join(name).with_extension("meta.json"), meta.to_string()).unwrap();
    };
    put(&typed("06-01_10"), json!({"trashedAt":"2026-06-05T10:00:00Z"}));
    put("Wimm_2026-06-02_10-00-00_micro.m4a", json!({}));
    let mut view = View::new(lib.store.clone(), Folder::Trash, Keep::All, false);
    view.look(&ask(Ask::All, None)).unwrap();
    let answer = view.look(&ask(Ask::Step, None)).unwrap();
    assert_eq!((told(&answer, "rows"), &answer["rows"][0]["trashed_at"]), (vec![typed("06-01_10")], &json!(1780653600000i64)));
    // Told by its name, a sound made from a recording is no note either.
    let answer = view.look(&ask(files(&["Wimm_2026-06-02_10-00-00_micro.m4a"]), None)).unwrap();
    assert_eq!((&answer["rows"], &answer["total"]), (&json!([]), &json!(1)));
    // Without the key, when the file changed.
    put(&typed("06-01_10"), json!({}));
    assert!(view.look(&ask(files(&[&typed("06-01_10")]), None)).unwrap()["rows"][0]["trashed_at"].as_i64().unwrap() > 1780653600000);
    // No folder is an empty Trash, and no library is an error.
    fs::remove_dir_all(lib.store.trash_dir()).unwrap();
    assert_eq!(told(&view.look(&ask(Ask::Moved, None)).unwrap(), "gone"), [typed("06-01_10")]);
    fs::remove_dir_all(lib.store.recordings_dir()).unwrap();
    assert!(matches!(lib.view(Keep::All).look(&ask(Ask::All, None)), Err(SnapshotError::Missing)));
}

/// Which file stands for a note depends on the others: a sound made from it, and its screenshots.
#[test]
fn files_that_come_and_go_change_places_with_those_beside_them() {
    let lib = library();
    let [voice, small, screen] = [".m4a", "_mini.m4a", "_screen1.heic"].map(|end| format!("Wimm_2026-07-01_10-00-00{end}"));
    for other in [&small, &screen] {
        let (mut view, mut window) = (lib.view(Keep::All), Window::default());
        lib.put(other, "x");
        window.take(&view.look(&ask(Ask::All, None)).unwrap());
        window.take(&view.look(&ask(Ask::Step, None)).unwrap());
        assert_eq!(window.names(), [other]);
        lib.put(&voice, "x");
        window.take(&view.look(&ask(files(&[&voice]), None)).unwrap());
        assert_eq!(window.names(), [&voice]);
        lib.drop(&voice);
        window.take(&view.look(&ask(files(&[&voice]), None)).unwrap());
        window.take(&view.look(&ask(Ask::Step, None)).unwrap());
        assert_eq!(window.names(), [other]);
        lib.drop(other);
    }
}

/// An old note that becomes the newest is found without reading all the others.
#[test]
fn a_changed_note_is_looked_for_where_it_may_be_now() {
    let lib = library();
    lib.june();
    lib.put("plain.txt", "без даты");
    lib.meta("plain.txt", json!({"createdAt":"2020-01-01T10:00:00Z"}));
    for keep in [Keep::All, Keep::Newest] {
        let mut view = lib.view(keep);
        view.look(&ask(Ask::All, least(20))).unwrap();
        fs::remove_file(lib.store.recordings_dir().join("plain.meta.json")).unwrap();
        let answer = view.look(&ask(Ask::All, least(1))).unwrap();
        assert_eq!(told(&answer, "newest"), ["plain.txt"], "{keep:?}");
        lib.meta("plain.txt", json!({"createdAt":"2020-01-01T10:00:00Z"}));
    }
}

/// A Mac opens a file by either spelling of its name, so a caller may give the one the folder does not have.
#[test]
fn a_name_in_another_spelling_is_the_same_note() {
    let lib = library();
    let (joined, split, other) = ("Мо\u{439}.txt", "Мо\u{438}\u{306}.txt", "МО\u{419}.txt");
    lib.put(split, "раз");
    let (mut view, mut window) = (lib.view(Keep::All), Window::default());
    window.take(&view.look(&ask(files(&[joined]), None)).unwrap());
    assert_eq!(window.names(), [split]);
    for (name, text) in [(joined, "два"), (other, "три")] {
        lib.put(split, text);
        window.take(&view.look(&ask(files(&[name]), None)).unwrap());
        assert_eq!((window.names(), &window.0[split]["preview"]), (vec![split], &json!(text)));
    }
    lib.drop(split);
    window.take(&view.look(&ask(files(&[joined]), None)).unwrap());
    assert!(window.0.is_empty());
}

#[test]
fn an_unchanged_note_is_read_once_however_its_sidecar_is_spelled() {
    let lib = library();
    lib.put("Plan.txt", "текст");
    lib.put("plan.meta.json", "{}");
    let mut view = lib.view(Keep::All);
    for _ in 0..3 {
        view.look(&ask(Ask::All, None)).unwrap();
        view.look(&ask(Ask::Step, None)).unwrap();
    }
    assert_eq!((view.readings, view.revision), (1, 1));
}

/// The dates in names are local. After a journey a row must have the date that the open note has.
#[test]
fn in_another_time_zone_the_dates_are_read_again() {
    let lib = library();
    lib.june();
    let mut view = lib.view(Keep::All);
    view.look(&ask(Ask::Moved, None)).unwrap();
    view.look(&ask(Ask::Step, None)).unwrap();
    view.zone = || [-1, 1];
    let there = view.look(&ask(Ask::Moved, least(1))).unwrap();
    assert_eq!((&there["moved"], &there["left"], &there["gone"], &there["total"]), (&json!(true), &json!(6), &json!([]), &json!(8)));
    assert_eq!(told(&view.look(&ask(Ask::Step, None)).unwrap(), "rows").len(), 6);
    assert_eq!(view.look(&ask(Ask::Moved, None)).unwrap()["moved"], false);
}

/// A note saved on a journey is asked for by its name. Its date there must not be left on the disk as one of home.
#[test]
fn a_note_saved_in_another_time_zone_brings_a_new_listing() {
    let lib = left_by_studio();
    let page = || serde_json::from_slice::<Value>(&fs::read(kept::file(&lib.store)).unwrap()).unwrap();
    let home = page();
    let mut view = lib.kept();
    whole(&mut view);
    let name = typed("06-22_10");
    lib.put(&name, "в дороге");
    view.zone = || [-1, 1];
    written(&mut view);
    let there = view.look(&ask(files(&[&name]), None)).unwrap();
    assert_eq!(there["moved"], true);
    assert!(there["left"].as_u64().unwrap() > 0);
    written(&mut view);
    assert_eq!(page(), home);
    view.look(&ask(Ask::Hurry, None)).unwrap();
    written(&mut view);
    assert_eq!(page()["zone"], json!([-1, 1]));

    // Back home before anything was asked there, and a change of the zone during a call.
    let mut view = lib.kept();
    view.look(&ask(Ask::All, None)).unwrap();
    view.look(&ask(Ask::Hurry, None)).unwrap();
    written(&mut view);
    let home = page();
    lib.put(&name, "ещё раз");
    view.look(&ask(files(&[&name]), None)).unwrap();
    written(&mut view);
    assert_ne!(page(), home);
    let before = page();
    view.disk.as_mut().unwrap().is_old = true;
    view.zone = || [-1, 1];
    view.save();
    written(&mut view);
    assert!(view.disk.as_ref().unwrap().is_old);
    assert_eq!(page(), before);
}

/// The newest notes are read once more than their rows, and a change can fall between the two.
#[test]
fn a_change_that_is_taken_back_is_not_kept() {
    let lib = library();
    let name = typed("06-01_10");
    lib.put(&name, "текст");
    let mut view = lib.view(Keep::All);
    view.look(&ask(files(&[&name]), None)).unwrap();
    lib.meta(&name, json!({"noteCard":{"summary":"Итог"}}));
    assert_eq!(view.look(&ask(files(&[]), least(1))).unwrap()["newest"][0]["summary"], "Итог");
    lib.drop(&name.replace(".txt", ".meta.json"));
    assert_eq!(view.look(&ask(files(&[&name]), least(1))).unwrap()["newest"][0]["summary"], Value::Null);
}

/// A folder that is away for a moment is no reason to tell the window that its notes are gone.
#[test]
fn without_the_folder_no_note_is_told_as_gone() {
    let lib = library();
    let names = lib.june();
    let mut view = lib.view(Keep::All);
    view.look(&ask(Ask::All, least(2))).unwrap();
    let (folder, away) = (lib.store.recordings_dir(), lib.store.trash_dir().join("away"));
    fs::rename(&folder, &away).unwrap();
    for asked in [Ask::Step, files(&[&names[7]]), files(&[]), Ask::Moved] {
        assert!(matches!(view.look(&ask(asked, least(2))), Err(SnapshotError::Missing)));
    }
    fs::rename(&away, &folder).unwrap();
    let rest = view.look(&ask(Ask::Step, least(2))).unwrap();
    assert_eq!((told(&rest, "rows").len(), &rest["gone"], &rest["total"]), (5, &json!([]), &json!(8)));
}

/// A library with every kind of row, read once by a Studio that has quit.
fn left_by_studio() -> Lib {
    let lib = library();
    lib.hud();
    lib.put("Wimm_2026-06-03_10-00-00_AAAAAAAA.m4a", "звук");
    lib.meta("Wimm_2026-06-03_10-00-00_AAAAAAAA.m4a", json!({"duration":61.7, "transcription":{"localTranscript":"# Лодка\nдоски"}}));
    lib.put("Wimm_2026-06-04_10-00-00_BBBBBBBB.m4a", "тишина");
    lib.put("picture.heic", "");
    lib.put("\u{438}\u{306}од.txt", "по буквам");
    let mut view = lib.kept();
    assert_eq!(whole(&mut view).0, fresh(&lib).0);
    written(&mut view);
    lib
}

fn unreadable(_: &Path, _: &NoteFile, _: Wanted) -> Reading {
    panic!("read again")
}

/// The next start reads no note that is as it was, and shows the same.
#[test]
fn a_start_takes_over_what_the_last_one_read() {
    let lib = left_by_studio();
    let file = kept::file(&lib.store);
    let before = fs::metadata(&file).unwrap();
    assert_eq!((before.mode() & 0o777, fs::metadata(file.parent().unwrap()).unwrap().mode() & 0o777), (0o600, 0o700));

    let mut view = lib.kept();
    view.read = unreadable;
    let (mut window, first) = (Window::default(), view.look(&ask(Ask::All, least(2))).unwrap());
    window.take(&first);
    assert_eq!((&first["left"], told(&first, "newest").len()), (&json!(0), 2));
    assert_eq!((window.0, first["total"].as_u64()), (fresh(&lib).0, Some(fresh(&lib).0.len() as u64)));
    // Nothing is new, so nothing is written.
    written(&mut view);
    assert_eq!(fs::metadata(&file).unwrap().ino(), before.ino());
}

#[test]
fn a_start_reads_only_what_changed_since() {
    let lib = left_by_studio();
    let (changed, new, gone, canceled) = (typed("06-05_10"), typed("06-20_10"), typed("06-06_10"), typed("06-07_10"));
    lib.put(&changed, "другой текст");
    lib.put(&new, "новая");
    lib.drop(&gone);
    lib.meta(&canceled, json!({"isCanceled":true}));

    let mut view = lib.kept();
    let first = view.look(&ask(Ask::All, None)).unwrap();
    assert_eq!((&first["left"], &first["gone"]), (&json!(3), &json!([])));
    let names = told(&first, "rows");
    assert!([&changed, &new, &gone, &canceled].iter().all(|name| !names.contains(name)));
    let mut window = Window::default();
    window.take(&first);
    window.take(&view.look(&ask(Ask::Hurry, None)).unwrap());
    assert_eq!(window.0, fresh(&lib).0);

    // It leaves the change for the start after it, without the note that is gone.
    written(&mut view);
    assert!(!fs::read_to_string(kept::file(&lib.store)).unwrap().contains(&gone));
    let mut next = lib.kept();
    next.read = unreadable;
    assert_eq!(whole(&mut next).0, fresh(&lib).0);
}

/// Another zone, another version of the code, and a file that is cut off or gone.
#[test]
fn rows_that_cannot_be_trusted_are_read_again() {
    let lib = left_by_studio();
    let file = kept::file(&lib.store);
    let page = fs::read_to_string(&file).unwrap();
    let all = fresh(&lib).0;
    let left = |view: &mut View| view.look(&ask(Ask::All, None)).unwrap()["left"].as_u64().unwrap() as usize;
    assert_eq!(left(&mut lib.kept()), 0);

    let mut abroad = lib.kept();
    abroad.zone = || [-1, 1];
    assert!(left(&mut abroad) >= all.len());
    let older = page.replacen(env!("WIMM_CORE_CODE"), "0000", 1);
    assert_ne!(older, page);
    for damaged in [&older, &page[..page.len() / 2], ""] {
        fs::write(&file, damaged).unwrap();
        assert!(left(&mut lib.kept()) >= all.len());
    }
    fs::remove_file(&file).unwrap();
    assert_eq!(whole(&mut lib.kept()).0, all);
}

/// A note that could not be read is no row to start with.
#[test]
fn only_whole_readings_are_kept() {
    let lib = library();
    let names = lib.june();
    let mut view = lib.kept();
    view.read = |path, file, wanted| {
        assert!(!path.ends_with("Wimm_2026-06-01_10-00-00.txt"));
        Reading { is_whole: !path.ends_with("Wimm_2026-06-02_10-00-00.txt"), ..view::read(path, file, wanted) }
    };
    assert_eq!(whole(&mut view).0.len(), 7);
    written(&mut view);
    let mut next = lib.kept();
    assert_eq!(next.look(&ask(Ask::All, None)).unwrap()["left"], 2);
    assert_eq!(whole(&mut next).names().len(), 2);
    assert_eq!(names.len(), 8);
}

/// While notes keep coming, the rows are written now and then, not with each of them.
#[test]
fn rows_are_not_written_after_every_note() {
    let lib = library();
    lib.june();
    let mut view = lib.kept();
    assert!(view.look(&ask(Ask::All, None)).unwrap()["left"] != 0 && view.disk.as_ref().unwrap().saved.is_none());
    whole(&mut view);
    let first = view.disk.as_ref().unwrap().saved;
    assert!(first.is_some());
    let name = typed("06-21_10");
    lib.put(&name, "ещё одна");
    view.look(&ask(files(&[&name]), None)).unwrap();
    assert!(view.disk.as_ref().unwrap().saved == first && view.disk.as_ref().unwrap().is_old);
    view.disk.as_mut().unwrap().saved = Instant::now().checked_sub(SAVING_AGE);
    view.look(&ask(Ask::Step, None)).unwrap();
    assert!(!view.disk.as_ref().unwrap().is_old);
    written(&mut view);
    assert!(fs::read_to_string(kept::file(&lib.store)).unwrap().contains(&name));
}

/// The others hold whole texts, or not every note.
#[test]
fn only_the_list_of_recordings_is_kept() {
    let lib = library();
    let view = |folder, keep, is_searched| View::new(lib.store.clone(), folder, keep, is_searched).kept_on_disk().is_some();
    assert!(view(Folder::Recordings, Keep::All, false));
    assert!(!view(Folder::Recordings, Keep::All, true) && !view(Folder::Recordings, Keep::Newest, false));
    assert!(!view(Folder::Trash, Keep::All, false));
}

mod model;
