//! What Swift answered to the same questions, recorded once in `tests/swift_alena_*.json`, is demanded of this module.
//!
//! Each file is a list of rows `{name, function, input, answer}`. A row `world` holds an invented library, document and queue, and
//! the rows that name it were read from it. A difference is allowed only when `tests/alena_differences.json` names the row, gives the
//! reason and holds this module's exact answer: `{file, name, reason, rust}`.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File, FileTimes};
use std::os::macos::fs::FileTimesExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, UNIX_EPOCH};
use std::env;

use chrono::{DateTime, Local, TimeDelta, Utc};
use serde_json::{json, Map, Value};
use tempfile::TempDir;

use super::actions::{self, Action};
use super::log::{self, Exchange, Parts, Reply, CHECK_IN, TYPED};
use super::message::{check_in_request, Asked, Input, Work};
use super::reader::{Document, Open, Reader};
use super::text::{self, Sentences};
use super::{audit, commands, prompt, Alena, Around, Surface};
use crate::library::{SnapshotError, StudioLibrary};
use crate::model::Models;
use crate::recall::SearchSnapshot;
use crate::Store;

/// The zone that a child process compares, because the zone is the process's.
const ZONE: &str = "WIMM_ALENA_ZONE";
/// A folder for the rows that differ, in the form of the list: what differs on purpose is copied from there with its reason.
const OUT: &str = "WIMM_ALENA_OUT";

#[test]
fn text_matches_swift() {
    check("text_matches_swift", "swift_alena_text.json");
}

#[test]
fn log_matches_swift() {
    check("log_matches_swift", "swift_alena_log.json");
}

#[test]
fn audit_matches_swift() {
    check("audit_matches_swift", "swift_alena_audit.json");
}

#[test]
fn reader_matches_swift() {
    check("reader_matches_swift", "swift_alena_reader.json");
}

#[test]
fn message_matches_swift() {
    check("message_matches_swift", "swift_alena_message.json");
}

// The comparison.

fn recorded(file: &str) -> Vec<Value> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join(file);
    let text = fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{file}: {error}"))
}

fn check(test: &str, file: &str) {
    let rows = recorded(file);
    let worlds: HashMap<&str, &Value> = rows.iter().filter(|row| row["function"] == "world").map(|row| (string(row, "name"), &row["input"])).collect();
    let zone = |row: &Value| -> Option<String> {
        let input = &row["input"];
        let place = input["world"].as_str().map_or(input, |world| worlds.get(world).unwrap_or_else(|| panic!("no world {world}")));
        // A weekday is counted from a date, so its zone was Swift's affair.
        place["zone"].as_str().filter(|_| row["function"] != "past_weekday").map(str::to_string)
    };
    let here = env::var(ZONE).ok();
    let mut problems = Vec::new();
    if here.is_none() {
        let zones: HashSet<String> = rows.iter().filter_map(zone).collect();
        problems.extend(zones.iter().filter_map(|zone| in_zone(test, zone)));
    }
    let known = recorded("alena_differences.json");
    let mut known: HashMap<&str, &Value> = known.iter().filter(|row| row["file"] == file).map(|row| (string(row, "name"), row)).collect();
    let mut different = Vec::new();
    let mut opened = HashMap::new();
    for row in &rows {
        let (name, listed) = (string(row, "name"), known.remove(string(row, "name")));
        if row["function"] == "world" || zone(row) != here {
            continue;
        }
        // A search without a query is an empty report there; here it is no search.
        let swift = if row["answer"]["queries"] == 0 { Value::Null } else { without_escaped_slashes(&row["answer"]) };
        let rust = answer(row, &worlds, &mut opened);
        match listed {
            None if rust == swift => {}
            None => {
                problems.push(format!("{name}\n  input: {}\n{}", clipped(&row["input"].to_string()), apart(&swift, &rust)));
                different.push(json!({"file":file, "name":name, "reason":"", "rust":rust}));
            }
            Some(_) if rust == swift => problems.push(format!("{name}: listed, but there is no difference")),
            Some(row) if row["reason"].as_str().is_none_or(str::is_empty) => problems.push(format!("{name}: listed without a reason")),
            Some(row) if row["rust"] != rust => problems.push(format!("{name}: not the listed answer\n{}", apart(&row["rust"], &rust))),
            Some(_) => {}
        }
    }
    if here.is_none() {
        problems.extend(known.keys().map(|name| format!("{name}: listed, but there is no such row")));
    }
    if let (Ok(folder), false) = (env::var(OUT), different.is_empty()) {
        let part = here.as_deref().unwrap_or("any zone").replace('/', "-");
        fs::write(Path::new(&folder).join(format!("{test} {part}.json")), serde_json::to_string_pretty(&different).unwrap()).unwrap();
    }
    let shown: Vec<&str> = problems.iter().take(40).map(String::as_str).collect();
    assert!(problems.is_empty(), "{} differences in {file}\n\n{}", problems.len(), shown.join("\n\n"));
}

/// What failed there, if anything.
fn in_zone(test: &str, zone: &str) -> Option<String> {
    let name = format!("{}::{test}", module_path!().split_once("::").unwrap().1);
    let run = Command::new(env::current_exe().unwrap()).args([&name, "--exact", "--nocapture"]).env("TZ", zone).env(ZONE, zone).output().unwrap();
    // No test of that name is a success too.
    let is_run = String::from_utf8_lossy(&run.stdout).contains("1 passed");
    (!run.status.success() || !is_run).then(|| format!("{zone}: {}\n{}", run.status, String::from_utf8_lossy(&run.stderr)))
}

/// Swift's JSON writes `\/` for `/`. The tools answer in JSON, which is recorded as text; the two mean the same.
fn without_escaped_slashes(value: &Value) -> Value {
    match value {
        Value::String(text) if text.contains("\\/") => {
            let (mut plain, mut rest) = (String::new(), text.as_str());
            while let Some(at) = rest.find('\\') {
                let escape = rest[at..].chars().take(2).collect::<String>();
                plain += &rest[..at];
                plain += if escape == "\\/" { "/" } else { &escape };
                rest = &rest[at + escape.len()..];
            }
            Value::String(plain + rest)
        }
        Value::Array(items) => items.iter().map(without_escaped_slashes).collect(),
        Value::Object(fields) => Value::Object(fields.iter().map(|(key, value)| (key.clone(), without_escaped_slashes(value))).collect()),
        _ => value.clone(),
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

fn size(value: &Value, key: &str) -> usize {
    usize::try_from(number(value, key)).unwrap()
}

fn is(value: &Value, key: &str) -> bool {
    value[key].as_bool().unwrap_or_else(|| panic!("no yes or no {key} in {}", clipped(&value.to_string())))
}

fn list<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value[key].as_array().unwrap_or_else(|| panic!("no list {key} in {}", clipped(&value.to_string())))
}

fn moment(ms: i64) -> DateTime<Utc> {
    DateTime::from_timestamp_millis(ms).unwrap()
}

fn date(value: &Value, key: &str) -> DateTime<Utc> {
    moment(number(value, key))
}

// The answers of this module, in the form in which Swift's are recorded.

fn answer(row: &Value, worlds: &HashMap<&str, &Value>, opened: &mut HashMap<String, World>) -> Value {
    let (function, input) = (string(row, "function"), &row["input"]);
    if let Some(name) = input["world"].as_str() {
        let world = opened.entry(name.to_string()).or_insert_with(|| World::new(worlds[name]));
        return world.answer(function, input);
    }
    of_text(function, input).or_else(|| of_log(function, input)).or_else(|| of_message(function, row)).unwrap_or_else(|| panic!("unknown function {function}"))
}

fn of_text(function: &str, input: &Value) -> Option<Value> {
    let text = || string(input, "text");
    let unsigned = |key: &str| u64::try_from(number(input, key)).unwrap();
    Some(match function {
        "extract" => json!(text::extract(text())),
        "preface" => json!(text::preface(text())),
        "typed" => json!(text::typed(text())),
        "is_over" => json!(text::is_over(text())),
        "is_stop" => json!(text::is_stop(text(), surface(input))),
        "past_weekday" => json!(text::past_weekday(text(), string(input, "today").parse().unwrap()).map(|day| day.to_string())),
        "is_barge_in" => {
            let heard = text::is_barge_in(text(), string(input, "reply"), size(input, "skip_words"));
            json!({"is":heard.is, "own":heard.own, "words":heard.words})
        }
        "heard" => json!(text::heard(text(), size(input, "offset"))),
        "interruption_note" => json!(text::interruption_note(string(input, "heard"))),
        "spoken" => json!(text::spoken(text())),
        "without_citations" => json!(text::without_citations(text())),
        "asks_the_user" => json!(text::asks_the_user(text())),
        "is_silent" => json!(text::is_silent(text())),
        "sentences" => {
            let pieces = list(input, "pieces");
            // `all_are_final`: what one splitter does with a second reply.
            let is_final = |index| index + 1 == pieces.len() || input["all_are_final"] == true;
            let mut sentences = Sentences::default();
            pieces.iter().enumerate().map(|(index, piece)| json!(sentences.append(piece.as_str().unwrap(), is_final(index)))).collect()
        }
        "command" => json!(commands::command(text(), is(input, "is_offered"), is(input, "task_waits")).map(|command| command.json())),
        "should_offer" => json!(commands::should_offer(unsigned("bytes"), unsigned("packet_bytes"), input["last_offered"].as_u64())),
        "offer_question" => json!(commands::offer_question(unsigned("pending"), unsigned("bytes"))),
        "typed_code_prompt" => json!(commands::typed_code_prompt(string(input, "task"))),
        "code_prompt" => json!(commands::code_prompt(string(input, "task"), string(input, "note"), string(input, "source"))),
        "code_link" => json!(commands::code_link(string(input, "prompt"), input["folder"].as_str())),
        _ => return None,
    })
}

fn surface(input: &Value) -> Surface {
    serde_json::from_value(input["surface"].clone()).unwrap()
}

fn of_log(function: &str, input: &Value) -> Option<Value> {
    Some(match function {
        "log_text" => {
            let library = TempDir::new().unwrap();
            let own = |key: &str| string(input, key).to_string();
            let note = input["note"].as_str().map(str::to_string);
            let exchange = Exchange { request: own("request"), answer: own("answer"), note, context: own("context"), source: own("source") };
            let file = log::save(&Store::at(library.path()), &exchange, date(input, "now")).unwrap();
            json!(fs::read_to_string(file).unwrap())
        }
        "log_parse" => json!(Parts::of(string(input, "text")).map(|parts| {
            let Parts { date, source, request, answer, .. } = parts;
            json!({"date":date.timestamp_millis(), "request":request, "answer":answer, "is_typed":source == TYPED, "is_check_in":source == CHECK_IN})
        })),
        "log_saved" | "log_recent" => {
            let library = TempDir::new().unwrap();
            let store = Store::at(library.path());
            put(library.path(), list(input, "files"));
            if function == "log_recent" {
                log::recent(&store, date(input, "now"), size(input, "limit")).iter().map(|reply| Value::Object(told(reply))).collect()
            } else {
                let named = |reply: &Reply| {
                    let mut told = told(reply);
                    told.insert("file".into(), json!(reply.file.file_name().unwrap().to_str().unwrap()));
                    Value::Object(told)
                };
                log::replies(&store, string(input, "day").parse().unwrap(), Local).iter().map(named).collect()
            }
        }
        "audit" => {
            let parts = Parts::of(string(input, "text"));
            let audited = parts.map(|parts| audit::exchange(parts.request, Some(parts.note), parts.context));
            let audit::Audit { queries, suspect, strong, found } = audited.unwrap_or_default();
            let hit = |hit: &audit::Hit| json!({"word":hit.word, "sections":hit.sections});
            let query = |query: &audit::Query| json!({"text":query.text, "is_strong":query.is_strong, "hits":query.hits.iter().map(hit).collect::<Vec<_>>()});
            let report = json!({"queries":queries, "suspect":suspect, "strong":strong, "found":found.iter().map(query).collect::<Vec<_>>()});
            if queries == 0 { Value::Null } else { report }
        }
        _ => return None,
    })
}

fn told(reply: &Reply) -> Map<String, Value> {
    let Reply { date, request, answer, is_typed, is_check_in, .. } = reply;
    let told = json!({"date":date.timestamp_millis(), "request":request, "answer":answer, "is_typed":is_typed, "is_check_in":is_check_in});
    told.as_object().unwrap().clone()
}

fn of_message(function: &str, row: &Value) -> Option<Value> {
    let input = &row["input"];
    let now = || date(input, "now").with_timezone(&Local);
    Some(match function {
        "prompt" => json!(prompt::prompt(surface(input))),
        "actions" => {
            let declared = |action: &Action| json!({"name":action.name(), "description":action.description(), "parameters":action.parameters()});
            Action::ALL.iter().map(declared).collect()
        }
        "message" => {
            let quiet = input["quiet_ms"].as_i64().map(TimeDelta::milliseconds);
            let note = input["note"].as_str().map(str::to_string);
            let input_kind = quiet.map(Input::CheckIn).or(note.map(Input::Note)).unwrap_or(Input::Typed);
            let (query, context) = (string(input, "query"), string(input, "context"));
            let asked = Asked { input: &input_kind, query, context, session: input["session"].as_str(), recent: input["recent"].as_str() };
            json!(asked.message(&now(), string(input, "zone")))
        }
        "work_block" => json!(Work { task: string(input, "task").into(), started: date(input, "started") }.block(string(input, "log"), &now())),
        "check_in_request" => json!(check_in_request(TimeDelta::milliseconds(number(input, "quiet_ms")))),
        "action" => action(row),
        "log_line" => json!(actions::log_line(string(input, "name"), string(input, "arguments"), string(input, "result"))),
        "fixed_answer" => fixed_answer(input),
        _ => return None,
    })
}

/// An action as the app performs it: it asks what to do, does it, and asks what the model is told.
fn action(row: &Value) -> Value {
    let input = &row["input"];
    let ask = |outcome: &Value| {
        let mut request = input.clone();
        request["outcome"] = outcome.clone();
        actions::answer(&serde_json::from_value(request).unwrap()).unwrap_or_else(|| panic!("not an outcome of this action: {outcome}"))
    };
    let (first, outcome) = (ask(&Value::Null), &input["outcome"]);
    // An ended exchange and a second draft are refused before the arguments are looked at.
    let is_refused = first.get("result").is_some() && outcome != "ended" && outcome != "already_open";
    let result = if outcome.is_null() || is_refused { first["result"].clone() } else { ask(outcome)["result"].clone() };
    let link = if outcome == "opened" || outcome == "not_opened" { first["link"].clone() } else { Value::Null };
    let mut told = json!({"result":result, "link":link});
    for key in ["task", "continue"].into_iter().filter(|key| row["answer"].get(key).is_some()) {
        told[key] = first[key].clone();
    }
    told
}

/// A phrase that is answered without a model.
fn fixed_answer(input: &Value) -> Value {
    let library = TempDir::new().unwrap();
    let store = Store::at(library.path());
    let (notes, models) = (Mutex::new(StudioLibrary::new(store.clone())), Models::default());
    let around = Around { store: &store, library: &notes, models: &models };
    let (given, is_typed) = (string(input, "text"), is(input, "is_typed"));
    let text = if is_typed { text::typed(given) } else { given.to_string() };
    let request = json!({"surface":"studio", "text":text, "ask":"command", "typed":is_typed, "offered":is(input, "is_offered"), "task_waiting":false});
    let heard = Alena::default().answer(&around, "alena_hear", request.as_object().unwrap().clone()).unwrap_or_else(|_| panic!("refused: {given}"));
    heard["command"]["say"].clone()
}

// An invented library.

/// A note without a date in its name is dated by its file, so the files get the times that they had.
fn put(library: &Path, files: &[Value]) {
    for file in files {
        let path = library.join(string(file, "path"));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, string(file, "text")).unwrap();
        let changed = UNIX_EPOCH + Duration::from_millis(u64::try_from(number(file, "modified")).unwrap());
        File::options().write(true).open(&path).unwrap().set_times(FileTimes::new().set_created(changed).set_modified(changed)).unwrap();
    }
}

struct World {
    _dir: TempDir,
    store: Store,
    notes: Result<Arc<SearchSnapshot>, &'static str>,
    open: Open,
    /// Of the many reads. What is asked of a new question gets a reader of its own.
    reader: Reader,
}

impl World {
    fn new(input: &Value) -> World {
        let dir = TempDir::new().unwrap();
        let base: PathBuf = dir.path().canonicalize().unwrap();
        let store = Store::at(&base);
        if input["recordings"] == "folder" {
            store.ensure_dirs().unwrap();
        }
        put(&base, list(input, "files"));
        let notes = StudioLibrary::new(store.clone()).snapshot(string(input, "source")).map(Arc::new).map_err(|error| match error {
            SnapshotError::Missing => "library_missing",
            SnapshotError::Unreadable => "library_unreadable",
        });
        let open = Open {
            document: Document::Text(string(input, "document").into()),
            queue: input["queue"].as_str().map(|text| Document::Text(text.into())),
            source_date: input["source_date"].as_i64().map(moment),
            as_of: date(input, "as_of"),
        };
        let reader = Reader::open(&store, notes.clone(), &open);
        World { _dir: dir, store, notes, open, reader }
    }

    fn answer(&self, function: &str, input: &Value) -> Value {
        let new = || Reader::open(&self.store, self.notes.clone(), &self.open);
        let since = |key: &str| input[key].as_i64().map(moment);
        match function {
            "read" => json!(self.reader.read(string(input, "tool"), string(input, "arguments"))),
            "tools" => new().tools().iter().map(|tool| json!({"name":tool.name, "description":tool.description, "parameters":tool.parameters})).collect(),
            "preload" => match new().preload(is(input, "require_notes")) {
                Ok(text) => json!({"ok":text}),
                Err(code) => json!({"error":code}),
            },
            "past_day" => json!(new().past_day(string(input, "query"), self.open.as_of.with_timezone(&Local).date_naive())),
            "recent_exchanges" => json!(new().recent_exchanges(since("excluding_since"))),
            "session_log" => json!(new().session_log(date(input, "since"))),
            "transcript" => {
                let reader = new();
                for call in list(input, "calls") {
                    if let Some(since) = call["recent_exchanges"].as_i64() {
                        reader.recent_exchanges(Some(moment(since)));
                    } else if let Some(since) = call["session_log"].as_i64() {
                        reader.session_log(moment(since));
                    } else {
                        reader.read(string(call, "tool"), string(call, "arguments"));
                    }
                }
                json!(reader.transcript())
            }
            _ => panic!("unknown function {function}"),
        }
    }
}
