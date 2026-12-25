//! What Swift showed of invented libraries, recorded once in `tests/swift_library_*.json`, is demanded of the operations of
//! `view_ops`.
//!
//! Each file is a list of rows `{name, function, input, answer}`. The rows `files` of a world together are its library, and
//! the rows that name the world were read from it. A row `… recorded` says how many rows its test wrote, so a recording that
//! broke off fails here. The operations answer in a form of their own and leave the words of the screen to Swift, so both
//! answers are brought to one form first; what is left out on the way is said there.
//!
//! A difference is allowed only when `tests/library_differences.json` holds it: groups `{reason, rows}`, each row with its
//! file, name, case, and for every field that differs what Swift and what Rust says.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::env;
use std::fs::{self, File, FileTimes};
use std::io::Write;
use std::os::macos::fs::{FileTimesExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, UNIX_EPOCH};

use chrono::{DateTime, Local, NaiveTime};
use serde_json::{json, Map, Value};
use tempfile::TempDir;
use unicode_segmentation::UnicodeSegmentation;

use crate::document_blocks::sha256;
use crate::letters::swift_trim;
use crate::library::{stable_id, NoteFile, NoteKind};
use crate::library_view::Views;
use crate::runs::{of_provider, TranscriptKind};
use crate::session_store::from_base64;
use crate::view::{self, Wanted};
use crate::{lost_media, view_ops, Store};

/// The zone that a child process compares, because the zone is the process's.
const ZONE: &str = "WIMM_LIBRARY_ZONE";
/// A folder for the rows that differ, in the form of the list: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_LIBRARY_OUT";
/// Rows that name no zone must read the same in each of these.
const ZONES: [&str; 3] = ["UTC", "Europe/Berlin", "America/New_York"];

#[test]
fn notes_match_swift() {
    check("notes_match_swift", "swift_library_notes.json", "notes");
}

#[test]
fn rows_match_swift() {
    check("rows_match_swift", "swift_library_rows.json", "rows");
}

#[test]
fn windows_match_swift() {
    check("windows_match_swift", "swift_library_windows.json", "windows");
}

#[test]
fn drafts_match_swift() {
    check("drafts_match_swift", "swift_library_drafts.json", "drafts");
}

#[test]
fn lost_media_matches_swift() {
    check("lost_media_matches_swift", "swift_library_lost.json", "lost");
}

// The comparison.

fn recorded(file: &str) -> Vec<Value> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join(file);
    let text = fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{file}: {error}"))
}

/// `label` is the test that wrote the file.
fn check(test: &str, file: &str, label: &str) {
    let rows = recorded(file);
    let Ok(here) = env::var(ZONE) else { return check_zones(test, file, label, &rows) };
    // The libraries of the lists and windows are those of the notes.
    let sources = if ["rows", "windows"].contains(&label) { recorded("swift_library_notes.json") } else { rows.clone() };
    let mut worlds = Worlds { sources, open: HashMap::new(), lost: HashMap::new() };
    let known = listed(file);
    let (mut problems, mut different) = (Vec::new(), Vec::new());
    let (mut same, mut allowed) = (0, 0);
    for row in rows.iter().filter(|row| is_compared(row) && zone(row).is_none_or(|zone| zone == here)) {
        let name = string(row, "name");
        let (swift, rust) = both(row, &mut worlds);
        let found = differences(&swift, &rust);
        let expected = known.get(name).cloned().unwrap_or_default();
        if found == expected {
            if found.is_empty() { same += 1 } else { allowed += 1 }
            continue;
        }
        let unlisted: Map<String, Value> = found.iter().filter(|(key, value)| expected.get(*key) != Some(value)).map(|(key, value)| (key.clone(), value.clone())).collect();
        let settled: Vec<&String> = expected.keys().filter(|key| !found.contains_key(*key)).collect();
        problems.push(format!("{name} «{}»: {}{}", case(row), clipped(&json!(unlisted).to_string()),
                              if settled.is_empty() { String::new() } else { format!("; listed, but the same: {settled:?}") }));
        if !unlisted.is_empty() {
            different.push(json!({"file":file, "name":name, "case":case(row), "fields":unlisted}));
        }
    }
    println!("{file}, {here}: {same} rows the same, {allowed} listed, {} wrong", problems.len());
    if let (Ok(folder), false) = (env::var(OUT), different.is_empty()) {
        fs::write(Path::new(&folder).join(format!("{test} {}.json", here.replace('/', "-"))), serde_json::to_string_pretty(&different).unwrap()).unwrap();
    }
    let shown: Vec<&str> = problems.iter().take(40).map(String::as_str).collect();
    assert!(problems.is_empty(), "{} problems in {file}\n\n{}", problems.len(), shown.join("\n"));
}

/// The recording and the list themselves, then every zone in a process of its own.
fn check_zones(test: &str, file: &str, label: &str, rows: &[Value]) {
    let mut problems = Vec::new();
    let own = rows.iter().filter(|row| row["function"] != "recorded").count();
    if own == 0 || !rows.iter().any(|row| row["name"] == format!("{label} recorded") && row["answer"] == own) {
        problems.push(format!("{file}: broken off, {own} rows"));
    }
    let names: HashSet<&str> = rows.iter().map(|row| string(row, "name")).collect();
    problems.extend(listed(file).keys().filter(|name| !names.contains(name.as_str())).map(|name| format!("{name}: listed, but there is no such row")));
    for zone in rows.iter().filter_map(zone) {
        assert!(ZONES.contains(&zone), "nobody compares {zone}");
    }
    let name = format!("{}::{test}", module_path!().split_once("::").unwrap().1);
    for zone in ZONES {
        let run = Command::new(env::current_exe().unwrap()).args([&name, "--exact", "--nocapture"]).env("TZ", zone).env(ZONE, zone).output().unwrap();
        let said = String::from_utf8_lossy(&run.stdout);
        said.lines().filter(|line| line.contains("rows the same")).for_each(|line| println!("{line}"));
        // No test of that name is a success too.
        if !run.status.success() || !said.contains("1 passed") {
            problems.push(format!("{zone}: {}\n{}", run.status, String::from_utf8_lossy(&run.stderr)));
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n\n"));
}

/// The fields that may differ, by row.
fn listed(file: &str) -> HashMap<String, Map<String, Value>> {
    let mut known: HashMap<String, Map<String, Value>> = HashMap::new();
    for group in recorded("library_differences.json") {
        assert!(!string(&group, "reason").is_empty(), "a group without a reason");
        for row in list(&group, "rows").iter().filter(|row| row["file"] == file) {
            let fields = known.entry(string(row, "name").into()).or_default();
            for (key, value) in row["fields"].as_object().unwrap() {
                assert!(fields.insert(key.clone(), value.clone()).is_none(), "{}: {key} is listed twice", row["name"]);
            }
        }
    }
    known
}

/// Not the count, nor the files of the drafts and of the lost media, whose answers are in the other rows.
fn is_compared(row: &Value) -> bool {
    match string(row, "function") {
        "recorded" => false,
        "files" => ["main", "legacy", "trash"].contains(&string(&row["input"], "world")),
        _ => true,
    }
}

/// The zone Swift was in, where that matters. The dates of the Trash come from names.
fn zone(row: &Value) -> Option<&str> {
    if row["function"] == "iphone_trash" { Some("UTC") } else { row["input"]["zone"].as_str() }
}

fn case(row: &Value) -> Value {
    let input = &row["input"];
    if input["case"].is_string() { input["case"].clone() } else { input.clone() }
}

/// What differs, by field. What is null is not there.
fn differences(swift: &Value, rust: &Value) -> Map<String, Value> {
    let (Value::Object(swift), Value::Object(rust)) = (swift, rust) else {
        let pair = || Map::from_iter([("answer".to_string(), json!({"swift":swift, "rust":rust}))]);
        return if same(swift, rust) { Map::new() } else { pair() };
    };
    let keys: std::collections::BTreeSet<&String> = swift.keys().chain(rust.keys()).collect();
    let of = |fields: &Map<String, Value>, key: &str| fields.get(key).cloned().unwrap_or(Value::Null);
    keys.into_iter().map(|key| (key, of(swift, key), of(rust, key))).filter(|(_, swift, rust)| !same(swift, rust))
        .map(|(key, swift, rust)| (key.clone(), json!({"swift":swift, "rust":rust}))).collect()
}

/// Swift writes `2` where a `2.0` stands here.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::Array(a), Value::Array(b)) => a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b)),
        (Value::Object(a), Value::Object(b)) => a.len() == b.len() && a.iter().all(|(key, a)| b.get(key).is_some_and(|b| same(a, b))),
        _ => a == b,
    }
}

fn clipped(text: &str) -> String {
    let start: String = text.chars().take(700).collect();
    if start.len() < text.len() { start + "…" } else { start }
}

// Reading a row.

fn string<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key].as_str().unwrap_or_else(|| panic!("no text {key} in {}", clipped(&value.to_string())))
}

fn number(value: &Value, key: &str) -> i64 {
    value[key].as_i64().unwrap_or_else(|| panic!("no number {key} in {}", clipped(&value.to_string())))
}

fn list<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value[key].as_array().unwrap_or_else(|| panic!("no list {key} in {}", clipped(&value.to_string())))
}

/// These fields and no others.
fn only(value: &Value, keys: &[&str]) -> Map<String, Value> {
    keys.iter().filter(|key| !value[**key].is_null()).map(|key| (key.to_string(), value[*key].clone())).collect()
}

fn filled(value: Value) -> Value {
    match value {
        Value::Object(fields) => fields.into_iter().filter(|(_, value)| !value.is_null()).collect::<Map<_, _>>().into(),
        _ => value,
    }
}

/// A long text as the recording has it.
fn told(text: &Value) -> Value {
    match text.as_str() {
        Some(text) if text.len() > 3000 => {
            let start: String = text.graphemes(true).take(40).collect();
            json!({"bytes":text.len(), "characters":text.graphemes(true).count(), "sha256":sha256(text), "start":start})
        }
        _ => text.clone(),
    }
}

/// `Recordings/a.txt` as its folder and its name.
fn split(path: &str) -> (&str, &str) {
    path.rsplit_once('/').unwrap()
}

fn yes(is: bool) -> Value {
    if is { json!(true) } else { Value::Null }
}

// An invented library.

struct Place {
    _dir: TempDir,
    base: PathBuf,
    store: Store,
    views: Mutex<Views>,
}

impl Place {
    fn new<'a>(files: impl IntoIterator<Item = &'a Value>) -> Place {
        let dir = TempDir::new().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let store = Store::at(&base);
        store.ensure_dirs().unwrap();
        let place = Place { _dir: dir, base, store, views: Mutex::default() };
        files.into_iter().for_each(|file| place.put(file));
        place
    }

    fn put(&self, file: &Value) {
        let path = self.base.join(string(file, "path"));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        if file["folder"] == true {
            return fs::create_dir(&path).unwrap();
        }
        let bytes = file["base64"].as_str().map_or_else(|| string(file, "text").into(), |data| from_base64(data).unwrap());
        let mut target = File::create_new(&path).unwrap();
        (0..file["times"].as_i64().unwrap_or(1)).for_each(|_| target.write_all(&bytes).unwrap());
        let time = |key: &str| UNIX_EPOCH + Duration::from_millis(u64::try_from(number(file, key)).unwrap());
        target.set_times(FileTimes::new().set_modified(time("modified"))).unwrap();
        target.set_times(FileTimes::new().set_created(time("created"))).unwrap();
    }

    fn ask(&self, op: &str, request: Value) -> Value {
        // A fault is an answer too: it is shown where Swift had another.
        view_ops::answer(&self.store, &self.views, op, request.as_object().unwrap().clone()).unwrap_or_else(|fault| json!({"fault":format!("{fault:?}")}))
    }

    /// Every row of a folder, newest first, as a window gathers them.
    fn rows(&self, folder: &str, search: bool) -> (Value, Vec<Value>) {
        let view = self.ask("library_open", json!({"folder":folder, "keep":"all", "search":search}))["view"].clone();
        let mut rows = Vec::new();
        for ask in std::iter::once("all").chain(std::iter::repeat("step")) {
            let told = self.ask("library_view", json!({"view":view, "ask":ask}));
            rows.extend(list(&told, "rows").iter().cloned());
            if told["left"] == 0 {
                assert_eq!(told["total"], rows.len());
                break;
            }
        }
        // As the window orders them: a date is known only when the note was read, so a later step can have a newer one.
        rows.sort_by_cached_key(|row| std::cmp::Reverse((number(row, "date"), string(row, "file").to_string())));
        (view, rows)
    }
}

struct World {
    place: Place,
    /// Of `Recordings`, or of `Trash` in the world of that name.
    rows: Vec<Value>,
    folder: &'static str,
    by_file: HashMap<String, Value>,
    /// A view that can be searched.
    searched: Value,
}

impl World {
    fn new(name: &str, files: Vec<&Value>) -> World {
        let place = Place::new(files);
        let folder = if name == "trash" { "trash" } else { "recordings" };
        let (_, rows) = place.rows(folder, false);
        let (searched, same) = place.rows(folder, true);
        assert_eq!(rows, same, "a view that is searched has other rows");
        let folder = if name == "trash" { "Trash" } else { "Recordings" };
        let by_file = rows.iter().map(|row| (format!("{folder}/{}", string(row, "file")), row.clone())).collect();
        World { place, rows, folder, by_file, searched }
    }

    /// `None` for what is no note: a file of a folder that no operation reads, or a folder.
    fn note(&self, path: &str) -> Option<Value> {
        let (folder, name) = split(path);
        let folder = match folder { "Recordings" => "recordings", "Trash" => "trash", _ => return None };
        let note = self.place.ask("note_view", json!({"folder":folder, "file":name, "more":true}));
        if note == json!({"refused":"note_missing"}) {
            assert!(self.row(path).is_null(), "{path} has a row and is no note");
            return None;
        }
        assert!(note["state"].is_string(), "{path}: {note}");
        Some(note)
    }

    fn row(&self, path: &str) -> Value {
        self.by_file.get(path).cloned().unwrap_or_default()
    }

    fn named(&self, names: &Value) -> Vec<(String, Value)> {
        names.as_array().unwrap_or_else(|| panic!("{names}")).iter().map(|name| (format!("{}/{}", self.folder, name.as_str().unwrap()), Value::Null)).collect()
    }
}

struct Worlds {
    sources: Vec<Value>,
    open: HashMap<String, World>,
    /// As it is, and after the texts were saved, with what was answered then.
    lost: HashMap<String, (Place, Place, Value)>,
}

impl Worlds {
    fn files(&self, world: &str) -> Vec<&Value> {
        let own = self.sources.iter().filter(|row| row["function"] == "files" && row["input"]["world"] == world);
        own.flat_map(|row| list(&row["input"], "files")).collect()
    }

    fn of(&mut self, name: &str) -> &World {
        if !self.open.contains_key(name) {
            let world = World::new(name, self.files(name));
            self.open.insert(name.into(), world);
        }
        &self.open[name]
    }

    fn lost(&mut self, name: &str) -> &(Place, Place, Value) {
        if !self.lost.contains_key(name) {
            let (before, after) = (Place::new(self.files(name)), Place::new(self.files(name)));
            let saved = after.ask("lost_media", json!({"apply":true}));
            self.lost.insert(name.into(), (before, after, saved));
        }
        &self.lost[name]
    }
}

// Asking.

/// Swift's answer and the one of the operations, in one form.
fn both(row: &Value, worlds: &mut Worlds) -> (Value, Value) {
    let (function, input, swift) = (string(row, "function"), &row["input"], &row["answer"]);
    match function {
        "kind" => {
            let name = format!("Recordings/note{}{}", if input["ext"] == "" { "" } else { "." }, string(input, "ext"));
            let place = Place::new(&[json!({"path":name, "text":"x", "created":1_796_119_200_000i64, "modified":1_796_119_200_000i64})]);
            (swift.clone(), json!({"kind":NoteKind::of(Path::new(&name)).as_str(), "listed":!place.rows("recordings", false).1.is_empty()}))
        }
        "provider_kind" => (swift.clone(), kind_of(input["provider"].as_str())),
        "stable_id" => {
            let store = Store::at("/invented");
            (swift.clone(), json!(stable_id(&store, &store.base_dir().join(string(input, "path")))))
        }
        "normalized" => (swift.clone(), normalized(string(input, "text"))),
        "waiting" | "item" => drafts(function, input, swift, worlds),
        "duration" => (swift.clone(), duration(&input["seconds"])),
        "scan" | "command" | "applied" | "late" => lost(function, input, swift, worlds),
        _ => of_library(function, input, swift, worlds.of(string(input, "world"))),
    }
}

fn kind_of(provider: Option<&str>) -> Value {
    match of_provider(provider) {
        Some(TranscriptKind::Local) => json!("local"),
        Some(TranscriptKind::Cloud) => json!("cloud"),
        _ => Value::Null,
    }
}

fn of_library(function: &str, input: &Value, swift: &Value, world: &World) -> (Value, Value) {
    let file = input["file"].as_str().unwrap_or_default();
    match function {
        "files" => {
            let shown = list(input, "files").iter().filter(|file| world.by_file.contains_key(string(file, "path")));
            lists(paths(swift), shown.map(|file| (string(file, "path").into(), Value::Null)).collect())
        }
        // Which notes there are. In which order the lists have them is in the `order` rows.
        "listing" => {
            let (mut swift, mut rust) = (paths(swift), world.rows.iter().map(|row| (format!("{}/{}", world.folder, string(row, "file")), Value::Null)).collect::<Vec<_>>());
            swift.sort_by(|a, b| a.0.cmp(&b.0));
            rust.sort_by(|a, b| a.0.cmp(&b.0));
            lists(swift, rust)
        }
        "dates" => {
            let files = swift.as_object().unwrap().keys();
            (swift.clone(), Value::Object(files.map(|file| (file.clone(), world.note(file).map_or(Value::Null, |note| note["date"].clone()))).collect()))
        }
        "studio_order" | "iphone_order" => {
            let mut swift: Vec<(String, Value)> = swift.as_array().unwrap().iter().map(|pair| (pair[0].as_str().unwrap().into(), pair[1].clone())).collect();
            // Studio's list is turned round when it is drawn.
            if function == "studio_order" {
                swift.reverse();
            }
            lists(swift, world.rows.iter().map(|row| (format!("{}/{}", world.folder, string(row, "file")), row["date"].clone())).collect())
        }
        "iphone_filter" => {
            let view = world.place.ask("library_open", json!({"folder":"recordings", "keep":"all"}))["view"].clone();
            let mut rows = Vec::new();
            for ask in std::iter::once("all").chain(std::iter::repeat("step")) {
                let told = world.place.ask("library_view", json!({"view":view, "ask":ask, "only":input["filter"]}));
                rows.extend(list(&told, "rows").iter().cloned());
                if told["left"] == 0 {
                    break;
                }
            }
            rows.sort_by_cached_key(|row| std::cmp::Reverse((number(row, "date"), string(row, "file").to_string())));
            // Rows that were read on the way are told too.
            rows.retain(|row| input["filter"] == phone_kind(row) || input["filter"] == "untranscribed" && row["needs_run"] == true);
            lists(paths(swift), rows.iter().map(|row| (format!("Recordings/{}", string(row, "file")), Value::Null)).collect())
        }
        "iphone_find" => {
            // An empty search is the list itself: the operation is not asked.
            let found = match string(input, "folded") {
                "" => json!(world.rows.iter().map(|row| row["file"].clone()).collect::<Vec<_>>()),
                _ => world.place.ask("library_find", json!({"view":world.searched, "query":input["query"]}))["files"].clone(),
            };
            let mut rows = world.rows.iter().map(|row| &row["file"]);
            assert!(found.as_array().unwrap().iter().all(|file| rows.any(|row| row == file)), "found in another order than the list");
            lists(paths(swift), world.named(&found))
        }
        "iphone_trash" => trash(swift, world),
        "window" => window(input, swift, world),
        _ => {
            let Some(note) = world.note(file) else { return (json!({"is_there":true}), json!({"is_there":false})) };
            let row = world.row(file);
            match function {
                "note" => note_fields(swift, &note, &row),
                "iphone_note" => phone_note(swift, &note, &row),
                "studio_row" => studio_row(swift, &note, &row),
                "open_note" => (open_note_of_swift(swift), open_note(&note, split(file).0)),
                "iphone_row" => phone_row(swift, &row, &world.place.base.join(file)),
                _ => panic!("unknown function {function}"),
            }
        }
    }
}

// Lists.

fn paths(names: &Value) -> Vec<(String, Value)> {
    names.as_array().unwrap().iter().map(|name| (name.as_str().unwrap().into(), Value::Null)).collect()
}

/// Two lists as what only one of them has, whose date is another, and which of the others stand elsewhere.
fn lists(swift: Vec<(String, Value)>, rust: Vec<(String, Value)>) -> (Value, Value) {
    let maps = [&swift, &rust].map(|list| list.iter().map(|(name, date)| (name.as_str(), date)).collect::<HashMap<_, _>>());
    assert_eq!([swift.len(), rust.len()], [maps[0].len(), maps[1].len()], "a note twice");
    let shared = |list: &[(String, Value)]| -> Vec<String> {
        list.iter().filter(|(name, _)| maps[0].get(name.as_str()).is_some_and(|date| maps[1].get(name.as_str()) == Some(date))).map(|(name, _)| name.clone()).collect()
    };
    let (order, other) = (shared(&swift), shared(&rust));
    let side = |list: &[(String, Value)], order: &[String], other: &[String]| {
        let mut fields: Map<String, Value> = list.iter().filter(|(name, _)| !order.contains(name))
            .map(|(name, date)| (name.clone(), if date.is_null() { json!(true) } else { date.clone() })).collect();
        let elsewhere: Vec<&String> = order.iter().zip(other).filter(|(a, b)| a != b).map(|(a, _)| a).collect();
        fields.insert("order".into(), json!(elsewhere));
        Value::Object(fields)
    };
    (side(&swift, &order, &other), side(&rust, &other, &order))
}

fn window(input: &Value, swift: &Value, world: &World) -> (Value, Value) {
    let today = input["today"].as_i64().map(|today| {
        let day = DateTime::from_timestamp_millis(today).unwrap().with_timezone(&Local).date_naive();
        day.and_time(NaiveTime::MIN).and_local_timezone(Local).earliest().unwrap().timestamp_millis()
    });
    let place = &world.place;
    let mut told = Vec::new();
    for keep in ["all", "newest"] {
        let view = place.ask("library_open", json!({"folder":"recordings", "keep":keep}))["view"].clone();
        told.push(place.ask("library_view", json!({"view":view, "ask":"moved", "newest":{"least":input["limit"], "since":today}, "rows":0})));
        place.ask("library_close", json!({"view":view}));
    }
    assert_eq!([&told[0]["newest"], &told[0]["has_older"]], [&told[1]["newest"], &told[1]["has_older"]], "the two readings differ");
    let notes = list(&told[0], "newest");
    for note in notes {
        assert_eq!(*note, place.ask("note_view", json!({"folder":"recordings", "file":note["file"]})), "a note of the window is another alone");
    }
    // ⌥V takes the last note that has something to paste.
    let paste = notes.iter().find(|note| note["is_insertable"] == true).map(|note| format!("Recordings/{}", string(note, "file")));
    let names = json!(notes.iter().map(|note| &note["file"]).collect::<Vec<_>>());
    let mut files = paths(&swift["files"]);
    files.reverse();
    let (mut before, mut after) = lists(files, world.named(&names));
    (before["has_older"], before["paste"]) = (swift["older"].clone(), swift["paste"].clone());
    (after["has_older"], after["paste"]) = (told[0]["has_older"].clone(), json!(paste));
    (before, after)
}

// One note.

/// The text on the screen, as it is stored.
fn shown(note: &Value) -> &Value {
    note["shown"].as_str().map_or(&Value::Null, |key| &note[key])
}

/// What Swift wrote in place of a text that is missing. The operation gives a code, and the words stay Swift's.
fn or_words(note: &Value) -> Value {
    if !shown(note).is_null() {
        return shown(note).clone();
    }
    json!(match (string(note, "state"), string(note, "kind")) {
        ("no_speech" | "skipped", _) => "No speech detected",
        ("failed", _) => "Transcription failed",
        ("unreadable", _) => "The note's file could not be read",
        (_, "text") => "",
        _ => "No text recognized",
    })
}

/// Pictures without the note's own file, which the operation names for a picture and a document.
fn beside(note: &Value) -> Vec<&Value> {
    list(note, "pictures").iter().filter(|name| **name != note["file"]).collect()
}

fn note_fields(swift: &Value, note: &Value, row: &Value) -> (Value, Value) {
    let same = ["id", "kind", "sidecar", "preview", "duration", "title", "summary", "origin"];
    let (mut before, mut after) = (only(swift, &same), only(note, &same));
    let mut put = |key: &str, swift: Value, rust: Value| {
        before.insert(key.into(), swift);
        after.insert(key.into(), rust);
    };
    let is_silent = swift["speech"] == "no_speech";
    // Without a body, Swift's text is one of its sentences, which `shown` has.
    let text = if swift["body"].is_string() && !(is_silent && swift["kind"] == "audio") { swift["text"].clone() } else { Value::Null };
    let made = match swift["body"].as_str() {
        Some("transcript" | "legacyTranscript") if !text.is_null() => match (&swift["provider"], kind_of(swift["provider"].as_str())) {
            (Value::Null, _) => json!("live"),
            (_, Value::Null) => json!("other"),
            (_, kind) => kind,
        },
        _ => Value::Null,
    };
    let state = string(note, "state");
    put("text", text, told(&note["text"]));
    put("transcript", made, note["transcript"].clone());
    put("shown", if swift["refined"].is_null() { swift["text"].clone() } else { swift["refined"].clone() }, told(&or_words(note)));
    put("refined", swift["refined"].clone(), told(&note["refined"]));
    let trimmed = shown(note).as_str().filter(|_| note["is_insertable"] == true).map(swift_trim);
    put("insertable", swift["insertable"].clone(), told(&json!(trimmed)));
    put("failed", swift["failed"].clone(), yes(state == "failed" || state == "no_text" && note["kind"] != "text"));
    put("silent", yes(is_silent), yes(["no_speech", "skipped"].contains(&state)));
    put("unreadable", swift["unreadable"].clone(), yes(state == "unreadable"));
    // A canceled recording has no row.
    put("canceled", swift["canceled"].clone(), yes(row.is_null()));
    let first = list(note, "pictures").first().filter(|_| ["audio", "image"].contains(&string(note, "kind")));
    put("screenshot", swift["screenshot"].clone(), json!(first));
    put("pictures", list(swift, "pictures").iter().filter(|name| **name != note["file"]).cloned().collect(), json!(beside(note)));
    (before.into(), after.into())
}

fn phone_note(swift: &Value, note: &Value, row: &Value) -> (Value, Value) {
    let more = &note["more"];
    // How a long text is cut for drawing (`pieces`) is Swift's.
    let same = ["text", "refined", "typed", "locked", "place", "added", "microphone", "origin", "needs_run", "variants"];
    let mut before = only(swift, &same);
    let or_empty = |text: &Value| if text.is_null() { json!("") } else { text.clone() };
    before.insert("source".into(), if swift["source"].is_null() { swift["text"].clone() } else { swift["source"].clone() });
    // The line made of the share source is Swift's.
    before.insert("share".into(), if swift["share"].is_null() { Value::Null } else { only(&swift["share"], &["app", "url", "file", "title", "date", "basis", "shared"]).into() });
    // `windows` is asked by nobody. The engine and its date are in the variant.
    let speakers = |of: &Value| match of {
        Value::Null => Value::Null,
        _ => {
            let voices: Vec<Value> = list(of, "voices").iter().map(|voice| only(voice, &["voice", "card", "score"]).into()).collect();
            json!({"speakers":of["speakers"], "turns":of["turns"], "voices":voices})
        }
    };
    before.insert("speakers".into(), speakers(&swift["speakers"]));
    before.insert("several".into(), yes(swift["speakers"]["several"] == true));
    before.insert("scan".into(), swift["scan"].clone());

    let variants: Vec<Value> = list(more, "variants").iter().map(|variant| {
        let is_split = variant["kind"] == "speakers";
        let kind = if is_split { json!(format!("speakers {}", more["speakers"]["speakers"])) } else { variant["kind"].clone() };
        // As `SpeakerTurns.render` puts it together.
        let text = if is_split { json!(list(&more["speakers"], "turns").iter().map(|turn| format!("{{speaker:{}}}: {}", turn["speaker"], string(turn, "text"))).collect::<Vec<_>>().join("\n\n")) } else { variant["text"].clone() };
        filled(json!({"id":variant["id"], "kind":kind, "text":told(&text), "provider":variant["provider"], "model":variant["model"],
                      "date":variant["date"], "current":yes(variant["is_current"] == true)}))
    }).collect();
    let source = if note["text"].is_null() { &note["live"] } else { &note["text"] };
    let place = more["place"]["latitude"].as_f64().zip(more["place"]["longitude"].as_f64());
    let share = &more["share"];
    let after = json!({
        "text":told(&or_empty(shown(note))), "source":told(&or_empty(source)),
        "refined":if note["refined"] == "" { Value::Null } else { told(&note["refined"]) },
        "typed":told(&note["typed"]), "locked":yes(note["state"] == "unreadable"),
        "place":place.map(|(latitude, longitude)| format!("{latitude:.4}, {longitude:.4}")), "added":more["added_at"], "microphone":more["microphone"],
        "origin":note["origin"], "needs_run":row["needs_run"], "variants":variants,
        "share":if share.is_null() { Value::Null } else { filled(json!({"app":share["app"], "url":share["url"], "file":share["file_name"], "title":share["title"],
                                                                        "date":share["date"], "basis":share["date_basis"], "shared":share["shared_at"]})) },
        "speakers":speakers(&more["speakers"]), "several":yes(list(more, "variants").iter().any(|variant| variant["kind"] == "speakers")),
        "scan":told(if more["ocr_text"].is_null() { &more["document_text"] } else { &more["ocr_text"] }),
    });
    (before.into(), after)
}

fn phone_kind(row: &Value) -> &'static str {
    match string(row, "kind") {
        "audio" => "voice",
        "image" => "photo",
        "pdf" => "scan",
        _ if row["chat"] == true => "chat",
        _ => "text",
    }
}

fn studio_row(swift: &Value, note: &Value, row: &Value) -> (Value, Value) {
    if swift["canceled"] == true || row.is_null() {
        return (json!({"canceled":swift["canceled"]}), json!({"canceled":yes(row.is_null())}));
    }
    let is_audio = row["kind"] == "audio";
    let transcript = note["transcript"].as_str();
    let mut swift = swift.clone();
    // Studio asks this only of a recording that it has just made.
    if !is_audio {
        swift["has_run"] = Value::Null;
    }
    let kind = match string(row, "kind") { "audio" => "voice", kind @ ("pdf" | "image") => kind, _ => "text" };
    let label = transcript.filter(|_| is_audio && note["is_insertable"] == true).and_then(|made| match made {
        "live" => Some("живой текст"),
        "local" => Some("локальная"),
        "cloud" => Some("облачная"),
        _ => None,
    });
    (swift, json!({
        "id":row["id"], "preview":row["preview"], "head":if row["head"] == 0 { Value::Null } else { row["head"].clone() }, "kind":kind,
        // Without a sidecar Swift names the one it would write.
        "content":row["kind"], "minutes":row["minutes"], "sidecar":row["sidecar"].as_str().unwrap_or("meta"), "transcript":label,
        // A verdict of silence is an answer of a file run too.
        "has_run":yes(is_audio && (["local", "cloud"].map(Some).contains(&transcript) || note["state"] == "no_speech")),
    }))
}

fn phone_row(swift: &Value, row: &Value, path: &Path) -> (Value, Value) {
    if row.is_null() {
        return (json!({"is_there":true}), json!({"is_there":false}));
    }
    let words = view::read(path, &NoteFile::of(path.to_path_buf()), Wanted { folded: true, trashed_at: false }).face.unwrap().folded;
    let mut swift = swift.clone();
    // Swift joins what is missing as well, and texts as stored.
    let parts = |words: &str| words.split('\0').map(swift_trim).filter(|part| !part.is_empty()).collect::<Vec<_>>().join("\0");
    if let Some(words) = swift["haystack"].as_str().map(parts) {
        swift["haystack"] = words.into();
    }
    let words = words.map(|words| parts(&words));
    (swift, json!({"preview":row["preview"], "duration":row["duration"], "kind":phone_kind(row), "needs_run":row["needs_run"], "haystack":told(&json!(words))}))
}

/// By file: the order of the days is made when the list is drawn.
fn trash(swift: &Value, world: &World) -> (Value, Value) {
    let fields = |file: &str, note: Value| -> Vec<(String, Value)> {
        note.as_object().unwrap().iter().filter(|(key, _)| *key != "file").map(|(key, value)| (format!("{file} {key}"), value.clone())).collect()
    };
    let before = swift.as_array().unwrap().iter().flat_map(|note| fields(string(note, "file"), note.clone())).collect::<Map<_, _>>();
    let after = world.rows.iter().flat_map(|row| fields(&format!("Trash/{}", string(row, "file")), json!({
        "deleted":row["trashed_at"], "date":row["date"], "duration":row["duration"], "preview":row["preview"], "kind":phone_kind(row), "needs_run":row["needs_run"],
    }))).collect::<Map<_, _>>();
    (before.into(), after.into())
}

// The tabs of an open note in Studio.

fn open_note_of_swift(swift: &Value) -> Value {
    let mut swift = swift.clone();
    // Swift had these two untrimmed.
    for key in ["document", "ocr"] {
        if let Some(text) = swift[key].as_str().map(swift_trim).map(String::from) {
            swift[key] = text.into();
        }
    }
    swift
}

struct Tab<'a> {
    id: String,
    text: Option<&'a str>,
}

/// As `StudioNoteContent` makes them, from what the operation answers.
fn open_note(note: &Value, folder: &str) -> Value {
    let (more, name) = (&note["more"], string(note, "file"));
    let is_audio = note["kind"] == "audio";
    let end = Path::new(name).extension().unwrap_or_default().to_string_lossy().to_lowercase();
    let is_visual = ["image", "pdf"].contains(&string(note, "kind")) || ["docx", "doc"].contains(&end.as_str());
    let source = |name: &str| format!("source:{folder}/{name}");
    // A document's own file is no picture that a citation could show.
    let pictures: Vec<&str> = if ["audio", "image"].contains(&string(note, "kind")) { list(note, "pictures").iter().filter_map(Value::as_str).take(1).collect() } else { Vec::new() };
    let mut tabs = vec![Tab { id: "body".into(), text: None }];
    tabs.extend(is_visual.then(|| Tab { id: source(name), text: None }));
    tabs.extend(pictures.iter().filter(|picture| **picture != name).map(|picture| Tab { id: source(picture), text: None }));
    for (key, id) in [("document_text", "document"), ("ocr_text", "ocr")] {
        tabs.extend(more[key].as_str().map(|text| Tab { id: id.into(), text: Some(text) }));
    }
    let mut current = None;
    let mut labels = Vec::new();
    for variant in list(more, "variants") {
        let text = variant["text"].as_str();
        if !is_audio && tabs.iter().any(|tab| tab.text.is_some() && tab.text == text) {
            continue;
        }
        let id = format!("transcript:{}", string(variant, "id"));
        if variant["is_current"] == true {
            current = Some(id.clone());
        }
        if variant["kind"] == "speakers" {
            labels = list(&more["speakers"], "turns").iter().map(|turn| {
                let voice = list(&more["speakers"], "voices").iter().find(|voice| voice["voice"] == turn["speaker"]);
                voice.and_then(|voice| voice["card"].as_str()).map_or_else(|| format!("Говорящий {}", turn["speaker"]), |card| format!("[{card}]"))
            }).collect();
        }
        tabs.push(Tab { id, text });
    }
    if is_visual {
        let body = tabs.remove(0);
        tabs.push(body);
    }
    let words = or_words(note);
    let body = swift_trim(words.as_str().unwrap());
    let shows_body = |tab: &&Tab| !body.is_empty() && tab.text == Some(body);
    let twin = tabs.iter().find(|tab| Some(&tab.id) == current.as_ref() && shows_body(tab)).or_else(|| tabs.iter().find(shows_body)).map(|tab| tab.id.clone());
    let initial = if is_visual { source(name) } else { twin.clone().unwrap_or("body".into()) };
    json!({
        "tabs":tabs.iter().map(|tab| &tab.id).collect::<Vec<_>>(), "initial":initial, "twin":twin, "current":current,
        "document":told(&more["document_text"]), "ocr":told(&more["ocr_text"]), "speakers":if labels.is_empty() { Value::Null } else { json!(labels) },
        "pictures":if pictures.is_empty() { Value::Null } else { pictures.iter().map(|picture| json!(format!("{folder}/{picture}"))).collect() },
    })
}

// Drafts from the phone.

/// The text of a draft that says this, or null when it is none. The mark at the start of a file is no part of its text.
fn normalized(text: &str) -> Value {
    const NOW: i64 = 1_796_119_200_000;
    let meta = json!({"recordingId":"7B000000-0000-4000-8000-000000000001", "createdAt":"2026-12-01T10:00:00Z", "origin":{"channel":"phone-relay", "kind":"task-draft"}});
    let file = |name: &str, text: &str| json!({"path":format!("Recordings/{name}"), "text":text, "created":NOW, "modified":NOW});
    let place = Place::new(&[file("a.md", &format!("\u{FEFF}{text}")), file("a.meta.json", &meta.to_string())]);
    place.ask("phone_drafts", json!({"now":NOW, "files":["a.md"]}))["drafts"][0]["text"].clone()
}

fn drafts(function: &str, input: &Value, swift: &Value, worlds: &mut Worlds) -> (Value, Value) {
    let files: Vec<String> = worlds.files("drafts").iter().map(|file| split(string(file, "path")).1.to_string()).filter(|name| !name.ends_with(".json")).collect();
    let is_named = function == "item";
    let place = &worlds.of("drafts").place;
    let told = place.ask("phone_drafts", json!({"now":input["now"], "files":is_named.then_some(files)}));
    let mut found: Vec<Value> = list(&told, "drafts").iter().map(|draft| {
        filled(json!({"file":format!("Recordings/{}", string(draft, "file")), "recording":draft["recording"], "created":draft["created_at"], "text":self::told(&draft["text"]), "client":draft["client"]}))
    }).collect();
    // Swift was asked for one after the other.
    if is_named {
        found.sort_by_key(|draft| string(draft, "file").to_string());
    }
    (swift.clone(), found.into())
}

// Notes whose media is lost.

fn duration(seconds: &Value) -> Value {
    let meta = json!({"transcription":{"transcript":"Паром", "audioDurationSec":seconds}}).to_string();
    let place = Place::new(&[json!({"path":"Recordings/Wimm_2026-12-01_10-00-00_6F000001.meta.json", "text":meta, "created":1, "modified":1})]);
    let told = place.ask("lost_media", json!({}));
    json!(string(&told, "text").lines().find(|line| line.starts_with("Wimm_")).and_then(|line| line.split(" · ").nth(1)))
}

fn lost(function: &str, input: &Value, swift: &Value, worlds: &mut Worlds) -> (Value, Value) {
    let name = string(input, "world");
    if function == "late" {
        let place = Place::new(worlds.files(name));
        let (created, refused) = lost_media::run_after(&place.store, || list(input, "late").iter().for_each(|file| place.put(file)));
        return (swift.clone(), json!({"created":created, "refused":refused}));
    }
    let given: HashSet<String> = worlds.files(name).iter().map(|file| string(file, "path").to_string()).collect();
    let (before, after, saved) = worlds.lost(name);
    match function {
        "applied" => {
            let files = |list: &Value| list.as_array().unwrap().iter().map(|file| (string(file, "path").to_string(), file.clone())).collect::<Map<_, _>>();
            let mut new = Map::new();
            for entry in fs::read_dir(after.store.recordings_dir()).unwrap().flatten() {
                let path = format!("Recordings/{}", entry.file_name().to_string_lossy());
                if !given.contains(&path) {
                    let (meta, text) = (entry.metadata().unwrap(), fs::read_to_string(entry.path()).unwrap());
                    let ms = |seconds: i64, nanoseconds: i64| seconds * 1000 + nanoseconds / 1_000_000;
                    let (created, modified) = (ms(meta.st_birthtime(), meta.st_birthtime_nsec()), ms(meta.st_mtime(), meta.st_mtime_nsec()));
                    new.insert(path.clone(), json!({"path":path, "text":text, "created":created, "modified":modified}));
                }
            }
            (files(swift).into(), new.into())
        }
        "command" => {
            let is_saved = input["arguments"] == "--apply";
            let (place, answer) = if is_saved { (after, saved.clone()) } else { (before, before.ask("lost_media", json!({}))) };
            let clean = |key: &str| string(&answer, key).replace(place.base.to_str().unwrap(), "<library>");
            // The first line of the report ends with the moment it was made.
            let report = clean("report");
            let (title, rest) = report.split_once('\n').unwrap();
            let report = format!("{} <now>\n{rest}", title.rsplit_once(' ').unwrap().0);
            // The last line and the exit code are the command's.
            let out = clean("text") + "\nReport: <report>\n";
            let told = |out: &str, report: &str, status: Value| {
                let lines = |key: &str, text: &str| text.lines().enumerate().map(|(index, line)| (format!("{key} {index}"), json!(line))).collect::<Vec<_>>();
                lines("out", out).into_iter().chain(lines("report", report)).chain([("status".into(), status)]).collect::<Map<_, _>>().into()
            };
            assert_eq!([out.ends_with('\n'), report.ends_with('\n')], [string(swift, "out").ends_with('\n'), string(swift, "report").ends_with('\n')]);
            (told(string(swift, "out"), string(swift, "report"), swift["status"].clone()), told(&out, &report, json!(i32::from(!list(&answer, "taken").is_empty()))))
        }
        "scan" => {
            let told = if input["after"].is_null() { before } else { after }.ask("lost_media", json!({}));
            (scan_of_swift(swift), scan(&told))
        }
        _ => panic!("unknown function {function}"),
    }
}

/// What the report has. The texts themselves are in the `applied` rows; seconds are whole in it.
fn scan_of_swift(swift: &Value) -> Value {
    let found: Vec<Value> = list(swift, "candidates").iter().map(|one| {
        let seconds = one["duration"].as_f64().map(|seconds| format!("{}s", seconds.round()));
        json!([one["base"], seconds.unwrap_or("-".into()), one["words"].to_string(), one["links"].as_i64().unwrap_or(0).to_string(), one["header"]])
    }).collect();
    let mut skipped: BTreeMap<&str, Vec<String>> = BTreeMap::new();
    for one in list(swift, "skipped") {
        skipped.entry(string(one, "reason")).or_default().push(format!("{} ({} words)", string(one, "base"), one["words"]));
    }
    counted(json!({"sidecars":swift["sidecars"].to_string(), "errors":swift["errors"], "skipped":skipped}), found)
}

/// With a field for each of the candidates, by its place.
fn counted(mut told: Value, found: Vec<Value>) -> Value {
    for (index, line) in found.into_iter().enumerate() {
        told[format!("candidate {index}")] = line;
    }
    told
}

fn scan(told: &Value) -> Value {
    let (text, report) = (string(told, "text"), string(told, "report"));
    let found: Vec<Vec<&str>> = text.lines().skip(3).take_while(|line| !line.starts_with("Candidates: ")).map(|line| line.split('\t').collect()).collect();
    assert_eq!(found.iter().map(|line| line[0]).collect::<Vec<_>>(), list(told, "candidates").iter().map(|base| base.as_str().unwrap()).collect::<Vec<_>>());
    let (mut skipped, mut errors): (BTreeMap<&str, Vec<&str>>, Vec<&str>) = Default::default();
    for section in report.split("\n## ").skip(2) {
        let (title, lines) = section.split_once('\n').unwrap();
        let lines: Vec<&str> = lines.lines().filter_map(|line| line.strip_prefix("- ")).collect();
        match title.strip_prefix("Not converted: ") {
            Some(reason) if !lines.is_empty() => drop(skipped.insert(reason.split_once(" (").unwrap().0, lines)),
            None if title.starts_with("Unreadable") => errors = lines,
            _ => {}
        }
    }
    let sidecars = text.lines().nth(1).unwrap().trim_start_matches("Sidecars scanned: ").split(';').next();
    counted(json!({"sidecars":sidecars, "errors":errors, "skipped":skipped}), found.into_iter().map(|line| json!(line)).collect())
}
