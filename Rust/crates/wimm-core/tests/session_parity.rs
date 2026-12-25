//! Repeats the commands of `swift_session.json` in invented workspaces and compares the answers, the files and the
//! sessions with what Swift's `SecretaryPacketFiles` gave, recorded before it was deleted. `session_differences.json`
//! holds what is otherwise on purpose: why, and Rust's value of each field that differs. `swift_sessions/` are the
//! files of three sessions as Swift saved them.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset, Local, SubsecRound, TimeDelta, TimeZone, Utc};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime};
use wimm_core::conversation::{self, Asker, Attempt, Execution, Tone};
use wimm_core::prepare::Refusal;
use wimm_core::session;
use wimm_core::Store;

mod support;
use support::{check, file, files, replaced, side_by_side, text, texts};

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
    let outcomes = cases.iter().zip(side_by_side(cases, |case| made(recorded, case))).flat_map(|(case, steps)| {
        let name = |at: usize| format!("{} #{at} {}", text(&case["name"]), text(&case["steps"][at]["step"]));
        steps.into_iter().enumerate().map(|(at, (ours, swift))| (name(at), ours, swift)).collect::<Vec<_>>()
    });
    check("session_differences.json", outcomes);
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
        "document":library.root.join("docs/me.md"), "cli":"/cli", "source_kb":64, "context_kb":96, "packet_only":false,
        "samples":[], "unread_pending":true, "excluded":[], "retry_unfinished":false, "max_sources":null, "admit_images":false,
    });
    let manifest: Value = serde_json::from_str(&session::prepare(&library.store, &serde_json::from_value(asked).unwrap(), created, TAG).unwrap()).unwrap();
    let done: Vec<Value> = manifest["source_ids"].as_array().unwrap().iter().map(|id| json!({"source":id, "reason":"Повтор."})).collect();
    let asked = json!({"run":manifest["run_id"], "response":json!({"done_no_additions":done}).to_string(), "dry_run":false});
    let answer = session::apply(&library.store, &serde_json::from_value(asked).unwrap(), Utc::now().with_timezone(&library.zone)).unwrap();
    assert!(serde_json::from_str::<Value>(&answer.report).unwrap()["committed"] == true, "{}", answer.report);
    let log = fs::read_to_string(library.root.join("secretary/change_log.md")).unwrap();
    assert!(log.contains("2026-07-02T00:30:00+02:00"), "{log}");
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
        // Of what a model was asked Swift's stand-in wrote nothing, and a second round had another file.
        for side in [&mut ours, &mut swift] {
            let asked = ["request.json", "system.md", "mcp.json", "output-schema.json", "provider-response.sse", "transcript.jsonl", "execution-2.json"];
            let is_kept = |path: &String| !path.contains("-{uuid}/") || !path.contains("/round-2/") && !asked.iter().any(|name| path.ends_with(name));
            side["changed"].as_object_mut().unwrap().retain(|path, _| is_kept(path));
        }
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
            refused = answer["refused"].clone();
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

/// A model that gives the step's answers.
struct Invented<'a> {
    step: &'a Value,
    prompts: Vec<String>,
}

impl Asker for Invented<'_> {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        let saved = |name: &str| fs::read_to_string(attempt.folder.join(name)).unwrap();
        assert!(saved("execution.json").contains("No answer was recorded"));
        let wire = json!(attempt.wire);
        let prompt = match wire["http"]["body"].as_str() {
            Some(body) => serde_json::from_str::<Value>(body).unwrap()["messages"][0]["content"].clone(),
            None => wire["process"]["stdin"].clone(),
        };
        self.prompts.push(text(&prompt).into());
        let round = self.prompts.len();
        let nth = |name: &str| { let all = self.step[name].as_array().unwrap(); &all[round.min(all.len()) - 1] };
        serde_json::from_value(json!({
            "exitStatus":0, "isError":false, "finalText":nth("bodies"), "costUSD":nth("costs"), "tokensIn":100 * round, "tokensOut":7,
            "model":"claude-fixture", "executor":self.step["executor"],
        })).unwrap()
    }

    fn is_private(&self) -> bool {
        false
    }

    fn is_cancelled(&self) -> bool {
        false
    }

    fn tell(&mut self, _: Tone, _: String) {}

    fn began(&mut self, _: &str, _: &Path) {}
}

struct Library {
    _dir: tempfile::TempDir,
    root: PathBuf,
    store: Store,
    run: String,
    zone: FixedOffset,
    /// Of every step: two that come one after the other can fall into two seconds.
    now: DateTime<FixedOffset>,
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
            _dir: dir, store: Store::at(&root), root, run: String::new(), zone, now: Utc::now().trunc_subsecs(0).with_timezone(&zone), known: BTreeMap::new(),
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
        let now = self.now;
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
                    "document":self.root.join("docs/me.md"), "cli":"/invented/cli", "source_kb":step["source_kb"],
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
            "apply" => self.apply(text(&step["response"]), step["dry_run"] == true).map(parsed),
            _ => self.send(step),
        }
    }

    fn apply(&self, response: &str, dry_run: bool) -> Result<String, String> {
        let asked = json!({"run":self.run, "response":response, "dry_run":dry_run});
        let answer = session::apply(&self.store, &serde_json::from_value(asked).unwrap(), self.now)?;
        // Only of a pass that was made now, not of one that was made before.
        let report: Value = serde_json::from_str(&answer.report).unwrap();
        assert_eq!(answer.record.is_some(), report["committed"] == true && report["timings_ms"].get("session_save").is_some());
        Ok(answer.report)
    }

    /// Asks an invented model.
    fn send(&mut self, step: &Value) -> Result<Value, String> {
        let asked = json!({
            "run":self.run, "send":step["preview"] != true, "commit":step["commit"],
            "model":{"executor":step["executor"], "program":"/invented/agent", "model":"claude-fixture", "effort":"low", "budget":step["budget"].as_f64().unwrap_or(1.0), "prices":null},
        });
        let lock = self.root.join("secretary/runs/.lock");
        let is_locked = lock.exists();
        let mut model = Invented { step, prompts: Vec::new() };
        let answer = conversation::session(&self.store, &serde_json::from_value(asked).unwrap(), self.now, &mut model);
        assert_eq!(lock.exists(), is_locked);
        self.prompts = model.prompts;
        let mut report: Value = serde_json::from_str(text(&answer?["report"])).unwrap();
        for name in ["run_id", "response_format", "model", "effort", "order", "prompt_bytes", "sent", "response", "execution"] {
            report.as_object_mut().unwrap().remove(name);
        }
        Ok(report)
    }

    // MARK: - What is compared

    fn files(&self) -> BTreeMap<String, Vec<u8>> {
        files(&self.root, |name| !name.contains("SecretarySessionArchive") && !name.ends_with(".lock") && !name.contains("RecallCache"))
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
        let is_report = ["run.json", "apply-report.json", "validation.json", "execution.json", "marks.json"].contains(&name) || path.contains(".timings/");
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
