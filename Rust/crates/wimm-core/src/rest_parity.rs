//! What Swift answered to the same questions, recorded once in `tests/swift_rest_*.json`, is demanded of the operations of
//! `agents_ops`, `document_ops`, `money_ops` and `journals_ops`.
//!
//! Each file is a list of rows `{name, function, input, answer}`. A row `world` holds an invented library, and the rows that
//! name it were read from it. A row `… recorded` says how many rows its test wrote: a recording that was skipped, broke off or
//! is missing fails here, and does not pass as one without differences. An operation answers in a form of its own, so both
//! answers are brought to one form first; what is left out on the way is said there. A difference is allowed only when
//! `tests/rest_differences.json` names the row, gives the reason and holds this answer: `{file, name, reason, rust}`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::env;
use std::fs::{self, File, FileTimes};
use std::os::macos::fs::FileTimesExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use chrono::{DateTime, Datelike, Local, NaiveDate, TimeDelta};
use serde_json::{json, Map, Value};
use tempfile::TempDir;

use crate::document_blocks::{sha256, Document};
use crate::library::StudioLibrary;
use crate::prepare::base64;
use crate::prices::{self, Table, Usage};
use crate::recall::SearchSnapshot;
use crate::session_store::from_base64;
use crate::{agents_ops, document_ops, journals_ops, money_ops, retranscription, Store};

/// The zone that a child process compares, because the zone is the process's.
const ZONE: &str = "WIMM_REST_ZONE";
/// A folder for the rows that differ, in the form of the list: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_REST_OUT";
/// Recorded, but no operation gives it out, and what holds it is private to its module.
const NOT_ASKED: [&str; 6] = ["queue_latest", "reactions", "comparable", "price", "evening_set", "evening_links"];

#[test]
fn agents_match_swift() {
    check("agents_match_swift", "swift_rest_agents.json", &["notes", "inbox", "queue"]);
}

#[test]
fn document_matches_swift() {
    check("document_matches_swift", "swift_rest_document.json", &["blocks", "writes", "comments", "places", "changes"]);
}

#[test]
fn money_matches_swift() {
    check("money_matches_swift", "swift_rest_money.json", &["prices", "commands", "turns", "transcripts", "replies"]);
}

#[test]
fn journals_match_swift() {
    let labels = ["sessions", "evening days", "evening texts", "evening digests", "evening notes", "catch up"];
    check("journals_match_swift", "swift_rest_journals.json", &labels);
}

// The comparison.

fn recorded(file: &str) -> Vec<Value> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join(file);
    let text = fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{file}: {error}"))
}

/// What is wrong with the recording itself. `labels` are the tests that write into the file.
fn gaps(rows: &[Value], labels: &[&str]) -> Vec<String> {
    let mut gaps = Vec::new();
    for label in labels {
        let start = format!("{label} ");
        let own = rows.iter().filter(|row| row["function"] != "recorded" && string(row, "name").starts_with(&start)).count();
        match rows.iter().find(|row| row["name"] == format!("{label} recorded")) {
            None => gaps.push(format!("{label}: not recorded")),
            Some(told) if own == 0 || told["answer"] != own => gaps.push(format!("{label}: {own} rows, recorded were {}", told["answer"])),
            Some(_) => {}
        }
    }
    gaps
}

fn check(test: &str, file: &str, labels: &[&str]) {
    let rows = recorded(file);
    let worlds: HashMap<&str, &Value> = rows.iter().filter(|row| row["function"] == "world").map(|row| (string(row, "name"), &row["input"])).collect();
    let zone = |row: &Value| -> Option<String> {
        let input = &row["input"];
        let place = input["world"].as_str().map_or(input, |world| worlds.get(world).unwrap_or_else(|| panic!("no world {world}")));
        place["zone"].as_str().map(str::to_string)
    };
    let here = env::var(ZONE).ok();
    let mut problems = Vec::new();
    if here.is_none() {
        problems.extend(gaps(&rows, labels));
        let zones: HashSet<String> = rows.iter().filter_map(zone).collect();
        problems.extend(zones.iter().filter_map(|zone| in_zone(test, zone)));
    }
    let known = recorded("rest_differences.json");
    let mut known: HashMap<&str, &Value> = known.iter().filter(|row| row["file"] == file).map(|row| (string(row, "name"), row)).collect();
    let (mut different, mut opened, mut compared, mut unasked) = (Vec::new(), HashMap::new(), 0, 0);
    for row in &rows {
        let (name, function) = (string(row, "name"), string(row, "function"));
        let listed = known.remove(name);
        if ["world", "recorded"].contains(&function) || zone(row) != here {
            continue;
        }
        if NOT_ASKED.contains(&function) {
            unasked += 1;
            continue;
        }
        compared += 1;
        let (swift, rust) = both(row, &worlds, &mut opened);
        let is_same = same(&swift, &rust);
        match listed {
            None if is_same => {}
            None => {
                problems.push(format!("{name}\n  input: {}\n{}", clipped(&row["input"].to_string()), apart(&swift, &rust)));
                different.push(json!({"file":file, "name":name, "reason":"", "rust":rust}));
            }
            Some(_) if is_same => problems.push(format!("{name}: listed, but there is no difference")),
            Some(row) if row["reason"].as_str().is_none_or(str::is_empty) => problems.push(format!("{name}: listed without a reason")),
            Some(row) if !same(&row["rust"], &rust) => problems.push(format!("{name}: not the listed answer\n{}", apart(&row["rust"], &rust))),
            Some(_) => {}
        }
    }
    if here.is_none() {
        problems.extend(known.keys().map(|name| format!("{name}: listed, but there is no such row")));
    }
    let part = here.as_deref().unwrap_or("any zone");
    println!("{file}, {part}: {compared} rows compared, {unasked} without an operation, {} differ", different.len());
    if let (Ok(folder), false) = (env::var(OUT), different.is_empty()) {
        fs::write(Path::new(&folder).join(format!("{test} {}.json", part.replace('/', "-"))), serde_json::to_string_pretty(&different).unwrap()).unwrap();
    }
    let shown: Vec<&str> = problems.iter().take(40).map(String::as_str).collect();
    assert!(problems.is_empty(), "{} problems in {file}\n\n{}", problems.len(), shown.join("\n\n"));
}

/// What failed there, if anything.
fn in_zone(test: &str, zone: &str) -> Option<String> {
    let name = format!("{}::{test}", module_path!().split_once("::").unwrap().1);
    let run = Command::new(env::current_exe().unwrap()).args([&name, "--exact", "--nocapture"]).env("TZ", zone).env(ZONE, zone).output().unwrap();
    let said = String::from_utf8_lossy(&run.stdout);
    said.lines().filter(|line| line.contains("rows compared")).for_each(|line| println!("{line}"));
    // No test of that name is a success too.
    (!run.status.success() || !said.contains("1 passed")).then(|| format!("{zone}: {}\n{}", run.status, String::from_utf8_lossy(&run.stderr)))
}

/// Numbers are the same up to what a sum in another order leaves: Swift writes `2` where a `2.0` stands here.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => {
            let (x, y) = (x.as_f64().unwrap(), y.as_f64().unwrap());
            (x - y).abs() <= 1e-9 * x.abs().max(1.0).min(1e3)
        }
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(x, y)| same(x, y)),
        (Value::Object(x), Value::Object(y)) => x.len() == y.len() && x.iter().all(|(key, x)| y.get(key).is_some_and(|y| same(x, y))),
        _ => a == b,
    }
}

fn clipped(text: &str) -> String {
    let start: String = text.chars().take(400).collect();
    if start.len() < text.len() { start + "…" } else { start }
}

/// Both answers from shortly before the place where they part.
fn apart(swift: &Value, rust: &Value) -> String {
    let (swift, rust) = (swift.to_string(), rust.to_string());
    let same = swift.chars().zip(rust.chars()).take_while(|(a, b)| a == b).count();
    let part = |text: &str| clipped(&text.chars().skip(same.saturating_sub(60)).collect::<String>());
    format!("  swift, from character {}: {}\n  rust: {}", same.saturating_sub(60), part(&swift), part(&rust))
}

// Reading a row.

fn string<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key].as_str().unwrap_or_else(|| panic!("no text {key} in {}", clipped(&value.to_string())))
}

fn number(value: &Value, key: &str) -> i64 {
    value[key].as_i64().unwrap_or_else(|| panic!("no number {key} in {}", clipped(&value.to_string())))
}

fn is(value: &Value, key: &str) -> bool {
    value[key].as_bool().unwrap_or_else(|| panic!("no yes or no {key} in {}", clipped(&value.to_string())))
}

fn list<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value[key].as_array().unwrap_or_else(|| panic!("no list {key} in {}", clipped(&value.to_string())))
}

fn local(ms: i64) -> DateTime<Local> {
    DateTime::from_timestamp_millis(ms).unwrap().with_timezone(&Local)
}

/// These fields and no others; one that is missing is null.
fn only(value: &Value, keys: &[&str]) -> Value {
    if value.is_null() { Value::Null } else { Value::Object(keys.iter().map(|key| (key.to_string(), value[*key].clone())).collect()) }
}

/// Without what is null or an empty list: some answers leave it out.
fn bare(value: &Value) -> Value {
    match value {
        Value::Object(fields) => fields.iter().map(|(key, value)| (key.clone(), bare(value))).filter(|(_, value)| !value.is_null() && *value != json!([])).collect::<Map<_, _>>().into(),
        Value::Array(items) => items.iter().map(bare).collect(),
        _ => value.clone(),
    }
}

fn replaced(value: &Value, change: &impl Fn(&str) -> String) -> Value {
    match value {
        Value::String(text) => change(text).into(),
        Value::Array(items) => items.iter().map(|item| replaced(item, change)).collect(),
        Value::Object(fields) => Value::Object(fields.iter().map(|(key, value)| (change(key), replaced(value, change))).collect()),
        _ => value.clone(),
    }
}

/// A file in JSON is compared by what it says: spaces and the order of fields are no difference.
fn parsed(text: Option<String>) -> Value {
    text.map_or(Value::Null, |text| serde_json::from_str(&text).unwrap_or(Value::String(text)))
}

// An invented library.

struct Place {
    _dir: TempDir,
    base: PathBuf,
    store: Store,
}

impl Place {
    fn new(files: &[Value]) -> Place {
        let dir = TempDir::new().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let store = Store::at(&base);
        store.ensure_dirs().unwrap();
        for file in files {
            let path = base.join(string(file, "path"));
            let bytes = match file["base64"].as_str() {
                Some(data) => from_base64(data).unwrap(),
                None => string(file, "text").into(),
            };
            write(&path, &bytes);
            // Notes without a date in their names are dated by their files.
            let time = |key: &str| UNIX_EPOCH + Duration::from_millis(u64::try_from(number(file, key)).unwrap());
            let times = FileTimes::new().set_modified(time("modified")).set_created(time("created"));
            File::options().write(true).open(&path).unwrap().set_times(times).unwrap();
        }
        Place { _dir: dir, base, store }
    }

    fn text(&self, path: &str) -> Option<String> {
        fs::read(self.base.join(path)).ok().map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
    }

    /// The notes: each file's text, and what the sidecars say.
    fn notes(&self) -> Value {
        let names = fs::read_dir(self.store.recordings_dir()).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap());
        let shown = names.filter(|name| !name.starts_with('.')).map(|name| {
            let text = self.text(&format!("Recordings/{name}"));
            let value = if name.ends_with(".json") { serde_json::from_str(&text.unwrap()).unwrap_or(Value::Null) } else { json!(text) };
            (name, value)
        });
        Value::Object(shown.collect())
    }

    fn rootless(&self, value: &Value) -> Value {
        replaced(value, &|text| text.replace(self.base.to_str().unwrap(), "{root}"))
    }
}

fn write(path: &Path, bytes: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
}

struct World {
    place: Place,
    notes: Arc<SearchSnapshot>,
}

impl World {
    fn new(input: &Value) -> World {
        let place = Place::new(list(input, "files"));
        if let Some(prices) = input["prices"].as_str() {
            write(&prices::file(&place.store), prices.as_bytes());
        }
        let notes = StudioLibrary::new(place.store.clone()).snapshot("").unwrap_or_else(|_| panic!("the library cannot be read"));
        World { place, notes: Arc::new(notes) }
    }
}

// Asking.

fn fields(request: Value) -> Map<String, Value> {
    request.as_object().unwrap().clone()
}

/// A fault is an answer too: it is compared, and shown where Swift had another.
fn faulty(fault: impl std::fmt::Debug) -> Value {
    json!({"fault":format!("{fault:?}")})
}

fn agents(store: &Store, notes: Option<&Arc<SearchSnapshot>>, op: &str, request: Value) -> Value {
    agents_ops::answer(store, |_| notes.cloned(), op, fields(request)).unwrap_or_else(faulty)
}

fn document(op: &str, request: Value) -> Value {
    document_ops::answer(op, fields(request)).unwrap_or_else(faulty)
}

fn money(store: &Store, op: &str, request: Value) -> Value {
    money_ops::answer(store, op, fields(request)).unwrap_or_else(faulty)
}

fn journals(store: &Store, op: &str, request: Value, now: DateTime<Local>) -> Value {
    journals_ops::answer(store, op, fields(request), now).unwrap_or_else(faulty)
}

/// Swift's answer and the one of the operation, in one form.
fn both(row: &Value, worlds: &HashMap<&str, &Value>, opened: &mut HashMap<String, World>) -> (Value, Value) {
    let (function, input, swift) = (string(row, "function"), &row["input"], &row["answer"]);
    if let Some(name) = input["world"].as_str() {
        let world = opened.entry(name.to_string()).or_insert_with(|| World::new(worlds[name]));
        return of_library(function, input, swift, world);
    }
    let found = of_queue(function, input, swift).or_else(|| of_document(function, input, swift)).or_else(|| of_comments(function, input, swift));
    let found = found.or_else(|| of_inbox_of_studio(function, input, swift)).or_else(|| of_money(function, input, swift));
    found.or_else(|| of_sessions(function, input, swift)).or_else(|| of_evening(function, input, swift)).unwrap_or_else(|| panic!("unknown function {function}"))
}

fn of_library(function: &str, input: &Value, swift: &Value, world: &World) -> (Value, Value) {
    let World { place, notes } = world;
    let store = &place.store;
    match function {
        "note_resolve" => {
            let found = agents(store, None, function, json!({"reference":input["reference"]}));
            // Swift's refusal is the command's; the words differ from one to the other.
            let rust = if found["refused"].is_string() { Value::Null } else { place.rootless(&found) };
            (swift.clone(), rust)
        }
        "note_text" | "note_packet" => {
            let full = function == "note_packet" || is(input, "full");
            let found = agents(store, Some(notes), "note_text", json!({"private":false, "snapshot":1, "id":input["id"], "full":full}));
            let Some(text) = found["text"].as_str() else { return (swift.clone(), found) };
            // The ID stands beside the text. The packet's text had none.
            let text = if function == "note_text" { format!("id: {}\n{text}", string(&found, "id")) } else { text.into() };
            (swift.clone(), place.rootless(&json!(text)))
        }
        "agent_inbox" => (swift.clone(), inbox(input, swift, store)),
        "cost" => {
            let told = place.rootless(&money(store, "costs", asked_of_costs(list(input, "arguments"))));
            // A refusal is an exit code there and words here.
            let swift = if is(swift, "refused") { json!("refused") } else { json!(string(swift, "out").trim_end()) };
            let rust = told["text"].as_str().map_or_else(|| if told.get("refused").is_some() || told["fault"] == "Invalid" { json!("refused") } else { told.clone() }, |text| json!(text.trim_end()));
            (swift, rust)
        }
        "stats" => {
            let told = place.rootless(&money(store, function, json!({})));
            (json!(string(swift, "out").trim_end()), told["text"].as_str().map_or_else(|| told.clone(), |text| json!(text.trim_end())))
        }
        "catch_up_choose" | "catch_up_synced" | "catch_up_images" => {
            let is_images = function == "catch_up_images";
            if !is_images {
                let queue = place.base.join("AgentState/retranscription-queue.json");
                let _ = fs::remove_file(&queue);
                if let Some(text) = input["queue"].as_str() {
                    write(&queue, text.replace("{root}", place.base.to_str().unwrap()).as_bytes());
                }
            }
            let request = json!({"what":if is_images { "pictures" } else { "transcripts" }, "files":input["files"], "active":input["recording"]});
            let chosen = journals(store, "catch_up_choose", request, local(number(input, "now")));
            // Swift chooses nothing when the queue cannot be read; here the reason is told too.
            let mut files = if chosen["refused"].is_string() { Vec::new() } else { chosen["files"].as_array().unwrap_or_else(|| panic!("{chosen}")).clone() };
            if !is_images {
                files.sort_by_key(|name| name.as_str().map(str::to_string));
            }
            (swift.clone(), json!(files))
        }
        _ => panic!("unknown function {function}"),
    }
}

/// One look of an agent, with what its caller does: the cursor moves when the text is written out, or when there is none.
fn inbox(input: &Value, swift: &Value, store: &Store) -> Value {
    let file = store.base_dir().join("AgentState/inbox-cursors.json");
    let _ = fs::remove_file(&file);
    if let Some(text) = input["cursors"].as_str() {
        write(&file, text.as_bytes());
    }
    let told = agents(store, None, "agent_inbox", json!({"private":input["private"], "reader":input["reader"], "now":input["now"]}));
    let has_nothing = told["nothing"] == true;
    let mut rust = match told["fault"].as_str() {
        Some("PrivateMode") => json!({"outcome":"private", "text":null}),
        Some("Invalid") => json!({"outcome":"no_reader", "text":null}),
        Some(_) => return told,
        None if has_nothing => json!({"outcome":"nothing", "text":null}),
        None if is(input, "writes") => json!({"outcome":"reported", "count":told["total"], "text":told["text"]}),
        None => json!({"outcome":"output_failed", "text":null}),
    };
    if has_nothing || rust["outcome"] == "reported" {
        assert_eq!(agents(store, None, "agent_inbox_seen", json!({"reader":input["reader"], "cursor":told["cursor"]})), json!({}));
    }
    let held = parsed(fs::read_to_string(&file).ok());
    // Seconds since 2001.
    let cursor = |reader: &String| json!(held["readers"][reader]["readTo"].as_f64().map(|date| ((date + 978_307_200.0) * 1000.0).round() as i64));
    rust["cursors"] = swift["cursors"].as_object().unwrap().keys().map(|reader| (reader.clone(), cursor(reader))).collect::<Map<_, _>>().into();
    rust
}

fn of_queue(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    const FILE: &str = "AgentState/retranscription-queue.json";
    if !["queue_entries", "queue_enqueue", "queue_claim", "queue_finish"].contains(&function) {
        return None;
    }
    let place = Place::new(&[]);
    let store = &place.store;
    if let Some(text) = input["before"].as_str() {
        write(&place.base.join(FILE), text.as_bytes());
    }
    let ms = |date: &Value| date.as_str().map(|date| DateTime::parse_from_rfc3339(date).unwrap().timestamp_millis());
    // An entry as the file holds it, in the form of the operations.
    let told = |entry: &Value| match entry.is_null() {
        true => Value::Null,
        false => json!({
            "file":entry["file"], "note_id":entry["noteId"], "parent_file":entry["parentFile"], "attachment_id":entry["attachmentID"], "model":entry["model"],
            "reason":entry["reason"], "state":entry["state"], "requested_at":ms(&entry["requestedAt"]), "started_at":ms(&entry["startedAt"]),
            "finished_at":ms(&entry["finishedAt"]), "worker_pid":entry["workerPID"], "outcome":entry["outcome"],
        }),
    };
    let ok = &swift["ok"];
    let (mut before, answer) = match function {
        "queue_entries" => {
            let found = agents(store, None, function, json!({}));
            (ok.as_array().map(|entries| entries.iter().map(told).collect()), if found["refused"].is_string() { found } else { found["entries"].clone() })
        }
        "queue_enqueue" => {
            let entries = list(input, "entries");
            let wanted: Vec<Value> = entries.iter().map(|entry| json!({"file":entry["file"], "note_id":entry["noteId"], "model":entry["model"], "analyze":entry["analyze"], "reason":entry["reason"]})).collect();
            // Requests of one call have one date here, and there the date that each was made with.
            let now = entries.first().and_then(|entry| ms(&entry["requestedAt"])).unwrap_or(1_796_126_400_000);
            let found = agents(store, None, function, json!({"entries":wanted, "now":now}));
            let result = |result: &Value| if result["queued"] == true { json!({"queued":true}) } else { json!({"open":result["open"]}) };
            let before = |result: &Value| if result["queued"] == true { result.clone() } else { json!({"open":told(&result["open"])}) };
            (ok.as_array().map(|results| results.iter().map(before).collect()), found["results"].as_array().map_or(found.clone(), |results| results.iter().map(result).collect()))
        }
        "queue_claim" => {
            // The operation asks the system which processes live; the recording names them.
            let alive: Vec<i64> = list(input, "alive").iter().map(|pid| pid.as_i64().unwrap()).collect();
            let pid = i32::try_from(number(input, "pid")).unwrap();
            let claimed = retranscription::claim(store, pid, local(number(input, "now")), |pid| alive.contains(&pid.into()));
            (Some(told(ok)), claimed.map_or_else(|reason| json!({"refused":reason}), |entry| entry.map_or(Value::Null, |entry| entry.told())))
        }
        _ => {
            let found = agents(store, None, function, only(input, &["file", "requested_at", "state", "outcome", "now"]));
            // Swift does not tell whether the request was still there.
            (Some(Value::Null), if found["found"].is_boolean() { Value::Null } else { found })
        }
    };
    if swift["refused"] == "unreadable" {
        before = Some(json!("unreadable"));
    }
    let answer = if answer["refused"].as_str().is_some_and(|reason| reason.contains("cannot be read")) { json!("unreadable") } else { answer };
    Some((json!({"answer":before, "after":parsed(swift["after"].as_str().map(str::to_string))}), json!({"answer":answer, "after":parsed(place.text(FILE))})))
}

fn of_document(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    let place = || {
        let place = Place::new(&[]);
        let file = place.base.join("doc.md");
        (place, file)
    };
    Some(match function {
        "document_blocks" => (blocks_of_swift(swift), blocks(string(input, "text"))),
        "document_replace_block" | "doc_replace_block" => {
            let (place, file) = place();
            if let Some(text) = input["text"].as_str() {
                write(&file, text.as_bytes());
            }
            let request = json!({"file":file, "block":input["id"], "text":input["markdown"], "expected_sha256":input["expected_sha256"], "expected_block_sha256":input["expected_block_sha256"]});
            let told = document("document_replace_block", request);
            let rust = json!({"sha256":told["sha256"], "refused":told["refused"], "after":place.text("doc.md")});
            let (sha256, refused) = match (function, swift["status"].as_i64()) {
                ("document_replace_block", _) => (swift["ok"].clone(), if swift["refused"] == "error" { json!("io_error") } else { swift["refused"].clone() }),
                // The command tells it in its exit code.
                (_, Some(0)) => (serde_json::from_str::<Value>(string(swift, "out")).unwrap()["sha256"].clone(), Value::Null),
                (_, status) => (Value::Null, json!(match status { Some(3) => "changed_on_disk", Some(4) => "block_not_found", _ => "io_error" })),
            };
            (json!({"sha256":sha256, "refused":refused, "after":swift["after"]}), rust)
        }
        "document_save" => {
            let (_place, file) = place();
            match (input["disk"].as_str(), input["disk_base64"].as_str()) {
                (Some(text), _) => write(&file, text.as_bytes()),
                (_, Some(data)) => write(&file, &from_base64(data).unwrap()),
                _ => {}
            }
            let told = document(function, json!({"file":file, "text":input["text"], "expected_sha256":sha256(string(input, "expected"))}));
            let refused = if swift["refused"] == "error" { json!("io_error") } else { swift["refused"].clone() };
            let after = swift["after_base64"].as_str().map(str::to_string).or_else(|| swift["after"].as_str().map(|text| base64(text.as_bytes())));
            (json!({"refused":refused, "after":after}), json!({"refused":told["refused"], "after":fs::read(&file).ok().map(|bytes| base64(&bytes))}))
        }
        _ => return None,
    })
}

/// Hidden blocks are not drawn: what they would show is not asked. References are compared as pairs.
fn blocks_of_swift(swift: &Value) -> Value {
    let block = |block: &Value| {
        let mut block = block.clone();
        if block["kind"] == "hidden" {
            (block["display"], block["sources"]) = (Value::Null, Value::Null);
        }
        bare(&block)
    };
    json!({"sha256":swift["sha256"], "references":swift["references"], "blocks":list(swift, "blocks").iter().map(block).collect::<Vec<_>>()})
}

fn blocks(text: &str) -> Value {
    let view = document("document_blocks", json!({"document":{"text":text}}));
    let (shown, units) = (string(&view, "text"), string(&view, "text").encode_utf16().collect::<Vec<_>>());
    let document = Document::new(shown);
    let block = |block: &Value| {
        let (id, start, length) = (number(block, "id"), number(block, "start") as usize, number(block, "length") as usize);
        let section = document.section(id as usize).map(|(id, heading)| json!({"id":id, "heading":heading}));
        let sources: Vec<Value> = block["sources"].as_array().into_iter().flatten().map(|source| json!({"id":source[0], "target":source[1]})).collect();
        bare(&json!({
            "id":id, "kind":block["kind"], "level":block["level"], "anchor":block["anchor"], "markdown":String::from_utf16(&units[start..start + length]).unwrap(),
            "range":{"start":start, "length":length}, "display":block["shown"], "section":section, "sources":sources,
        }))
    };
    json!({"sha256":view["sha256"], "references":view["references"], "blocks":list(&view, "blocks").iter().map(block).collect::<Vec<_>>()})
}

fn of_comments(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    const THREADS: &str = "secretary/threads.jsonl";
    Some(match function {
        "comments_list" => {
            // The date that the recorder gave the file.
            let file = json!({"path":THREADS, "text":input["threads"], "created":1_796_126_400_000_i64, "modified":1_796_126_400_000_i64});
            let place = Place::new(&[file]);
            let found = document(function, json!({"file":place.base.join(THREADS), "doc":input["document"]}));
            let threads = found["threads"].as_array().map(|threads| threads.iter().map(|thread| {
                json!({"id":thread["root"]["id"], "status":thread["status"], "root":thread["root"], "replies":thread["replies"]})
            }).collect::<Vec<_>>());
            (swift.clone(), json!({"threads":threads, "skipped":found["skipped"], "modified":found["modified"]}))
        }
        "comments_location" => {
            let place = Place::new(&[]);
            for folder in list(input, "folders") {
                fs::create_dir_all(place.base.join(folder.as_str().unwrap())).unwrap();
            }
            let path = place.base.join(string(input, "document"));
            write(&path, b"x");
            // The recorder named its folder here in the form that it does not look for.
            let rootless = |path: &str| path.split_once("/wimm-rest-record-").and_then(|(_, rest)| rest.split_once('/')).map_or_else(|| path.to_string(), |(_, rest)| format!("{{root}}/{rest}"));
            (replaced(&only(swift, &["file", "doc"]), &rootless), place.rootless(&document("comments_file", json!({"document":path}))))
        }
        "comments_append" => {
            let place = Place::new(&[]);
            let (file, now) = (place.base.join(THREADS), number(input, "now"));
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            if let Some(text) = input["before"].as_str() {
                write(&file, text.as_bytes());
            }
            for record in list(input, "records") {
                let selector = &record["selector"];
                // The window writes the picture of a reaction, and its name as what is meant.
                let picture = record["reaction"].as_str().map(|_| "{emoji}");
                let new = bare(&json!({
                    "kind":record["kind"], "author":record["author"], "text":record["text"], "section":record["section"], "heading":record["heading"], "quote":selector["quote"],
                    "prefix":selector["prefix"], "suffix":selector["suffix"], "reaction":picture, "intent":record["reaction"], "reply_to":record["to"], "status":record["status"],
                }));
                let told = document(function, json!({"file":file, "doc":input["document"], "record":new, "now":now, "utc_offset":local(now).offset().local_minus_utc()}));
                assert!(told["record"].is_object(), "{told}");
            }
            // Swift's lines had their drawn names replaced; the picture is the window's own.
            let line = |line: &str| {
                let mut record: Value = serde_json::from_str(line).unwrap_or(json!(line));
                if record["intent"].is_string() && record["reaction"].is_string() {
                    record["reaction"] = json!("{emoji}");
                }
                if let Some((start, _)) = record["id"].as_str().and_then(|id| id.rsplit_once('-')).filter(|(start, drawn)| start.contains('-') && drawn.len() == 6) {
                    record["id"] = json!(format!("{start}-000000"));
                }
                record
            };
            let lines = |text: Option<&str>| json!(text.map(|text| text.split('\n').map(line).collect::<Vec<_>>()));
            (lines(swift["after"].as_str()), lines(place.text(THREADS).as_deref()))
        }
        "quote" => (swift.clone(), document("comments_anchor", only(input, &["text", "start", "length"]))["anchor"].clone()),
        "quote_resolve" => {
            let found = document("comments_ranges", json!({"text":input["text"], "anchors":[only(input, &["quote", "prefix", "suffix"])]}));
            let range = &found["ranges"][0];
            (swift.clone(), if range.is_array() { json!({"start":range[0], "length":range[1]}) } else { range.clone() })
        }
        "comments_place" | "comment_block" => {
            let is_one = function == "comment_block";
            let roots = if is_one { std::slice::from_ref(&input["thread"]) } else { list(input, "threads") };
            let threads: Vec<Value> = roots.iter().map(|root| json!({"root":root, "replies":[], "status":"open"})).collect();
            let found = document("comments_place", json!({"document":{"text":input["text"]}, "threads":threads}));
            let blocks = &found["blocks"];
            assert!(blocks.is_object(), "{found}");
            (swift.clone(), if is_one { blocks[string(&input["thread"], "id")].clone() } else { blocks.clone() })
        }
        _ => return None,
    })
}

/// What is new in the document, and what is asked about it.
fn of_inbox_of_studio(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    Some(match function {
        "document_changes" => {
            let mut found = document(function, json!({"document":{"text":input["text"]}, "earlier":{"text":input["baseline"]}}));
            for removal in found["removals"].as_array_mut().into_iter().flatten() {
                *removal = json!({"text":removal["text"], "near_block":removal["near"], "section":removal["section"], "id":removal["hash"]});
            }
            // Which headings stay open around a change follows from `under` in the blocks.
            (bare(&only(swift, &["changes", "removals"])), bare(&found))
        }
        "questions" => {
            let found = document("document_questions", json!({"document":{"text":input["text"]}, "queue":{"text":input["queue"]}}));
            let question = |question: &Value| {
                let mut question = question.clone();
                question["block"] = found["blocks"][number(&question, "number").to_string()].clone();
                question
            };
            (bare(swift), bare(&list(&found, "questions").iter().map(question).collect()))
        }
        "passes" => {
            let found = document("document_passes", json!({"journal":{"text":input["text"]}, "limit":input["limit"]}));
            (bare(swift), bare(&found["passes"]))
        }
        "backups" => {
            let place = Place::new(list(input, "files"));
            let found = document("document_copies", json!({"document":place.base.join(string(input, "document"))}));
            let copy = |copy: &Value| json!({"file":Path::new(string(copy, "file")).file_name().unwrap().to_str(), "date":copy["date"]});
            (swift.clone(), list(&found, "copies").iter().map(copy).collect())
        }
        _ => return None,
    })
}

// Money and transcripts.

/// The command's own reading of its arguments: `--name value` or `--name=value`.
fn asked_of_costs(arguments: &[Value]) -> Value {
    // Every recorded call names its last day, so only a bound on it hangs on the present one.
    let mut asked = json!({"days":30, "group_by":"operation", "limit":20, "now":1_798_113_600_000_i64});
    let mut words = arguments.iter().map(|word| word.as_str().unwrap());
    while let Some(word) = words.next() {
        let (name, value) = word.split_once('=').unwrap_or_else(|| (word, words.next().unwrap()));
        let name = name.trim_start_matches('-').replace('-', "_");
        asked[&name] = if ["days", "limit"].contains(&name.as_str()) { json!(value.parse::<i64>().unwrap()) } else { json!(value) };
    }
    asked
}

fn counts(usage: Option<Usage>) -> Value {
    let count = |Usage { input, output, total, cached, audio, thoughts }| json!({"input":input, "output":output, "total":total, "cached":cached, "audio":audio, "thoughts":thoughts});
    usage.map_or(Value::Null, count)
}

fn of_money(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    let place = Place::new(&[]);
    let store = &place.store;
    if let Some(text) = input["prices"].as_str() {
        write(&prices::file(store), text.as_bytes());
    }
    Some(match function {
        "price_of" => {
            let told = money(store, function, json!({"model":input["model"], "usage":input["usage"]}));
            let mut parts = if told["unknown"] == "no_price" { Value::Null } else { told["parts"].clone() };
            if parts.is_object() {
                parts["total"] = told["usd"].clone();
            }
            (swift.clone(), parts)
        }
        "thoughts" => {
            let usage: Usage = serde_json::from_value(input["usage"].clone()).unwrap();
            let (billed, is_estimated) = usage.reasoning();
            let swift = json!({"billed":swift["billed"].as_i64().unwrap_or(0), "estimated":swift["estimated"], "attributes":swift["attributes"]});
            (swift, json!({"billed":billed, "estimated":is_estimated, "attributes":usage.attributes()}))
        }
        "usage_of_log" => {
            let attributes: HashMap<String, String> = serde_json::from_value(input["attributes"].clone()).unwrap();
            (swift.clone(), counts(Usage::of_attributes(&attributes)))
        }
        // One that cannot be read is none there and an error here; the operation says which it is.
        "price_file" => (only(swift, &["version", "models"]), Table::read(store).ok().flatten().map_or(Value::Null, |table| json!({"version":table.version, "models":table.len()}))),
        "speaker_turns" => {
            let told = money(store, function, input.clone());
            let voices: HashSet<&str> = list(input, "spans").iter().map(|span| string(span, "speaker")).collect();
            // One voice alone has no turns: there its caller knew that.
            (if voices.len() > 1 { swift["turns"].clone() } else { json!([]) }, told["turns"].clone())
        }
        "transcript_prompt" => (swift.clone(), money(store, "transcript_request", json!({"private":false, "extension":"m4a", "bytes":1, "inline_limit":1}))["prompt"].clone()),
        "transcript" => transcript(input, swift, store),
        "transcript_usage" => {
            let told = money(store, "transcript_reply", json!({"body":input["reply"]}));
            let attributes: HashMap<String, String> = serde_json::from_value(told["usage"].clone()).unwrap_or_default();
            // Counters that are all missing are no usage; the log writes neither.
            let is_empty = swift.as_object().is_none_or(|counts| counts.values().all(Value::is_null));
            (if is_empty { Value::Null } else { swift.clone() }, counts(Usage::of_attributes(&attributes)))
        }
        "transcript_split" => {
            let body = json!({"candidates":[{"content":{"parts":[{"text":input["text"]}]}}]}).to_string();
            let told = money(store, "transcript_reply", json!({"body":body}));
            let rust = json!({"is_no_speech":told["is_silence"] == true, "text":told["text"].as_str().unwrap_or_default(), "agent":told["agent_recommendation"], "reason":told["agent_reason"]});
            (swift.clone(), rust)
        }
        _ => return None,
    })
}

/// The body that asks Gemini, and what its reply means. The addresses, the key and the upload stay with Swift.
fn transcript(input: &Value, swift: &Value, store: &Store) -> (Value, Value) {
    let size = number(input, "audio_bytes");
    let limit = input["limit_mb"].as_str().map_or(10, |limit| limit.parse::<i64>().unwrap()) * 1024 * 1024;
    let mut request = json!({"private":false, "extension":input["mime_extension"], "bytes":size, "inline_limit":limit});
    let mut told = money(store, "transcript_request", request.clone());
    let is_uploaded = told["upload"] == true;
    if is_uploaded {
        // As the recorder's Google named it.
        request["uploaded"] = json!({"uri":"https://generativelanguage.googleapis.com/v1beta/files/one", "mime":"audio/mp4"});
        told = money(store, "transcript_request", request);
    }
    let pieces: Vec<&str> = list(&told, "body").iter().map(|piece| piece.as_str().unwrap()).collect();
    let mut body: Value = serde_json::from_str(&pieces.join(if size > 0 { "{audio}" } else { "" })).unwrap();
    body["contents"][0]["parts"][0]["text"] = json!("{prompt}");

    let requests = list(swift, "requests");
    let sent = requests.iter().map(|request| string(request, "body")).find(|body| body.contains("\"contents\"")).map(|body| serde_json::from_str::<Value>(body).unwrap_or(json!(body)));
    let went_up = requests.iter().any(|request| string(request, "url").contains("/upload/"));
    // A status and a failed upload are no reply that this module sees.
    let is_reply = sent.is_some() && swift["error"] != "status";
    let answer = |value: Value| if is_reply { value } else { Value::Null };
    let reply = money(store, "transcript_reply", json!({"body":input["reply"]}));
    let failed = match reply["failed"].as_str() { Some("empty") => json!("no_text"), Some("unreadable") => json!("not_readable"), _ => Value::Null };
    let swift = json!({"body":sent, "is_uploaded":went_up, "text":answer(swift["text"].clone()), "error":answer(swift["error"].clone())});
    (swift, json!({"body":sent.as_ref().map(|_| body), "is_uploaded":is_uploaded, "text":answer(reply["said"].clone()), "error":answer(failed)}))
}

// Journals.

/// A run as the app does it: what is due is asked once, then each log is read.
fn of_sessions(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    if function != "sessions_import" {
        return None;
    }
    let files: Vec<Value> = list(input, "home").iter().chain(list(input, "library")).cloned().collect();
    let place = Place::new(&files);
    let (store, now) = (&place.store, local(number(input, "now")));
    let path = |name: &str| place.base.join(name).to_str().unwrap().to_string();
    let mut ignored: BTreeMap<String, i64> = input["ignored"].as_object().unwrap().iter().map(|(name, date)| (path(name), date.as_i64().unwrap())).collect();
    let found = journals(store, "sessions_due", json!({"private":false, "home":place.base, "ignored":ignored}), now);
    for name in found["gone"].as_array().into_iter().flatten() {
        ignored.remove(name.as_str().unwrap());
    }
    let mut notes = Vec::new();
    for log in found["due"].as_array().unwrap_or_else(|| panic!("{found}")) {
        let mut request = log.clone();
        request["private"] = json!(false);
        let told = journals(store, "sessions_import", request, now);
        notes.extend(told["file"].as_str().map(str::to_string));
        if told["is_ignored"] == true {
            ignored.insert(string(log, "log").into(), number(log, "modified"));
        }
    }
    notes.sort();
    let ignored: Map<String, Value> = ignored.iter().map(|(name, date)| (name[place.base.to_str().unwrap().len() + 1..].to_string(), json!(date))).collect();
    Some((swift.clone(), json!({"notes":notes, "library":place.notes(), "ignored":ignored})))
}

/// The page as the note holds it.
fn markdown(document: &Value) -> String {
    let mut parts = vec![format!("# {}", string(document, "title"))];
    for section in list(document, "sections") {
        parts.push(match (string(section, "heading"), string(section, "body")) {
            ("", body) => body.into(),
            (heading, "") => format!("## {heading}"),
            (heading, body) => format!("## {heading}\n\n{body}"),
        });
    }
    parts.join("\n\n") + "\n"
}

/// The page that a text is, as the window gets it: opened as the note of an evening.
fn page(text: &str) -> Value {
    let day = "2026-12-01";
    let date = 1_796_166_000_000_i64;
    let own = |name: &str, text: String| json!({"path":format!("Recordings/Wimm_2026-12-01_21-00-00_7D0000AA.{name}"), "text":text, "created":date, "modified":date});
    let place = Place::new(&[own("md", text.into()), own("meta.json", json!({"journal":{"date":day}}).to_string())]);
    journals(&place.store, "evening_open", json!({"day":day}), local(date))["document"].clone()
}

/// The identity that a new note draws and the moments at which it was written are not the same twice.
fn undrawn(notes: Value, made: Option<&str>) -> Value {
    let mut notes = notes;
    fn timeless(value: &mut Value) {
        match value {
            Value::Object(fields) => fields.iter_mut().for_each(|(key, value)| {
                if ["builtAt", "refined_edited_at", "closedAt", "savedAt"].contains(&key.as_str()) { *value = json!("{now}") } else { timeless(value) }
            }),
            Value::Array(items) => items.iter_mut().for_each(timeless),
            _ => {}
        }
    }
    timeless(&mut notes);
    let sidecar = made.and_then(|name| name.rsplit_once('.')).map(|(base, _)| format!("{base}.meta.json")).unwrap_or_default();
    match notes[&sidecar]["recordingId"].as_str().map(str::to_string) {
        Some(id) => {
            let short = id.replace('-', "")[..8].to_uppercase();
            replaced(&notes, &|text| text.replace(&id, "{uuid}").replace(&short, "{id}"))
        }
        None => notes,
    }
}

fn of_evening(function: &str, input: &Value, swift: &Value) -> Option<(Value, Value)> {
    if !function.starts_with("evening_") {
        return None;
    }
    let place = Place::new(input["files"].as_array().map_or(&[], Vec::as_slice));
    let store = &place.store;
    let now = local(input["now"].as_i64().unwrap_or(1_796_166_000_000));
    let ask = |op: &str, request: Value| journals(store, op, request, now);
    let open = || ask("evening_open", json!({"day":input["day"]}));
    let library = || undrawn(place.notes(), None);
    Some(match function {
        "evening_day" => {
            let told = open();
            let rust = json!({"day":told["day"], "start":told["since"], "end":told["until"], "title":told["document"]["title"], "prompts":told["prompts"]});
            (swift.clone(), rust)
        }
        "evening_parse" => {
            // A page without a title gets the evening's when it is opened.
            let document = page(string(input, "markdown"));
            let (mut shown, mut without) = (swift["document"].clone(), string(swift, "without_empty").to_string());
            if shown["title"] == "" {
                shown["title"] = document["title"].clone();
                without = without.replacen("# \n", &format!("# {}\n", string(&document, "title")), 1);
            }
            let saved = ask("evening_save", json!({"day":"2026-12-01", "file":null, "body":"", "document":document, "digest":null}));
            (json!({"document":shown, "without_empty":without}), json!({"document":document, "without_empty":saved["body"]}))
        }
        "evening_answer_text" => {
            let recording = string(input, "metadata").replace(".meta.json", ".m4a");
            let request = json!({"day":"2026-12-01", "file":recording, "text":input["text"], "prompt":"Вопрос?", "document":{"title":"Вечер", "sections":[]}});
            (swift.clone(), ask("evening_answer", request)["document"]["sections"][0]["body"].clone())
        }
        "evening_digest" => {
            let evening = |note: &Value| (local(number(note, "date")) - TimeDelta::hours(4)).date_naive();
            let mut days: Vec<NaiveDate> = list(input, "notes").iter().map(evening).collect();
            days.sort();
            days.dedup();
            // An operation makes one evening's digest; the recording has one over several.
            let digest = |day: &NaiveDate| {
                let notes: Vec<Value> = list(input, "notes").iter().map(day_note).collect();
                let told = ask(function, json!({"day":day.to_string(), "file":null, "document":{"title":"Вечер", "sections":[]}, "digest":null, "notes":notes}));
                told["digest"].as_str().map_or_else(|| told.to_string(), str::to_string)
            };
            assert!(days.iter().all(|day| day.year() == 2026));
            (swift["markdown"].clone(), json!(days.iter().map(digest).collect::<Vec<_>>().join("\n")))
        }
        "evening_open" => {
            let told = open();
            let entry = if told["file"].is_null() { Value::Null } else { only(&told, &["file", "body", "digest", "prompts", "closed_at"]) };
            (swift.clone(), json!({"entry":entry, "document":told["document"], "prompts":told["prompts"]}))
        }
        "evening_create" => {
            let told = open();
            let saved = ask("evening_save", json!({"day":input["day"], "file":null, "body":"", "document":told["document"], "digest":null}));
            (swift["library"].clone(), undrawn(place.notes(), saved["file"].as_str()))
        }
        "evening_save" => {
            let digest = input["digest"]["text"].as_str();
            let saved = ask(function, json!({"day":"2026-12-01", "file":input["file"], "body":input["previous"], "document":page(string(input, "body")), "digest":digest}));
            let versions = ask("history_versions", json!({"file":input["file"]}));
            let versions: Vec<Value> = versions["versions"].as_array().into_iter().flatten().map(|version| only(version, &["text", "source"])).collect();
            let rust = json!({"library":library(), "history":versions});
            (swift.clone(), if saved.get("fault").is_some() { json!({"fault":saved["fault"], "answer":rust}) } else { rust })
        }
        "evening_close" => {
            let told = ask(function, json!({"file":input["file"]}));
            assert!(told["closed_at"].is_i64(), "{told}");
            (swift.clone(), json!({"library":place.notes()}))
        }
        "evening_answer" => {
            let opened = open();
            let told = ask(function, json!({"day":input["day"], "file":input["audio"], "text":input["text"], "prompt":input["prompt"], "document":opened["document"]}));
            assert!(told["is_signed"] == true || swift["error"].is_string(), "{told}");
            ask("evening_save", json!({"day":input["day"], "file":opened["file"], "body":opened["body"], "document":told["document"], "digest":opened["digest"]}));
            let rust = json!({"document":markdown(&told["document"]), "audio":told["answers"], "library":library()});
            (only(swift, &["document", "audio", "library"]), rust)
        }
        "evening_follow" => {
            let opened = open();
            let given: Vec<Value> = list(input, "given").iter().map(|note| {
                let file = string(note, "file");
                let (base, extension) = file.rsplit_once('.').unwrap();
                let kind = match extension { "m4a" => "voice", "txt" => "text", _ => "image" };
                json!({"date":note["date"], "title":note["title"], "minutes":note["minutes"], "kind":kind, "sidecar":format!("{base}.meta.json")})
            }).collect();
            let digest = |document: &Value, made: &Value, how: &str| {
                ask("evening_digest", json!({"day":input["day"], "file":opened["file"], "document":document, "digest":made, "notes":given, "how":how}))
            };
            let followed = digest(&opened["document"], &opened["digest"], "follow");
            let added = digest(&followed["document"], &followed["digest"], "add_missing");
            ask("evening_save", json!({"day":input["day"], "file":opened["file"], "body":opened["body"], "document":added["document"], "digest":added["digest"]}));
            let missing: Vec<String> = list(swift, "missing").iter().map(|line| format!("- {}", string(line, "text"))).collect();
            let notes: Vec<Value> = list(input, "notes").iter().map(day_note).collect();
            let swift = json!({"notes":notes, "document":swift["document"], "digest":swift["digest"], "missing":missing, "with_missing":swift["with_missing"], "library":swift["library"]});
            (swift, json!({
                "notes":followed["notes"], "document":markdown(&followed["document"]), "digest":followed["digest"], "missing":followed["missing"],
                "with_missing":markdown(&added["document"]), "library":library(),
            }))
        }
        _ => return None,
    })
}

fn day_note(note: &Value) -> Value {
    json!({"date":note["date"], "title":note["title"], "kind":note["kind"], "sidecar":note["metadata"], "minutes":note["minutes"]})
}
