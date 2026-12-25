//! The answer to the open comments of a document, by an agent with tools: Claude Code or Codex, in the workspace. It
//! gets a task as a file, edits the document itself and answers with `wimm-cli comments`; `result.json` is its own
//! account. Afterwards Wimm checks what it can check without a model. Nothing the agent did is undone.
//!
//! What Swift did, recorded before this replaced it, is in `tests/swift_comments.json`.
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, TimeDelta};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::coverage::{self, review_context, review_log};
use super::others::Before;
use super::pass::{finished, save};
use super::reader::{one_line, Reader, LAST_MESSAGE};
use super::{folder, toml, write, Asker, Attempt, Executor, Model, Tone, Wire};
use crate::comments::{answered, threads, Thread};
use crate::document::sorted;
use crate::marks;
use crate::mcp::{READ_LOG_ENV, REVIEW_ENV};
use crate::open_items;
use crate::prepare::{bytes, bytes_if_any, Refusal};
use crate::registry_edit::pretty;
use crate::session::{comments_file, name_in, stages::Stages};
use crate::workspace::{back_up, run_id, stamp, RunLock, Workspace};
use crate::Store;

/// Of Wimm's tools the agent may only read; the marks and the registry are Wimm's.
const TOOLS: [&str; 4] = ["search_notes", "get_note", "recent_notes", "secretary_review_document"];
/// Claude counts one turn for each tool: this stops an agent that goes round in circles, it is no budget.
const TURNS: u32 = 100;
/// Every other tool's description would go along in every turn. `Skill` alone lists every skill that is installed.
const BUILT_IN: &str = "Read,Edit,Write,Grep,Glob,Bash";
/// Denied though the shell is open: network, privilege, destruction and publishing.
const DENIED: [&str; 14] = [
    "Bash(curl *)", "Bash(wget *)", "Bash(ssh *)", "Bash(scp *)", "Bash(nc *)", "Bash(sudo *)", "Bash(rm -rf *)", "Bash(rm -fr *)",
    "Bash(git push *)", "Bash(git commit *)", "Bash(git reset *)", "Bash(git checkout *)", "Bash(open *)", "Bash(osascript *)",
];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Comments {
    document: PathBuf,
    /// The Wimm CLI that the agent calls, for `comments` and as its MCP server.
    cli: PathBuf,
    /// Of the MCP server.
    environment: BTreeMap<String, String>,
    /// For the whole run.
    seconds: u64,
    turns: Option<u32>,
    /// `false`: only the task and the command. Nothing is written.
    send: bool,
    pub(super) model: Model,
}

/// After `Ok` a run has its record, whatever became of it.
pub fn comments(store: &Store, asked: &Comments, now: DateTime<FixedOffset>, tag: &str, asker: &mut dyn Asker) -> Result<Value, Refusal> {
    let mut stages = Stages::new("comments");
    asked.model.check()?;
    if asked.model.executor == Executor::ClaudeApi {
        return Err("Comments need an agent with tools.".to_string().into());
    }
    let workspace = Workspace::of(&asked.document)?;
    let run = run_id(now, tag);
    let _lock = if asked.send { Some(RunLock::acquire(&workspace.runs(), &run)?) } else { None };
    let name = name_in(&workspace, &asked.document);
    let mut open = threads(&bytes_if_any(&comments_file(&workspace))?, &name);
    open.retain(Thread::is_open);
    if open.is_empty() {
        return Err(Refusal::Nothing);
    }
    let place = workspace.runs().join(&run);
    let task = Task { run: &run, name: &name, threads: &open, cli: &asked.cli, workspace: &workspace, document: &asked.document };
    let log = marks::directory(store).join(format!("SecretaryReads/{run}.jsonl"));
    let mut agent = Agent { asked, root: &workspace.root, folder: &place, log: &log, backup: None };
    if !asked.send {
        let command: Vec<String> = [asked.model.program()?.to_string_lossy().into_owned()].into_iter().chain(agent.arguments()).collect();
        return Ok(json!({"comments":{"task":task.text(now), "root":workspace.root, "command":command}}));
    }

    folder(place.clone())?;
    if managed_protocol(&workspace.root).is_some() {
        let text = bytes(&asked.document)?;
        context(&place, &task, &String::from_utf8_lossy(&text))?;
    }
    write(&place.join("task.md"), &task.text(now))?;
    let before = bytes(&asked.document)?;
    let backup = back_up(&asked.document, &before, &workspace.root, now)
        .map_err(|error| format!("The document could not be copied first ({error}); nothing was started."))?;
    agent.backup = Some(workspace.root.join(&backup));
    let mut record = json!({
        "id":run, "kind":"comments", "doc":name, "workflow":"agent", "executor":asked.model.executor, "model":asked.model.model,
        "thread_ids":open.iter().map(|thread| &thread.id).collect::<Vec<_>>(), "findings":[], "started_at":stamp(now), "backup":backup,
    });
    save(&mut record, &place)?;
    let others = Before::of(&workspace.root);
    asker.began(&run, &place);
    asker.tell(Tone::Info, format!("{} thread(s), backup {backup}", open.len()));
    for old in [log.clone(), review_log(&log)] {
        match fs::remove_file(&old) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(format!("{} could not be removed ({error}).", old.display()).into()),
            _ => {}
        }
    }
    let attempt = agent.attempt(store)?;
    stages.mark("setup");
    let told = asker.ask(attempt);
    stages.mark("model_agent");

    let (result, unreadable) = match read_result(&place.join("result.json")) {
        Ok(result) => (Some(result), None),
        Err(reason) => (None, Some(reason)),
    };
    let mut findings: Vec<String> = unreadable.into_iter().collect();
    findings.extend(unanswered(&workspace, &others, &open, result.as_ref()));
    findings.extend(others.findings(&workspace.root));
    let checks = result.iter().flat_map(|result| result.checks.iter().flatten()).filter(|check| check.ok == Some(false));
    findings.extend(checks.map(|check| {
        format!("Agent check failed: {}{}.", check.name, check.detail.as_ref().map(|detail| format!(" — {detail}")).unwrap_or_default())
    }));
    findings.extend(coverage::findings(&asked.document, &before, &log));
    stages.mark("verification");

    let is_answered = told.problem().is_none() && !asker.is_cancelled();
    // The agent opens a matter with a `**[D]**` and may erase a marker: Wimm gives the numbers and keeps the journal.
    if is_answered && findings.is_empty() {
        match number(asked, &before, &run, now + TimeDelta::from_std(stages.age()).unwrap_or_default(), tag) {
            Ok(items) if !items.opened.is_empty() || !items.vanished.is_empty() => {
                let list = |numbers: &[i64]| numbers.iter().map(|number| format!("D{number}")).collect::<Vec<_>>().join(", ");
                asker.tell(Tone::Info, format!("open items: numbered {}; erased without a source {}", list(&items.opened), list(&items.vanished)));
            }
            Ok(_) => {}
            Err(reason) => findings.push(format!("Open-item markers were not settled: {reason}")),
        }
    }
    let (outcome, error) = match told.problem() {
        _ if asker.is_cancelled() => ("cancelled", Some("Cancelled".into())),
        Some(problem) => ("failed", Some(problem)),
        None if !findings.is_empty() => ("failed", None),
        None => ("succeeded", None),
    };
    stages.mark("wrap_up");
    record["result"] = json!(result);
    record["findings"] = json!(findings);
    finished(&mut record, &told, outcome, error, &stages, now);
    if let Err(reason) = save(&mut record, &place) {
        record["findings"].as_array_mut().into_iter().for_each(|findings| findings.push(json!(reason)));
    }
    Ok(json!({"record":record}))
}

fn number(asked: &Comments, before: &[u8], run: &str, now: DateTime<FixedOffset>, tag: &str) -> Result<open_items::Numbered, String> {
    let previous = String::from_utf8_lossy(before).into_owned();
    open_items::number_document(&open_items::Request::after(asked.document.clone(), previous, run.into()), now, tag)
}

// MARK: - The agent

struct Agent<'a> {
    asked: &'a Comments,
    root: &'a Path,
    /// The run's.
    folder: &'a Path,
    /// Which notes the agent has read.
    log: &'a Path,
    /// The document before the run.
    backup: Option<PathBuf>,
}

impl Agent<'_> {
    /// Of its MCP server, which writes down what it gave out, outside the folder that the agent may change.
    fn environment(&self) -> BTreeMap<String, String> {
        let mut environment = self.asked.environment.clone();
        environment.insert(READ_LOG_ENV.into(), text(self.log));
        if let Some(backup) = &self.backup {
            environment.insert(REVIEW_ENV.into(), review_context(&self.asked.document, backup, self.log));
        }
        environment
    }

    fn arguments(&self) -> Vec<String> {
        let (model, asked) = (&self.asked.model, self.asked);
        let list = |arguments: &[&str]| arguments.iter().map(|argument| argument.to_string()).collect::<Vec<_>>();
        let given = |value: &Option<String>| value.clone().filter(|value| !value.is_empty());
        if model.executor == Executor::Codex {
            let mut arguments = list(&[
                // The user's own settings bring plugins, and a hook that opens another app.
                "exec", "--json", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check", "-s", "workspace-write",
                "-C", &text(self.root), "-o", &text(&self.folder.join(LAST_MESSAGE)),
            ]);
            arguments.extend(given(&model.model).into_iter().flat_map(|model| ["-m".into(), model]));
            let environment: Vec<String> = self.environment().iter().map(|(name, value)| format!("{name}={}", toml(value))).collect();
            let settings = given(&model.effort).map(|effort| format!("model_reasoning_effort={}", toml(&effort))).into_iter().chain([
                format!("mcp_servers.wimm.command={}", toml(&text(&asked.cli))),
                "mcp_servers.wimm.args=[\"mcp\"]".into(),
                format!("mcp_servers.wimm.enabled_tools=[{}]", TOOLS.map(toml).join(",")),
                format!("mcp_servers.wimm.env={{{}}}", environment.join(",")),
                // `exec` never asks; without this every call is refused.
                "mcp_servers.wimm.default_tools_approval_mode=\"approve\"".into(),
            ]);
            arguments.extend(settings.flat_map(|setting| ["-c".to_string(), setting]));
            arguments.push("-".into());
            return arguments;
        }
        let mut arguments = list(&[
            "-p", "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk",
            "--mcp-config", &text(&self.folder.join("mcp.json")), "--strict-mcp-config", "--max-budget-usd", &format!("{:.2}", model.budget),
        ]);
        arguments.extend(given(&model.model).into_iter().flat_map(|model| ["--model".into(), model]));
        arguments.extend(["--max-turns".into(), asked.turns.unwrap_or(TURNS).to_string()]);
        arguments.extend(given(&model.effort).into_iter().flat_map(|effort| ["--effort".into(), effort]));
        arguments.extend(list(&["--tools", BUILT_IN, "--disallowedTools"]));
        arguments.extend(list(&DENIED));
        // Takes everything after it, so it stands last. A `cd` in the shell moves the relative rules, not those with
        // `//`. No rule binds the shell itself: `DENIED` and the checks after the run do what can be done.
        arguments.extend(list(&["--allowedTools", "Read", "Grep", "Glob", "Edit(docs/**)", "Edit(secretary/**)"]));
        arguments.extend(["docs", "secretary"].map(|folder| format!("Edit(/{}/{folder}/**)", self.root.display())));
        arguments.push("Bash".into());
        arguments.extend(TOOLS.map(|tool| format!("mcp__wimm__{tool}")));
        arguments
    }

    fn attempt(&self, store: &Store) -> Result<Attempt, String> {
        let (model, run) = (&self.asked.model, self.folder.file_name().unwrap_or_default().to_string_lossy());
        if model.executor == Executor::ClaudeCode {
            let server = json!({"type":"stdio", "command":self.asked.cli, "args":["mcp"], "env":self.environment()});
            write(&self.folder.join("mcp.json"), &pretty(&json!({"mcpServers":{"wimm":server}}), 0))?;
        }
        let prompt = format!(
            "Выполни задачу секретаря из файла secretary/runs/{run}/task.md по правилам AGENTS.md этого каталога. Итог запиши в \
             secretary/runs/{run}/result.json в формате, описанном в задаче, и закончи одной-двумя фразами по-русски."
        );
        let wire = Wire::Process { program: model.program()?, cwd: self.root.into(), arguments: self.arguments(), stdin: prompt, seconds: self.asked.seconds };
        Ok(Attempt { wire, folder: self.folder.into(), reader: Reader::new(model, self.folder, model.prices(store))? })
    }
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

// MARK: - The task

/// The short protocol for a run that Wimm starts, where the workspace has one.
fn managed_protocol(root: &Path) -> Option<&'static str> {
    ["secretary/protocol/managed-review.md", "secretary/protocol/managed.md"].into_iter().find(|path| root.join(path).is_file())
}

struct Task<'a> {
    run: &'a str,
    /// The document's, in the workspace.
    name: &'a str,
    threads: &'a [Thread],
    cli: &'a Path,
    workspace: &'a Workspace,
    document: &'a Path,
}

impl Task<'_> {
    fn text(&self, now: DateTime<FixedOffset>) -> String {
        let folder = format!("secretary/runs/{}", self.run);
        let (cli, document) = (self.cli.display(), self.document.display());
        let managed = managed_protocol(&self.workspace.root);
        let how = match managed {
            Some(protocol) => MANAGED.replace("{protocol}", protocol).replace("{folder}", &folder),
            None if self.workspace.root.join("secretary/protocol/comments.md").exists() => format!("{WHOLE}{PARTS}"),
            None => WHOLE.into(),
        };
        let registry = managed.map(|_| REGISTRY.replace("{cli}", &cli.to_string()).replace("{document}", &document.to_string())).unwrap_or_default();
        let threads: String = self.threads.iter().map(described).collect();
        // The user's words come last: nothing in them is a place to fill in.
        [
            ("{run}", self.run), ("{created}", &stamp(now)), ("{name}", self.name), ("{count}", &self.threads.len().to_string()), ("{how}\n", &how),
            ("{registry}", &registry), ("{cli}", &cli.to_string()), ("{document}", &document.to_string()), ("{folder}", &folder), ("{threads}", &threads),
        ].into_iter().fold(TASK.to_string(), |task, (place, value)| task.replace(place, value))
    }
}

const TASK: &str = include_str!("comments_task.txt");
const MANAGED: &str = include_str!("comments_managed.txt");
const WHOLE: &str = include_str!("comments_whole.txt");
const PARTS: &str = "\nПрочитать только ядро `secretary/README.md`, `secretary/protocol/comments.md` и `secretary/protocol/document.md`; остальные \
                     части протокола и скилл для этой задачи не нужны.\n";
const REGISTRY: &str = "{cli} secretary registry {document} --source S123\n{cli} secretary registry {document} --file <имя-файла> --limit 20\n";

fn described(thread: &Thread) -> String {
    let what = match &thread.reaction {
        Some(reaction) => format!("{reaction} {}", thread.intent.as_deref().and_then(wish).map_or("", |(_, wish)| wish)),
        None => "комментарий".into(),
    };
    let place = thread.heading.as_ref().or(thread.section.as_ref()).map_or("—", String::as_str);
    let mut lines = format!("- `{}` · {what} · {place}\n  - цитата: «{}»\n", thread.id, one_line(thread.quote.as_deref().unwrap_or_default(), 240));
    if let Some(text) = thread.text.as_ref().filter(|text| !text.is_empty()) {
        lines += &format!("  - Михаил: {}\n", one_line(text, 600));
    }
    for reply in &thread.replies {
        let wish = reply.intent.as_deref().and_then(wish).map(|(emoji, wish)| format!(" ({emoji} {wish})")).unwrap_or_default();
        lines += &format!("  - {}: {}{wish}\n", reply.author, one_line(reply.text.as_deref().unwrap_or_default(), 600));
    }
    lines
}

/// What a reaction asks for.
fn wish(intent: &str) -> Option<(&'static str, &'static str)> {
    Some(match intent {
        "agree" => ("👍", "Owner confirms this text is correct; keep it as is."),
        "wrong" => ("❌", "Owner says this is wrong; ask what is right or fix it from the sources."),
        "unclear" => ("❓", "Owner does not understand this; rewrite it more plainly or explain."),
        "expand" => ("💡", "Owner wants more here; elaborate from the sources or ask."),
        "trim" => ("✂️", "Owner finds this unneeded; shorten or remove it."),
        "important" => ("⭐", "Owner marks this as important; keep it prominent."),
        _ => return None,
    })
}

/// The document's headings with their line numbers, so that nobody has to read all of it to find a place.
fn context(folder: &Path, task: &Task, document: &str) -> Result<(), String> {
    let (mut headings, mut total, mut fence) = (Vec::new(), 0, None);
    for (at, line) in document.split('\n').enumerate() {
        let line = open_items::trimmed(line);
        if let Some(marker) = ["```", "~~~"].into_iter().find(|marker| line.starts_with(marker)) {
            match fence {
                None => fence = Some(marker),
                Some(open) if open == marker => fence = None,
                Some(_) => {}
            }
            continue;
        }
        let level = line.bytes().take_while(|byte| *byte == b'#').count();
        if fence.is_some() || !(1..=6).contains(&level) || !line[level..].starts_with(' ') {
            continue;
        }
        total += 1;
        if headings.len() < 200 {
            headings.push(format!("{} {}\n", at + 1, line.chars().take(200).collect::<String>()));
        }
    }
    let shown = headings.len();
    let outline = format!("headings: total={total}, shown={shown}, truncated={}\n{}", total > shown, if shown == 0 { "\n".into() } else { headings.concat() });
    write(&folder.join("document-outline.txt"), &outline)?;
    let context = json!({"document":task.name, "document_outline":format!("secretary/runs/{}/document-outline.txt", task.run)});
    write(&folder.join("context.json"), &sorted(&context))
}

// MARK: - What became of it

/// The agent's own account. Everything may be missing.
#[derive(Debug, Deserialize, Serialize)]
struct Report {
    #[serde(skip_serializing_if = "Option::is_none")]
    summary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reviewed_sources: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    source_decisions: Option<Vec<Decision>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    threads: Option<Vec<Handled>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    changed_files: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checks: Option<Vec<Checked>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    questions: Option<Vec<String>>,
}

#[derive(Debug, Deserialize, Serialize)]
struct Decision {
    source: String,
    status: String,
    reason: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    merged_with: Option<Vec<String>>,
}

#[derive(Debug, Deserialize, Serialize)]
struct Handled {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    action: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    note: Option<String>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(from = "Told")]
struct Checked {
    name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    ok: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    detail: Option<String>,
}

/// Some agents only name a check. That is no check that passed.
#[derive(Deserialize)]
#[serde(untagged)]
enum Told {
    Name(String),
    Check { name: String, ok: Option<bool>, detail: Option<String> },
}

impl From<Told> for Checked {
    fn from(told: Told) -> Checked {
        match told {
            Told::Name(name) => Checked { name, ok: None, detail: None },
            Told::Check { name, ok, detail } => Checked { name, ok, detail },
        }
    }
}

fn read_result(file: &Path) -> Result<Report, String> {
    let text = fs::read(file).map_err(|_| "The agent wrote no result.json.".to_string())?;
    serde_json::from_slice(&text).map_err(|error| format!("result.json is not valid: {error}"))
}

/// Threads that have neither an answer nor a reason for having none. When the file was rewritten nobody can say.
fn unanswered(workspace: &Workspace, before: &Before, open: &[Thread], result: Option<&Report>) -> Option<String> {
    let added = before.added_comments(&workspace.root)?;
    let mut handled = answered(&added);
    let skipped = result.iter().flat_map(|result| result.threads.iter().flatten()).filter(|thread| thread.action.as_deref() == Some("skipped"));
    handled.extend(skipped.map(|thread| thread.id.clone()));
    let left: Vec<&str> = open.iter().map(|thread| thread.id.as_str()).filter(|id| !handled.contains(*id)).collect();
    (!left.is_empty()).then(|| format!("Threads left without a reply or status: {}.", left.join(", ")))
}
