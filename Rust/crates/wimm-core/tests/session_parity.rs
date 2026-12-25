//! Repeats the commands of `swift_session.json` in invented workspaces and compares the answers, the files and the
//! sessions with what Swift's `SecretaryPacketFiles` gave, recorded before it was deleted. `session_differences.json`
//! holds what is otherwise on purpose: why, and Rust's value of each field that differs. `swift_sessions/` are the
//! files of three sessions as Swift saved them.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset, Local, TimeDelta, TimeZone, Utc};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime};
use wimm_core::prepare::Refusal;
use wimm_core::session::{self, Prompted};
use wimm_core::Store;

const TAG: &str = "abcd";
/// When Swift ran.
const RECORDED: &str = "2026-12-25T01:5";

#[test]
fn what_a_session_answers_and_leaves_matches_swift() {
    // The notes' dates are in the texts, and it was recorded there.
    assert_eq!(Local.with_ymd_and_hms(2026, 12, 25, 12, 0, 0).unwrap().offset().local_minus_utc(), 3600, "run it with TZ=Europe/Berlin");
    let recorded = recorded();
    let cases = recorded["cases"].as_array().unwrap();
    assert!(cases.len() > 85);
    let mut expected: BTreeMap<String, Value> = BTreeMap::new();
    for row in file("session_differences.json").as_array().unwrap() {
        for (place, value) in row["rust"].as_object().unwrap() {
            assert!(expected.insert(place.clone(), value.clone()).is_none(), "{place} twice");
        }
    }
    let mut found = Vec::new();
    for (case, steps) in cases.iter().zip(side_by_side(cases, |case| made(recorded, case))) {
        for (at, (ours, swift)) in steps.iter().enumerate() {
            differences(&format!("{} #{at} {}", text(&case["name"]), text(&case["steps"][at]["step"])), ours, swift, &mut found);
        }
    }
    let mut lines = Vec::new();
    for (place, ours, swift) in found {
        if expected.remove(&place).as_ref() != Some(&ours) {
            lines.push(format!("{}\n    rust  {}\n    swift {}", place, short(&ours), short(&swift)));
        }
    }
    assert!(lines.is_empty(), "{} differences\n{}", lines.len(), lines.join("\n"));
    assert!(expected.is_empty(), "no such place, or the same as in Swift: {:?}", expected.keys());
}

/// Prepared in summer, applied in winter: the day of a pass is the day on which it was prepared.
#[test]
fn a_pass_keeps_the_time_of_day_of_its_preparation() {
    let recorded = recorded();
    let is_applied = |step: &Value| step["step"] == "apply" && step["dry_run"] != true && step["answer"]["committed"] == true;
    let case = recorded["cases"].as_array().unwrap().iter().find(|case| case["steps"].as_array().unwrap().get(1).is_some_and(is_applied)).unwrap();
    let library = Library::of(recorded, case);
    let created = Local.with_ymd_and_hms(2026, 7, 2, 0, 30, 0).unwrap().fixed_offset();
    let asked = json!({
        "document":library.root.join("docs/me.md"), "cli":"/cli", "contract":library.contract, "source_kb":64, "context_kb":96, "packet_only":false,
        "samples":[], "unread_pending":true, "excluded":[], "retry_unfinished":false, "max_sources":null, "admit_images":false,
    });
    let manifest: Value = serde_json::from_str(&session::prepare(&library.store, &serde_json::from_value(asked).unwrap(), created, TAG).unwrap()).unwrap();
    let done: Vec<Value> = manifest["source_ids"].as_array().unwrap().iter().map(|id| json!({"source":id, "reason":"Повтор."})).collect();
    let asked = json!({"run":manifest["run_id"], "response":json!({"done_no_additions":done}).to_string(), "dry_run":false, "input_sha256":null, "execution":null});
    let answer = session::apply(&library.store, &serde_json::from_value(asked).unwrap(), Utc::now().with_timezone(&library.zone)).unwrap();
    assert!(serde_json::from_str::<Value>(&answer.report).unwrap()["committed"] == true, "{}", answer.report);
    let log = fs::read_to_string(library.root.join("secretary/change_log.md")).unwrap();
    assert!(log.contains("2026-07-02T00:30:00+02:00"), "{log}");
}

fn short(value: &Value) -> String {
    let text = value.to_string();
    if text.chars().count() > 700 { format!("{}…", text.chars().take(700).collect::<String>()) } else { text }
}

/// Where the two differ, down to the field; of two long texts the first place.
fn differences(place: &str, ours: &Value, swift: &Value, found: &mut Vec<(String, Value, Value)>) {
    if ours == swift {
        return;
    }
    let none = Value::Null;
    match (ours, swift) {
        (Value::Object(a), Value::Object(b)) => {
            let names: std::collections::BTreeSet<&String> = a.keys().chain(b.keys()).collect();
            for name in names {
                differences(&format!("{place} / {name}"), a.get(name).unwrap_or(&none), b.get(name).unwrap_or(&none), found);
            }
        }
        (Value::String(a), Value::String(b)) if a.len() + b.len() > 600 => {
            let same = a.chars().zip(b.chars()).take_while(|(a, b)| a == b).count();
            let from = |text: &str| json!(text.chars().skip(same.saturating_sub(40)).take(160).collect::<String>());
            found.push((place.into(), from(a), from(b)));
        }
        _ => found.push((place.into(), ours.clone(), swift.clone())),
    }
}

fn side_by_side<'a, T: Sync, R: Send>(items: &'a [T], made: impl Fn(&'a T) -> R + Sync) -> Vec<R> {
    std::thread::scope(|scope| {
        let parts: Vec<_> = items.chunks(items.len().div_ceil(4)).map(|part| scope.spawn(|| part.iter().map(&made).collect::<Vec<_>>())).collect();
        parts.into_iter().flat_map(|part| part.join().unwrap()).collect()
    })
}

/// Each step's outcome: Rust's and Swift's.
fn made(recorded: &Value, case: &Value) -> Vec<(Value, Value)> {
    let mut library = Library::of(recorded, case);
    let mut outcomes = Vec::new();
    for step in case["steps"].as_array().unwrap() {
        let name = text(&step["step"]);
        if name == "write" {
            library.write(&step["files"]);
            outcomes.push((Value::Null, Value::Null));
            continue;
        }
        let answer = library.act(step);
        let mut ours = json!({"changed":library.changes(), "session":library.session()});
        let mut swift = json!({"changed":library.swift(recorded, &step["changed"], false), "session":library.swift(recorded, &step["session"], true)});
        let changed = swift["changed"].as_object_mut().unwrap();
        // What Swift itself writes when it asks a model.
        changed.retain(|path, _| !path.contains("-{uuid}/"));
        match answer {
            Ok(answer) => ours["answer"] = clean(answer),
            Err(reason) => ours["refused"] = json!(reason),
        }
        let mut answer = step.get("answer").cloned().unwrap_or_default();
        if name == "prepare" {
            for list in ["blocked_sources", "no_text_sources", "viewing_sources", "skipped_sources", "unfinished_sources"] {
                answer.as_object_mut().map(|answer| answer.remove(list));
            }
        }
        let mut refused = step.get("refused").cloned().unwrap_or_default();
        if name == "send" {
            let report = &answer["report"];
            refused = answer["refused"].as_str().map_or(Value::Null, |reason| json!(reason.split("Processing failed: ").last()));
            answer = if refused.is_null() {
                json!({"validation":report["validation"], "document_read_bytes":report["document_read_bytes"],
                       "source_count":report["source_count"], "requests":report["requests"]})
            } else {
                Value::Null
            };
            swift["prompts"] = step["answer"]["prompts"].as_array().unwrap().iter().map(|index| texts(recorded, index)).collect();
            ours["prompts"] = library.prompts.drain(..).map(Value::String).collect();
        }
        for (name, value) in [("answer", answer), ("refused", refused)] {
            if !value.is_null() {
                swift[name] = value;
            }
        }
        for side in [&mut ours, &mut swift] {
            *side = library.masked_in(side.take());
            // It is as long as the paths in it.
            if step["query"] == "manifest" && side["answer"].is_object() {
                side["answer"]["total_bytes"] = Value::Null;
            }
        }
        outcomes.push((ours, swift));
    }
    outcomes
}

struct Library {
    _dir: tempfile::TempDir,
    root: PathBuf,
    store: Store,
    run: String,
    contract: String,
    zone: FixedOffset,
    known: BTreeMap<String, Vec<u8>>,
    prompts: Vec<String>,
}

impl Library {
    fn of(recorded: &Value, case: &Value) -> Library {
        let dir = tempfile::tempdir().unwrap();
        // `/var`, not `/private/var`: a session names its document as Foundation does.
        let root = dir.path().to_path_buf();
        for folder in ["recordings", "docs", "Trash", "AgentState", "secretary/protocol", "secretary/runs"] {
            fs::create_dir_all(root.join(folder)).unwrap();
        }
        let zone = FixedOffset::east_opt(case["utc_offset"].as_i64().unwrap() as i32).unwrap();
        let mut library = Library {
            _dir: dir, store: Store::at(&root), root, run: String::new(), contract: text(&recorded["contract"]).into(), zone, known: BTreeMap::new(),
            prompts: Vec::new(),
        };
        for (path, index) in case["files"].as_object().unwrap() {
            library.put(path, texts(recorded, index).as_str().unwrap());
            if path.starts_with("recordings/") {
                let number: u64 = path.chars().filter(char::is_ascii_digit).collect::<String>().parse().unwrap();
                let at = SystemTime::UNIX_EPOCH + Duration::from_secs(1_798_000_000 + number);
                fs::File::options().write(true).open(library.root.join(path)).unwrap().set_modified(at).unwrap();
            }
        }
        library.known = library.files();
        library
    }

    fn put(&self, path: &str, content: &str) {
        let path = self.root.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, content.replace("{root}", self.root.to_str().unwrap())).unwrap();
    }

    fn write(&mut self, files: &Value) {
        // A folder takes the place of a file that was deleted before it.
        let mut files: Vec<_> = files.as_object().unwrap().iter().collect();
        files.sort_by_key(|(_, content)| !content.is_null());
        for (path, content) in files {
            let path = path.replace("{run}", &self.run);
            match content {
                Value::Null => fs::remove_file(self.root.join(path)).unwrap(),
                content => self.put(&path, &text(content).replace("{pid}", &std::process::id().to_string())),
            }
        }
        self.known = self.files();
    }

    fn act(&mut self, step: &Value) -> Result<Value, String> {
        let now = Utc::now().with_timezone(&self.zone);
        let run = step["run"].as_str().unwrap_or(&self.run).to_string();
        let words = |refusal: Refusal| match refusal {
            Refusal::Because(reason) => reason,
            // Said by the caller.
            Refusal::Nothing => "Nothing is waiting for the secretary: no open comment threads and no new or changed notes.".into(),
            other => format!("{other:?}"),
        };
        let parsed = |text: String| serde_json::from_str::<Value>(&text).unwrap();
        match text(&step["step"]) {
            "prepare" => {
                let asked = json!({
                    "document":self.root.join("docs/me.md"), "cli":"/invented/cli", "contract":self.contract, "source_kb":step["source_kb"],
                    "context_kb":step["context_kb"], "packet_only":step["packet_only"], "samples":step["samples"],
                    "unread_pending":step["unread_pending"], "excluded":step["excluded"], "retry_unfinished":step["retry_unfinished"],
                    "max_sources":step["max_sources"], "admit_images":false,
                });
                let created = DateTime::from_timestamp_millis(1_798_190_100_500).unwrap().with_timezone(&self.zone);
                let asked = serde_json::from_value(asked).unwrap();
                // Two runs of one second.
                let tag = if self.run.is_empty() { TAG } else { "abce" };
                let answer = parsed(session::prepare(&self.store, &asked, created, tag).map_err(words)?);
                self.run = text(&answer["run_id"]).into();
                Ok(answer)
            }
            "read" => {
                let mut asked = json!({"run":run});
                for name in ["operation", "query", "offset", "limit", "refresh", "tail"] {
                    asked[name] = step[name].clone();
                }
                session::read(&self.store, &serde_json::from_value(asked).unwrap(), now.to_utc()).map(parsed).map_err(words)
            }
            "apply" => self.apply(text(&step["response"]), step["dry_run"] == true, Value::Null, Value::Null).map(parsed),
            _ => self.send(step),
        }
    }

    fn apply(&self, response: &str, dry_run: bool, input: Value, execution: Value) -> Result<String, String> {
        let asked = json!({"run":self.run, "response":response, "dry_run":dry_run, "input_sha256":input, "execution":execution});
        let answer = session::apply(&self.store, &serde_json::from_value(asked).unwrap(), Utc::now().with_timezone(&self.zone))?;
        // Only of a pass that was made now, not of one that was made before.
        let report: Value = serde_json::from_str(&answer.report).unwrap();
        assert_eq!(answer.record.is_some(), report["committed"] == true && report["timings_ms"].get("session_save").is_some());
        Ok(answer.report)
    }

    /// As Swift asks a model: once, and once more with the sections that the first answer needs.
    fn send(&mut self, step: &Value) -> Result<Value, String> {
        let (is_sent, commit) = (step["preview"] != true, step["commit"] == true);
        let asked = json!({"run":self.run, "contract":self.contract, "send":is_sent, "commit":commit});
        let mut prompted: Prompted = session::prompt(&self.store, &serde_json::from_value(asked).unwrap())?;
        if !is_sent {
            assert_eq!(prompted.lock, None);
            assert!(!self.root.join("secretary/runs/.lock").exists());
            return Ok(json!({"validation":null, "document_read_bytes":prompted.document_read_bytes, "source_count":prompted.source_count, "requests":null}));
        }
        let lock = prompted.lock.take().unwrap();
        assert_eq!((prompted.cli.as_str(), &prompted.folder), ("/invented/cli", &self.root.join("secretary/runs").join(&self.run)));
        let executor = text(&step["executor"]);
        let (budget, bodies) = (step["budget"].as_f64().unwrap_or(1.0), step["bodies"].as_array().unwrap());
        let cost = |round: usize| step["costs"].as_array().unwrap()[round.min(step["costs"].as_array().unwrap().len() - 1)].as_f64();
        self.prompts.push(prompted.text.clone());
        let (mut answer, mut spent, mut rounds) = (text(&bodies[0]), cost(0), 1);
        let may_ask_again = executor == "codex" || spent.is_some_and(|spent| budget - spent >= 0.01);
        let more = |keep: bool| {
            let asked = json!({"run":self.run, "contract":self.contract, "input_sha256":prompted.input_sha256, "reply":answer, "keep":keep});
            session::more(&self.store, &serde_json::from_value(asked).unwrap(), Utc::now().with_timezone(&self.zone))
        };
        if may_ask_again && more(false).is_ok_and(|more| more.is_some()) {
            let before = self.files();
            let expected = more(false).unwrap().unwrap();
            assert_eq!(self.files(), before);
            let next = more(true).unwrap().unwrap();
            assert_eq!((&next.text, &next.input_sha256), (&expected.text, &expected.input_sha256));
            self.prompts.push(next.text.clone());
            prompted = next;
            answer = text(&bodies[bodies.len().min(2) - 1]);
            spent = spent.and_then(|first| Some(first + cost(1)?));
            rounds = 2;
        }
        fs::remove_file(lock).unwrap();
        let execution = json!({
            "executor":executor, "model":"claude-fixture", "cost_usd":spent, "tokens_in":if rounds == 1 { 100 } else { 300 }, "tokens_out":7 * rounds, "turns":null,
        });
        let report = self.apply(answer, !commit, json!(prompted.input_sha256), execution)?;
        let report: Value = serde_json::from_str(&report).unwrap();
        Ok(json!({"validation":report, "document_read_bytes":prompted.document_read_bytes, "source_count":prompted.source_count, "requests":rounds}))
    }

    // MARK: - What is compared

    fn files(&self) -> BTreeMap<String, Vec<u8>> {
        fn walk(folder: &Path, root: &Path, files: &mut BTreeMap<String, Vec<u8>>) {
            for entry in fs::read_dir(folder).unwrap() {
                let path = entry.unwrap().path();
                let name = path.strip_prefix(root).unwrap().to_str().unwrap().to_string();
                if name.contains("SecretarySessionArchive") || name.ends_with(".lock") || name.contains("RecallCache") {
                    continue;
                }
                if path.is_dir() {
                    walk(&path, root, files);
                } else {
                    files.insert(name, fs::read(&path).unwrap());
                }
            }
        }
        let mut files = BTreeMap::new();
        walk(&self.root, &self.root, &mut files);
        files
    }

    fn masked(&self, text: &str) -> String {
        library_mask(&self.root, &self.run, text)
    }

    fn masked_in(&self, value: Value) -> Value {
        match value {
            Value::String(text) => json!(self.masked(&text)),
            Value::Array(items) => items.into_iter().map(|item| self.masked_in(item)).collect(),
            Value::Object(fields) => fields.into_iter().map(|(name, value)| (name, self.masked_in(value))).collect::<Map<_, _>>().into(),
            other => other,
        }
    }

    /// What the step changed, by path; a file that is gone is `null`.
    fn changes(&mut self) -> Value {
        let now = self.files();
        let mut changes = Map::new();
        for path in self.known.keys().chain(now.keys()).filter(|path| self.known.get(*path) != now.get(*path)) {
            if path.contains("SecretaryFileSessions/") && !path.contains(".timings/") {
                continue;
            }
            let content = now.get(path).map_or(Value::Null, |bytes| match std::str::from_utf8(bytes) {
                Ok(text) => self.content(path, text),
                Err(_) => json!(bytes),
            });
            changes.insert(self.masked(path), content);
        }
        self.known = now;
        changes.into()
    }

    fn content(&self, path: &str, content: &str) -> Value {
        let content = self.masked(content);
        let name = path.rsplit('/').next().unwrap();
        let is_report = ["run.json", "apply-report.json", "validation.json", "marks.json"].contains(&name) || path.contains(".timings/");
        if is_report { clean(serde_json::from_str(&content).unwrap()) } else { json!(content) }
    }

    fn session(&self) -> Value {
        let Ok(text) = session::snapshot(&self.store, &self.run) else { return Value::Null };
        let mut session: Value = serde_json::from_str(&text).unwrap();
        for (name, value) in session.as_object_mut().unwrap() {
            let is_data = name.ends_with("Data") || ["workspacePolicy", "input", "newSources", "unadmitted", "report"].contains(&name.as_str());
            if is_data {
                *value = json!(String::from_utf8(from_base64(value.as_str().unwrap())).unwrap());
            }
            if name == "report" {
                *value = clean(serde_json::from_str(value.as_str().unwrap()).unwrap());
            }
        }
        session
    }

    /// Swift's record with its texts in place.
    fn swift(&self, recorded: &Value, value: &Value, is_session: bool) -> Value {
        let Some(fields) = value.as_object() else { return Value::Null };
        let filled = fields.iter().map(|(name, value)| {
            let is_text = value.is_number()
                && (!is_session || name.ends_with("Data") || ["policy", "workspacePolicy", "input", "newSources", "unadmitted"].contains(&name.as_str()));
            (library_mask(Path::new("{root}"), "", name), if is_text { texts(recorded, value) } else { clean(value.clone()) })
        });
        filled.collect::<Map<_, _>>().into()
    }
}

fn library_mask(root: &Path, run: &str, text: &str) -> String {
    let mut text = text.replace(root.to_str().unwrap(), "{root}");
    if !run.is_empty() {
        text = text.replace(run, "{run}");
    }
    text = replaced(&text, "dddddddd-dddddd-hhhh", "{run}");
    text = replaced(&text, "HHHHHHHH-HHHH-HHHH-HHHH-HHHHHHHHHHHH", "{uuid}");
    text = replaced(&text, "me.dddd-dd-dd-dddddd-before-secretary", "me.{time}-before-secretary");
    let file_contract = include_str!("../src/session/file_contract.txt");
    text = text.replace(text_of(&recorded()["contract"]), "{contract}").replace(&format!("\n{}", file_contract.trim_end()), "{file contract}");
    text.replace("/private{root}", "{root}")
}

fn text_of(value: &Value) -> &str {
    value.as_str().unwrap()
}

/// `d` a digit, `h` and `H` a hexadecimal one; every other letter stands for itself.
fn replaced(text: &str, pattern: &str, mask: &str) -> String {
    let fits = |at: usize| {
        let Some(part) = text.as_bytes().get(at..at + pattern.len()) else { return false };
        part.iter().zip(pattern.bytes()).all(|(byte, sign)| match sign {
            b'd' => byte.is_ascii_digit(),
            b'h' => byte.is_ascii_digit() || (b'a'..=b'f').contains(byte),
            b'H' => byte.is_ascii_digit() || (b'A'..=b'F').contains(byte),
            sign => *byte == sign,
        })
    };
    let (mut out, mut done) = (String::new(), 0);
    let mut at = 0;
    while at < text.len() {
        if fits(at) {
            out += &text[done..at];
            out += mask;
            at += pattern.len();
            done = at;
        } else {
            at += 1;
        }
    }
    out + &text[done..]
}

/// A report without its times: only the names of the stages stay.
fn clean(value: Value) -> Value {
    match value {
        Value::Array(items) => items.into_iter().map(clean).collect(),
        Value::Object(fields) => {
            let row = |(name, value): (String, Value)| {
                let value = match (name.as_str(), &value) {
                    ("timings_ms", Value::Object(times)) => {
                        let mut names: Vec<&String> = times.keys().collect();
                        names.sort();
                        json!(names)
                    }
                    ("started_at" | "finished_at" | "recorded_at", Value::String(_)) => json!("now"),
                    ("setAt", Value::String(at)) if at.starts_with(RECORDED) => json!("now"),
                    ("markedAt" | "setAt", Value::String(at)) if DateTime::parse_from_rfc3339(at).is_ok_and(|at| at > Utc::now() - TimeDelta::minutes(10)) => json!("now"),
                    _ => clean(value),
                };
                (name, value)
            };
            fields.into_iter().map(row).collect::<Map<_, _>>().into()
        }
        other => other,
    }
}

#[test]
fn sessions_that_swift_saved_are_read() {
    let recorded = recorded();
    let store = Store::at(format!("{}/tests/swift_sessions", env!("CARGO_MANIFEST_DIR")));
    let stored = recorded["stored"].as_object().unwrap();
    assert_eq!(stored.len(), 3);
    for (run, sha256) in stored {
        let whole = session::snapshot(&store, run).unwrap();
        let digest: String = Sha256::digest(whole.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(json!(digest), *sha256, "{run}");
    }
}

fn from_base64(text: &str) -> Vec<u8> {
    let value = |byte: u8| match byte {
        b'A'..=b'Z' => Some(byte - b'A'),
        b'a'..=b'z' => Some(byte - b'a' + 26),
        b'0'..=b'9' => Some(byte - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    };
    let mut bytes = Vec::new();
    for group in text.as_bytes().chunks(4) {
        let letters: Vec<usize> = group.iter().filter_map(|byte| value(*byte).map(usize::from)).collect();
        let bits = letters.iter().fold(0, |bits, letter| bits << 6 | letter) << (6 * (4 - letters.len()));
        bytes.extend((0..letters.len() - 1).map(|at| (bits >> (16 - 8 * at)) as u8));
    }
    bytes
}

/// Large, so it is read once.
fn recorded() -> &'static Value {
    static RECORDED: OnceLock<Value> = OnceLock::new();
    RECORDED.get_or_init(|| file("swift_session.json"))
}

fn file(name: &str) -> Value {
    serde_json::from_slice(&fs::read(format!("{}/tests/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap()
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_else(|| panic!("no text: {value}"))
}

fn texts(recorded: &Value, index: &Value) -> Value {
    recorded["texts"][index.as_u64().unwrap() as usize].clone()
}
