//! Repeats the secretary passes of `swift_passes.json` in invented workspaces with the same answers of an invented
//! model, and compares what is asked, what is told and what lies on disk with Swift's `SecretaryDispatcher`, recorded
//! before it was replaced. `pass_differences.json` holds what is otherwise on purpose.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset, TimeDelta};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};
use wimm_core::conversation::{self, Asker, Attempt, Execution, Tone};
use wimm_core::prepare::Refusal;
use wimm_core::Store;

mod support;
use support::{check, file, files, replaced, side_by_side, text, texts};

#[test]
fn what_a_pass_asks_and_leaves_matches_swift() {
    let recorded = &file("swift_passes.json");
    let cases = recorded["cases"].as_array().unwrap();
    assert!(cases.len() > 90);
    let outcomes = cases.iter().zip(side_by_side(cases, |case| made(recorded, case))).flat_map(|(case, steps)| {
        steps.into_iter().enumerate().map(|(at, (ours, swift))| (format!("{} #{at}", text(&case["name"])), ours, swift)).collect::<Vec<_>>()
    });
    check("pass_differences.json", outcomes);
}

/// Each step's outcome: Rust's and Swift's.
fn made(recorded: &Value, case: &Value) -> Vec<(Value, Value)> {
    let mut library = Library::of(recorded, case);
    let mut outcomes = Vec::new();
    for (at, step) in case["steps"].as_array().unwrap().iter().enumerate() {
        if step["step"] == "write" {
            write(&library.root, &step["files"]);
            library.known = library.files();
            continue;
        }
        let mut model = Invented { root: &library.root, answers: step["answers"].as_array().unwrap(), asked: Vec::new(), events: Vec::new(), run: String::new() };
        let asked = json!({
            "document":library.root.join("docs/me.md"), "source_kb":step["source_kb"], "seconds":3600, "send":true,
            "model":{"executor":step["executor"], "program":"/invented/agent", "model":step["model"], "effort":step["effort"], "budget":step["budget"], "prices":null},
        });
        let answer = conversation::pass(&library.store, &serde_json::from_value(asked).unwrap(), library.now, &format!("abc{at}"), &mut model);
        let refused = answer.err().map(|refusal| match refusal {
            Refusal::Because(reason) => reason,
            // Said by the caller.
            Refusal::Nothing => "Nothing is waiting for the secretary: no open comment threads and no new or changed notes.".into(),
            other => format!("{other:?}"),
        });
        let (asked, events, run) = (model.asked, model.events, model.run);
        let ours = json!({"asked":asked, "events":events, "refused":refused, "changed":library.changes()});
        let ours = compared(masked_in(ours, &|text| library.masked(text, &run)));

        let mut asked = step["answer"]["asked"].clone();
        for one in asked.as_array_mut().into_iter().flatten() {
            for name in ["prompt", "system"] {
                one[name] = texts(recorded, &one[name]);
            }
        }
        let changed = step["changed"].as_object().unwrap().iter().map(|(name, value)| (name.clone(), if value.is_number() { texts(recorded, value) } else { value.clone() }));
        let or_none = |value: Value| if value.is_null() { json!([]) } else { value };
        let swift = json!({"asked":or_none(asked), "events":or_none(step["answer"]["events"].clone()), "refused":step["refused"], "changed":changed.collect::<Map<_, _>>()});
        outcomes.push((ours, compared(masked_in(swift, &|text| library.masked(text, "")))));
    }
    outcomes
}

/// What is compared: texts of JSON by their values, and without what says nothing of the pass.
fn compared(mut outcome: Value) -> Value {
    let changed = outcome["changed"].as_object_mut().unwrap();
    // The copy of the registry is compared in `session_parity`; without anything applied Rust makes none.
    changed.retain(|path, _| !path.ends_with(".lzfse"));
    for (path, content) in changed.iter_mut() {
        if path.ends_with("execution.json") || path.ends_with("run.json") || path.contains("packet-validation") || path.ends_with("packet-edit-report.json") {
            *content = parsed(content.take());
        }
        if path.ends_with("packet-execution.json") {
            // The stand-in of Swift's model did not say who answered.
            content[0].as_object_mut().unwrap().remove("executor");
        }
        if path.ends_with("run.json") {
            // Swift's sentence about the file that an agent with tools writes.
            content["findings"].as_array_mut().into_iter().for_each(|findings| findings.retain(|finding| finding != "The agent wrote no result.json."));
        }
    }
    let findings: Vec<String> = changed.iter().find(|(path, _)| path.ends_with("run.json")).map(|(_, run)| run["findings"].as_array().into_iter().flatten().map(|finding| text(finding).to_string()).collect()).unwrap_or_default();
    // Swift's dispatcher told these; now it is the caller, out of the record. Why a pass failed stands in the record as well.
    let is_of_the_caller = |event: &Value| {
        let line = text(&event[1]);
        ["run {run}: ", "Wimm bookkeeping: ", "Pass applied a batch; ", "packet blocked: ", "packet reply rejected as a whole: ", "The agent wrote no result.json.", "time ", "succeeded", "incomplete", "failed", "cancelled"].iter().any(|start| line.starts_with(start)) || findings.iter().any(|finding| finding == line)
    };
    outcome["events"].as_array_mut().unwrap().retain(|event| !is_of_the_caller(event));
    outcome
}

/// JSON in a text, and in the texts within it; a path of the recording's library as that of ours.
fn parsed(value: Value) -> Value {
    match value {
        Value::String(text) if text.starts_with('{') => {
            let lines: Result<Vec<Value>, _> = text.lines().map(serde_json::from_str).collect();
            lines.map_or(json!(text), |lines| lines.into_iter().map(parsed).collect())
        }
        Value::String(text) => match text.split_once("/pass-") {
            Some((before, rest)) if before.starts_with("/private/var/") => json!(format!("{{root}}{}", &rest[36..])),
            _ => json!(text),
        },
        Value::Array(items) => items.into_iter().map(parsed).collect(),
        Value::Object(fields) => fields.into_iter().map(|(name, value)| (name, parsed(value))).collect::<Map<_, _>>().into(),
        Value::Number(number) => json!(number.as_f64()),
        other => other,
    }
}

struct Invented<'a> {
    root: &'a Path,
    answers: &'a [Value],
    asked: Vec<Value>,
    events: Vec<Value>,
    run: String,
}

impl Asker for Invented<'_> {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        let saved = |name: &str| fs::read_to_string(attempt.folder.join(name)).unwrap();
        assert!(saved("execution.json").contains("No answer was recorded"));
        let wire = &json!(attempt.wire)["process"];
        self.asked.push(json!({
            "prompt":wire["stdin"], "system":saved("system.md"), "arguments":wire["arguments"], "cwd":wire["cwd"], "folder":attempt.folder, "seconds":wire["seconds"],
        }));
        let answer = &self.answers[self.asked.len() - 1];
        write(self.root, &answer["write"]);
        let is_known = !answer["tokens"].is_null();
        serde_json::from_value(json!({
            "exitStatus":answer["exit"], "isError":!answer["error"].is_null(), "finalText":answer["text"], "costUSD":answer["cost"], "tokensIn":answer["tokens"],
            "tokensOut":is_known.then_some(7), "turns":1, "sessionID":answer["session"], "model":"claude-fixture", "error":answer["error"], "executor":wire_executor(wire),
        })).unwrap()
    }

    fn is_private(&self) -> bool {
        false
    }

    fn is_cancelled(&self) -> bool {
        false
    }

    fn tell(&mut self, kind: Tone, text: String) {
        self.events.push(json!([kind, text]));
    }

    fn began(&mut self, run: &str, folder: &Path) {
        assert!(folder.ends_with(run) && folder.join("run.json").exists());
        self.run = run.into();
    }
}

fn wire_executor(wire: &Value) -> &str {
    if wire["arguments"][0] == "exec" { "codex" } else { "claude-code" }
}

fn write(root: &Path, files: &Value) {
    for (path, content) in files.as_object().unwrap() {
        let path = root.join(path);
        match content {
            Value::Null => fs::remove_file(path).unwrap(),
            content => {
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(path, text(content).replace("{pid}", &std::process::id().to_string())).unwrap();
            }
        }
    }
}

fn masked_in(value: Value, mask: &impl Fn(&str) -> String) -> Value {
    match value {
        Value::String(text) => json!(mask(&text)),
        Value::Array(items) => items.into_iter().map(|item| masked_in(item, mask)).collect(),
        Value::Object(fields) => fields.into_iter().map(|(name, value)| (mask(&name), masked_in(value, mask))).collect::<Map<_, _>>().into(),
        other => other,
    }
}

struct Library {
    _dir: tempfile::TempDir,
    root: PathBuf,
    store: Store,
    now: DateTime<FixedOffset>,
    known: BTreeMap<String, Vec<u8>>,
}

impl Library {
    fn of(recorded: &Value, case: &Value) -> Library {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        for folder in ["recordings", "docs", "Trash", "AgentState", "secretary/protocol", "secretary/runs"] {
            fs::create_dir_all(root.join(folder)).unwrap();
        }
        for (path, index) in case["files"].as_object().unwrap() {
            let file = root.join(path);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(&file, text(&texts(recorded, index))).unwrap();
            if path.starts_with("recordings/") {
                let number: u64 = path.chars().filter(char::is_ascii_digit).collect::<String>().parse().unwrap();
                let at = SystemTime::UNIX_EPOCH + Duration::from_secs(1_798_000_000 + number);
                fs::File::options().write(true).open(file).unwrap().set_modified(at).unwrap();
            }
        }
        let zone = FixedOffset::east_opt(case["utc_offset"].as_i64().unwrap() as i32).unwrap();
        let now = DateTime::from_timestamp_millis(recorded["created"].as_i64().unwrap()).unwrap().with_timezone(&zone);
        let mut library = Library { _dir: dir, store: Store::at(&root), root, now, known: BTreeMap::new() };
        library.known = library.files();
        library
    }

    fn files(&self) -> BTreeMap<String, Vec<u8>> {
        files(&self.root, |name| !name.ends_with(".lock") && !name.contains("RecallCache") && !is_of_the_request(name))
    }

    fn masked(&self, text: &str, run: &str) -> String {
        let root = self.root.to_str().unwrap();
        let mut text = text.replace(&format!("/private{root}"), "{root}").replace(root, "{root}");
        if !run.is_empty() {
            text = text.replace(run, "{run}");
        }
        // A run before this one.
        while let Some(at) = text.find("20261225-") {
            text.replace_range(at..at + 20, "{earlier}");
        }
        text = replaced(&text, "dddd-dd-ddTdd:dd:dd+01:00 · {", "{time} · {");
        text = replaced(&text, "me.dddd-dd-dd-dddddd-before-secretary", "me.{time}-before-secretary");
        replaced(&text, "\"at\":\"dddd-dd-ddTdd:dd:ddZ\"", "\"at\":\"now\"")
    }

    /// What the step changed, by path; a file that is gone is `null`.
    fn changes(&mut self) -> Value {
        let now = self.files();
        let mut changes = Map::new();
        for path in self.known.keys().chain(now.keys()).filter(|path| self.known.get(*path) != now.get(*path)) {
            let is_report = ["run.json", "marks.json"].iter().any(|name| path.ends_with(name));
            let content = now.get(path).map_or(Value::Null, |bytes| match (std::str::from_utf8(bytes), serde_json::from_slice(bytes)) {
                (Ok(_), Ok(report)) if is_report => clean(report, self.now - TimeDelta::seconds(2)),
                (Ok(content), _) => json!(content),
                (Err(_), _) => json!(bytes),
            });
            changes.insert(path.clone(), content);
        }
        self.known = now;
        changes.into()
    }
}

/// Swift's stand-in wrote none of them.
fn is_of_the_request(name: &str) -> bool {
    name.contains("/packet-") && ["system.md", "mcp.json", "transcript.jsonl"].iter().any(|file| name.ends_with(file))
}

/// Without the times of the pass.
fn clean(value: Value, began: DateTime<FixedOffset>) -> Value {
    match value {
        Value::Array(items) => items.into_iter().map(|item| clean(item, began)).collect(),
        Value::Object(fields) => {
            let row = |(name, value): (String, Value)| {
                let is_now = || value.as_str().and_then(|at| DateTime::parse_from_rfc3339(at).ok()).is_some_and(|at| at > began);
                let value = match name.as_str() {
                    "started_at" | "finished_at" => json!("now"),
                    "markedAt" | "setAt" if is_now() => json!("now"),
                    _ => clean(value, began),
                };
                (name, value)
            };
            fields.into_iter().filter(|(name, _)| name != "timings_ms").map(row).collect::<Map<_, _>>().into()
        }
        other => other,
    }
}
