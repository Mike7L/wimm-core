//! Repeats the answers to comments of `swift_comments.json` in invented workspaces, with an invented agent that does the
//! same there, and compares what it is given, what is told and what lies on disk with Swift's `SecretaryDispatcher`,
//! recorded before it was replaced. `comments_differences.json` holds what is otherwise on purpose.
#![cfg(target_os = "macos")]
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use wimm_core::conversation::{self, Asker, Attempt, Execution, Tone};
use wimm_core::prepare::Refusal;
use wimm_core::{review, Store};

mod support;
use support::{check, file, files, masked_in, side_by_side, text};

const NOW: &str = "2026-12-24T10:00:00+01:00";

#[test]
fn what_an_answer_to_comments_asks_and_leaves_matches_swift() {
    let recorded = file("swift_comments.json");
    let cases = recorded["cases"].as_array().unwrap();
    assert!(cases.len() > 30);
    check("comments_differences.json", cases.iter().zip(side_by_side(cases, made)).map(|(case, (ours, swift))| (text(&case["name"]).to_string(), ours, swift)));
}

fn made(case: &Value) -> (Value, Value) {
    let dir = tempfile::tempdir().unwrap();
    let root = fs::canonicalize(dir.path()).unwrap();
    for folder in ["docs", "secretary/runs", "AgentState"] {
        fs::create_dir_all(root.join(folder)).unwrap();
    }
    for (path, content) in case["files"].as_object().unwrap() {
        put(&root.join(path), text(content));
    }
    if case["is_repository"] == true {
        for arguments in [&["init", "-q"][..], &["add", "-A"], &["-c", "user.name=x", "-c", "user.email=x", "commit", "-q", "-m", "x"]] {
            assert!(Command::new("/usr/bin/git").arg("-C").arg(&root).args(arguments).status().unwrap().success());
        }
    }
    let known = kept(&root);
    let environment = json!({"WIMM_MCP_PAGE_LIMIT":"20", "WIMM_MCP_TOOLS":"search_notes,get_note,recent_notes,secretary_review_document", "WIMM_BASE_DIR":root});
    let asked = |send: bool| {
        serde_json::from_value(json!({
            "document":root.join("docs/me.md"), "cli":"/invented/WimmCLI", "environment":environment, "seconds":1200, "turns":case["turns"], "send":send,
            "model":{"executor":case["executor"], "program":"/invented/agent", "model":case["model"], "effort":case["effort"], "budget":case["budget"], "prices":null},
        })).unwrap()
    };
    let (store, now) = (Store::at(&root), NOW.parse().unwrap());
    let mut agent = Invented { root: &root, case, run: String::new(), asked: Value::Null, events: Vec::new() };
    let mask = |text: &str| text.replace("20261224-100000-abcd", "{id}").replace(root.to_str().unwrap(), "{root}").replace(NOW, "{created}");

    let preview = conversation::comments(&store, &asked(false), now, "abcd", &mut agent);
    assert!(kept(&root) == known && agent.asked.is_null() && agent.events.is_empty());
    let answer = conversation::comments(&store, &asked(true), now, "abcd", &mut agent);
    if case["nothing"] == true {
        assert!(matches!((preview, answer), (Err(Refusal::Nothing), Err(Refusal::Nothing))));
        return (Value::Null, Value::Null);
    }
    let (preview, answer) = (preview.unwrap()["comments"].take(), answer.unwrap());
    let mut ours = agent.asked;
    ours["events"] = json!(agent.events);
    let run = root.join("secretary/runs").join(&agent.run);
    let record: Value = serde_json::from_slice(&fs::read(run.join("run.json")).unwrap()).unwrap();
    assert_eq!(record, answer["record"]);
    ours["record"] = record;
    let left = kept(&root).into_iter().filter(|(path, bytes)| known.get(path) != Some(bytes) && !path.ends_with("run.json"));
    ours["left"] = left.map(|(path, bytes)| (path, json!(String::from_utf8(bytes).unwrap()))).collect::<Map<_, _>>().into();
    // What would go out is what goes out, but for the log and the copy of a run that there is not yet.
    assert_eq!(preview["task"], ours["left"][format!("secretary/runs/{}/task.md", agent.run)]);
    if case["executor"] != "codex" {
        assert_eq!(preview["command"], ours["command"]);
    }
    assert!(!root.join("secretary/runs/.lock").exists());

    let mut swift = json!({});
    for name in ["mcp", "command", "prompt", "events", "record", "left"] {
        swift[name] = case[name].clone();
    }
    (compared(masked_in(ours, &mask)), compared(swift))
}

/// Without the times, and texts of JSON by their values.
fn compared(mut outcome: Value) -> Value {
    let record = outcome["record"].as_object_mut().unwrap();
    for name in ["started_at", "finished_at", "timings_ms", "backup"] {
        assert!(record.remove(name).is_some(), "{name}");
    }
    // Told by the caller, out of the record.
    let findings: Vec<Value> = record["findings"].as_array().unwrap().clone();
    outcome["events"].as_array_mut().unwrap().retain(|event| {
        let line = text(&event[1]);
        !findings.contains(&event[1]) && !["time ", "succeeded", "failed"].iter().any(|start| line.starts_with(start))
    });
    let left = outcome["left"].as_object_mut().unwrap();
    // The copy of the document has the time in its name.
    let copies: Vec<String> = left.keys().filter(|path| path.starts_with("docs/.backups/")).cloned().collect();
    assert_eq!(copies.len(), 1);
    let copy = left.remove(&copies[0]).unwrap();
    left.insert("the copy".into(), copy);
    // The log of events is the caller's, and Swift's invented agent was given its settings otherwise.
    left.retain(|path, _| !path.ends_with("transcript.jsonl") && !path.ends_with("/mcp.json") && !path.starts_with("logs/"));
    for (_, log) in left.iter_mut().filter(|(path, _)| path.ends_with(".jsonl.review")) {
        *log = text(log).lines().map(|line| serde_json::from_str::<Value>(line).unwrap_or_else(|_| json!(line))).collect();
    }
    let name = copies[0].rsplit('/').next().unwrap().to_string();
    let parsed = |text: &str| serde_json::from_str::<Value>(text).unwrap_or_else(|_| json!(text));
    if let Some(mcp) = outcome["mcp"].as_str().map(parsed) {
        outcome["mcp"] = mcp;
        let env = &mut outcome["mcp"]["mcpServers"]["wimm"]["env"];
        env["WIMM_SECRETARY_REVIEW"] = parsed(text(&env["WIMM_SECRETARY_REVIEW"]));
    }
    masked_in(outcome, &|text| text.replace(&name, "{copy}").replace(r"\\/", "/").replace("run {id}: ", "").replace("2026-12-25", "2026-12-24"))
}

fn kept(root: &Path) -> BTreeMap<String, Vec<u8>> {
    files(root, |path| !path.starts_with(".git/"))
}

fn put(path: &PathBuf, content: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, content).unwrap();
}

struct Invented<'a> {
    root: &'a Path,
    case: &'a Value,
    run: String,
    asked: Value,
    events: Vec<Value>,
}

impl Asker for Invented<'_> {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        let wire = &json!(attempt.wire)["process"];
        assert_eq!((&wire["cwd"], &wire["seconds"], &wire["program"]), (&json!(self.root), &json!(1200), &json!("/invented/agent")));
        assert!(attempt.folder.ends_with(&self.run) && self.root.join("secretary/runs/.lock").exists());
        let command: Vec<Value> = [wire["program"].clone()].into_iter().chain(wire["arguments"].as_array().unwrap().iter().cloned()).collect();
        let mcp = fs::read_to_string(attempt.folder.join("mcp.json")).ok();
        // What a program reads out of the settings it is given.
        let review = match &mcp {
            Some(mcp) => text(&serde_json::from_str::<Value>(mcp).unwrap()["mcpServers"]["wimm"]["env"]["WIMM_SECRETARY_REVIEW"]).to_string(),
            None => {
                let settings = command.iter().find_map(|argument| text(argument).split_once("WIMM_SECRETARY_REVIEW=")).unwrap().1;
                serde_json::from_str(&settings[..=settings.find("\"}").unwrap() + 2].replace("\"}\"", "\"}\"")).unwrap()
            }
        };
        self.asked = json!({"mcp":mcp, "command":command, "prompt":wire["stdin"]});
        let log = self.root.join(format!("AgentState/SecretaryReads/{}.jsonl", self.run));
        for step in self.case["steps"].as_array().unwrap() {
            let at = |path: &String| self.root.join(path.replace("{run}", &format!("secretary/runs/{}", self.run)));
            for (path, content) in step["write"].as_object().unwrap() {
                match content {
                    Value::Null => fs::remove_file(at(path)).unwrap(),
                    content => put(&at(path), text(content)),
                }
            }
            for (path, more) in step["append"].as_object().unwrap() {
                put(&at(path), &(fs::read_to_string(at(path)).unwrap_or_default() + text(more)));
            }
            if step["reads"] != "" {
                put(&log, text(&step["reads"]));
            }
            if let Some(asked) = step["review"].as_i64() {
                let context = review::Context::parse(&review).unwrap();
                let mut page = asked.max(0);
                while review::review(&context, page).is_ok_and(|told| !told.contains("Document unchanged")) && asked < 0 {
                    page += 1;
                }
            }
        }
        serde_json::from_value(self.case["execution"].clone()).unwrap()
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
        assert!(folder.ends_with(run) && folder.join("run.json").exists() && folder.join("task.md").exists());
        self.run = run.into();
    }
}
