//! The user's chats with agents become notes: a snapshot after the chat has been quiet for an hour, written
//! again when an imported chat went on and is quiet again.
//!
//! A log can be tens of megabytes and must not be read beside a recording, so there are two steps. `due` lists
//! the logs and reads none; `import` reads one. Between them Swift asks about a recording and private mode.

mod antigravity;
mod claude;
mod codex;

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, ErrorKind, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

use crate::document::LINE_ENDS;
use crate::evidence::{objects, raw, Object};
use crate::family::Fault;
use crate::history;
use crate::identity::{file_name, FILE_EXTENSION_KEY, RECORDING_ID_KEY};
use crate::letters::swift_trim;
use crate::sidecar::{self, write_atomically};
use crate::store::{file_base, sidecar_path};
use crate::Store;

const QUIET: TimeDelta = TimeDelta::hours(1);
/// By this the secretary knows such a note.
pub(crate) const ORIGIN: &str = "studio-session-import";
/// Whose chats are notes. Those of Cursor are no longer imported.
const NAMES: [&str; 4] = ["Codex", "Claude", "Cursor", "Antigravity"];
/// The secretary's own runs are no chats of the user's.
const SECRETARY: &str = "/secretary/runs/";
/// What programs put into a chat in the user's name.
const SERVICE: [&str; 15] = [
    "# AGENTS.md instructions", "<environment_context>", "<external_codex_apps_open_page>", "<subagent_notification>",
    "<user_shell_command>", "<local-command-", "<command-name>", "<command-message>", "[Request interrupted by user",
    "<task-notification>", "<teammate-message", "<realtime_delegation>", "<voice_instructions>", "<talker_agent_context>", "<wake ",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Agent {
    Antigravity,
    Codex,
    Claude,
}

impl Agent {
    fn name(self) -> &'static str {
        match self {
            Agent::Antigravity => "Antigravity",
            Agent::Codex => "Codex",
            Agent::Claude => "Claude",
        }
    }

    /// The chat's id is in the name of its log.
    fn id(self, log: &Path) -> Option<Uuid> {
        let name = file_base(log);
        if self != Agent::Codex {
            return id(&name);
        }
        name.strip_prefix("rollout-").and_then(|rest| id(rest.get(rest.len().checked_sub(36)?..)?))
    }

    /// `None`: no chat of the user's.
    fn read(self, log: &Path) -> Result<Option<Chat>, String> {
        let mut talk = Talk::new(self);
        let is_chat = match self {
            Agent::Antigravity => antigravity::read(log, &mut talk)?,
            Agent::Codex => lines(log, |row| codex::line(row, &mut talk))?,
            Agent::Claude => lines(log, |row| claude::line(row, &mut talk))?,
        };
        Ok(if is_chat { talk.chat() } else { None })
    }
}

/// Only the usual spelling with four hyphens.
fn id(text: &str) -> Option<Uuid> {
    (text.len() == 36).then(|| Uuid::try_parse(text).ok()).flatten()
}

// MARK: - What is due

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Due {
    /// The user's home folder, where the agents keep their logs.
    home: PathBuf,
    /// Logs that gave nothing, by path, with their dates in milliseconds: a gigabyte of them is not read at every start.
    ignored: HashMap<String, i64>,
}

/// One log to read, as `import` takes it.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Log {
    log: String,
    agent: Agent,
    /// Milliseconds. Another date by the time it is read means that the chat goes on.
    modified: i64,
    /// The note that an earlier part of the chat is in.
    note: Option<String>,
}

/// `gone`: ignored logs that are no longer there. A chat can have two logs, and one of them can be broken: both are due.
pub(crate) fn due(store: &Store, asked: Due, now: DateTime<Local>) -> Result<Value, Fault> {
    let (logs, is_whole) = candidates(&asked.home);
    let notes = imported(store)?;
    let last = SystemTime::from(now - QUIET);
    let mut trashed = None;
    let mut due = Vec::new();
    for (agent, log) in &logs {
        let (Some(id), Some(path), Some(modified)) = (agent.id(log), log.to_str(), changed(log)) else { continue };
        // Swift's dates are not exact to the last digit.
        let is_ignored = asked.ignored.get(path).is_some_and(|known| known.abs_diff(millis(modified)) <= 1);
        if modified > last || is_ignored {
            continue;
        }
        let note = notes.get(&id);
        let is_wanted = match note {
            Some(note) => changed(&store.recordings_dir().join(note)).is_some_and(|written| modified > written),
            // The user threw it away.
            None => !trashed.get_or_insert_with(|| in_trash(store)).contains(&id),
        };
        if is_wanted {
            due.push(Log { log: path.into(), agent: *agent, modified: millis(modified), note: note.cloned() });
        }
    }
    let listed: HashSet<&str> = logs.iter().filter_map(|(_, log)| log.to_str()).collect();
    let mut gone: Vec<&String> = asked.ignored.keys().filter(|path| is_whole && !listed.contains(path.as_str())).collect();
    gone.sort();
    Ok(json!({"due":due, "gone":gone}))
}

/// Every log, and whether all folders could be listed.
fn candidates(home: &Path) -> (Vec<(Agent, PathBuf)>, bool) {
    let mut logs = Vec::new();
    let mut is_whole = true;
    let mut add = |agent, folder: &str, extension, depth| {
        let from = logs.len();
        is_whole &= files(&home.join(folder), extension, depth, &mut |file| logs.push((agent, file))).is_ok();
        logs[from..].sort_by(|(_, a), (_, b)| a.cmp(b));
    };
    if cfg!(target_os = "macos") {
        add(Agent::Antigravity, ".gemini/antigravity/conversations", "db", Depth::At(0));
    }
    add(Agent::Codex, ".codex/sessions", "jsonl", Depth::Any);
    add(Agent::Codex, ".codex/archived_sessions", "jsonl", Depth::Any);
    // Deeper there are the logs of subagents and the output of tools.
    add(Agent::Claude, ".claude/projects", "jsonl", Depth::At(1));
    (logs, is_whole)
}

#[derive(Clone, Copy)]
enum Depth {
    Any,
    /// So many folders down, and no further.
    At(usize),
}

fn files(folder: &Path, extension: &str, depth: Depth, found: &mut impl FnMut(PathBuf)) -> io::Result<()> {
    let entries = match fs::read_dir(folder) {
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
        entries => entries?,
    };
    let mut done = Ok(());
    for entry in entries {
        let entry = entry?;
        let (kind, path) = (entry.file_type()?, entry.path());
        if entry.file_name().as_encoded_bytes().starts_with(b".") {
            continue;
        }
        if kind.is_dir() {
            let below = match depth {
                Depth::At(0) => continue,
                Depth::At(more) => Depth::At(more - 1),
                Depth::Any => Depth::Any,
            };
            // One folder that cannot be opened hides no other.
            done = files(&path, extension, below, found).and(done);
        } else if kind.is_file() && matches!(depth, Depth::Any | Depth::At(0)) && path.extension().is_some_and(|its| its == extension) {
            found(path);
        }
    }
    done
}

/// When a file was last written. The newest part of a database can be in the file beside it.
fn changed(file: &Path) -> Option<SystemTime> {
    let mut beside = OsString::from(file);
    beside.push("-wal");
    let date = |path: &Path| fs::metadata(path).and_then(|file| file.modified()).ok();
    date(file).max(date(Path::new(&beside)))
}

fn millis(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH).map_or(0, |since| since.as_millis() as i64)
}

// MARK: - The notes that chats are in

/// What the first lines of each `.txt` note said when they were last read, in `Cache/SessionImport/note-headers.json`:
/// only new and changed notes are opened. It can be made again at any time.
#[derive(Serialize, Deserialize)]
struct Headers {
    version: u32,
    /// Of this folder and no other.
    recordings: String,
    notes: HashMap<String, Header>,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Header {
    size: u64,
    modified_seconds: i64,
    modified_nanoseconds: i64,
    /// `None` for a note that is no imported chat.
    #[serde(skip_serializing_if = "Option::is_none")]
    session: Option<String>,
}

const HEADERS_VERSION: u32 = 1;

/// The name of the note that each chat is in.
fn imported(store: &Store) -> Result<HashMap<Uuid, String>, Fault> {
    let folder = store.recordings_dir();
    let cache = store.base_dir().join("Cache/SessionImport/note-headers.json");
    let recordings = folder.to_string_lossy().into_owned();
    let known = fs::read(&cache).ok().and_then(|bytes| serde_json::from_slice::<Headers>(&bytes).ok());
    let known = known.filter(|known| known.version == HEADERS_VERSION && known.recordings == recordings);
    let known = known.map(|known| known.notes).unwrap_or_default();

    let mut notes = HashMap::with_capacity(known.len());
    let mut chats = HashMap::new();
    // A folder that looks empty would have every chat imported once more.
    for name in texts(&folder).map_err(|_| Fault::LibraryUnreadable)? {
        let file = folder.join(&name);
        let Ok(on_disk) = fs::symlink_metadata(&file) else { continue };
        let mut header =
            Header { size: on_disk.size(), modified_seconds: on_disk.mtime(), modified_nanoseconds: on_disk.mtime_nsec(), session: None };
        let session = match known.get(&name) {
            Some(read) if *read == (Header { session: read.session.clone(), ..header.clone() }) => read.session.as_deref().and_then(id),
            _ => match session_in(&file) {
                Ok(session) => session,
                Err(_) => {
                    chats.extend(id_in(&name).map(|id| (id, name)));
                    continue;
                }
            },
        };
        chats.extend(session.map(|id| (id, name.clone())));
        header.session = session.map(spelled);
        notes.insert(name, header);
    }
    if notes != known {
        let headers = Headers { version: HEADERS_VERSION, recordings, notes };
        // Without it the next call only takes longer.
        let _ = fs::create_dir_all(cache.parent().unwrap_or(store.base_dir()))
            .and_then(|()| write_atomically(&cache, &serde_json::to_vec(&headers)?, None));
    }
    Ok(chats)
}

/// The names of the `.txt` files, in order. No folder yet: none.
fn texts(folder: &Path) -> io::Result<Vec<String>> {
    let entries = match fs::read_dir(folder) {
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries?,
    };
    let names: io::Result<Vec<_>> = entries.map(|entry| Ok(entry?.file_name().into_string().ok())).collect();
    let mut names: Vec<String> = names?.into_iter().flatten().filter(|name| name.ends_with(".txt")).collect();
    names.sort();
    Ok(names)
}

/// As Foundation prints it.
fn spelled(id: Uuid) -> String {
    id.hyphenated().to_string().to_uppercase()
}

fn session_in(note: &Path) -> io::Result<Option<Uuid>> {
    let mut start = Vec::new();
    File::open(note)?.take(1024).read_to_end(&mut start)?;
    Ok(session_of(&String::from_utf8_lossy(&start)))
}

/// `# title`, then `Сессия Codex <id>`: older imports say it nowhere else.
pub(crate) fn session_of(text: &str) -> Option<Uuid> {
    let mut lines = text.split(LINE_ENDS).filter(|line| !line.is_empty());
    lines.next().filter(|line| line.starts_with("# "))?;
    let (name, chat) = lines.next()?.strip_prefix("Сессия ")?.split_once(' ')?;
    if NAMES.contains(&name) { id(chat) } else { None }
}

/// The importer's own notes have the whole id in their names.
fn id_in(name: &str) -> Option<Uuid> {
    let id = name.strip_suffix(".txt")?.rsplit('_').next()?;
    (id.len() == 32).then(|| Uuid::try_parse(id).ok()).flatten()
}

fn in_trash(store: &Store) -> HashSet<Uuid> {
    let folder = store.trash_dir();
    let names = texts(&folder).unwrap_or_default();
    names.iter().filter_map(|name| id_in(name).or_else(|| session_in(&folder.join(name)).ok().flatten())).collect()
}

// MARK: - Reading a log

struct Chat {
    date: DateTime<Utc>,
    title: String,
    dialogue: String,
}

/// A chat as far as its log is read.
struct Talk {
    agent: Agent,
    date: Option<DateTime<Utc>>,
    title: Option<String>,
    first: Option<String>,
    said: Vec<String>,
}

/// Whether to read on. `NoChat`: whatever else is in the log, it is none of the user's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Step {
    On,
    NoChat,
}

impl Talk {
    fn new(agent: Agent) -> Talk {
        Talk { agent, date: None, title: None, first: None, said: Vec::new() }
    }

    fn say(&mut self, is_user: bool, text: &str, date: Option<DateTime<Utc>>) -> Step {
        let text = swift_trim(text);
        if text.is_empty() || SERVICE.iter().any(|start| text.starts_with(start)) {
            return Step::On;
        }
        self.date = self.date.or(date);
        if is_user && self.first.is_none() {
            if is_scripted(text) {
                return Step::NoChat;
            }
            self.first = Some(text.into());
        }
        self.said.push(format!("## {}\n\n{text}", if is_user { "Пользователь" } else { self.agent.name() }));
        Step::On
    }

    /// A message as Codex and Claude write it. Tools and pictures are left out.
    fn message(&mut self, message: &Object, date: Option<DateTime<Utc>>) -> Step {
        let is_user = match raw(message, "role") {
            Some("user") => true,
            Some("assistant") => false,
            _ => return Step::On,
        };
        let text = match raw(message, "content") {
            Some(text) => text.into(),
            None => {
                let parts = objects(Some(message), "content").into_iter();
                let parts = parts.filter(|part| matches!(raw(part, "type"), Some("input_text" | "output_text" | "text")));
                parts.filter_map(|part| raw(part, "text")).collect::<Vec<_>>().join("\n\n")
            }
        };
        self.say(is_user, &without_reminders(&text), date)
    }

    fn chat(self) -> Option<Chat> {
        let (first, date) = (self.first?, self.date?);
        let title = one_line(self.title.as_deref().unwrap_or(&first), 100);
        Some(Chat { date, title, dialogue: self.said.join("\n\n") })
    }
}

/// One whole JSON object is a program that asks a model, not the user: a secretary's packet sent once more
/// costs money at the next pass.
fn is_scripted(text: &str) -> bool {
    text.starts_with('{') && text.ends_with('}') && serde_json::from_str::<Map<String, Value>>(text).is_ok()
}

/// The program's own words within a message.
fn without_reminders(text: &str) -> String {
    const START: &str = "<system-reminder>";
    const END: &str = "</system-reminder>";
    let (mut kept, mut rest) = (String::new(), text);
    while let Some((before, after)) = rest.split_once(START) {
        let Some((_, after)) = after.split_once(END) else { break };
        kept.push_str(before);
        rest = after;
    }
    kept + rest
}

/// The first `limit` characters, with one space for any between the words.
fn one_line(text: &str, limit: usize) -> String {
    let mut line = String::new();
    let mut count = 0;
    let mut is_apart = false;
    for letter in text.graphemes(true) {
        if letter.chars().next().is_some_and(char::is_whitespace) {
            is_apart = !line.is_empty();
            continue;
        }
        for part in [is_apart.then_some(" "), Some(letter)].into_iter().flatten() {
            if count == limit {
                return line;
            }
            line.push_str(part);
            count += 1;
        }
        is_apart = false;
    }
    line
}

fn date(row: &Object) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw(row, "timestamp")?).ok().map(|date| date.to_utc())
}

/// `line` gets every row that is an object. False: it said that this is no chat.
fn lines(log: &Path, mut line: impl FnMut(&Object) -> Step) -> Result<bool, String> {
    let unreadable = |error: io::Error| format!("the log could not be read ({error})");
    let mut from = BufReader::with_capacity(64 * 1024, File::open(log).map_err(unreadable)?);
    let mut bytes = Vec::new();
    for number in 1.. {
        bytes.clear();
        if from.read_until(b'\n', &mut bytes).map_err(unreadable)? == 0 {
            break;
        }
        let row = bytes.strip_suffix(b"\n").unwrap_or(&bytes);
        match row.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(row) {
            [] => {}
            row => match serde_json::from_slice(row) {
                Ok(Value::Object(row)) if line(&row) == Step::NoChat => return Ok(false),
                Ok(Value::Object(_) | Value::Array(_)) => {}
                // The error's own words may be those of the chat.
                _ => return Err(format!("line {number} of the log is not valid JSON")),
            },
        }
    }
    Ok(true)
}

// MARK: - The note

/// `outcome`: `saved` and `updated` name the note's `file`; `nothing` was worth a note; `changed`: the chat goes on.
/// `is_ignored`: this version of the log need not be read again; one that is older than its note is never read.
pub(crate) fn import(store: &Store, asked: Log, now: DateTime<Local>) -> Result<Value, Fault> {
    let log = Path::new(&asked.log);
    let id = asked.agent.id(log).ok_or(Fault::Invalid)?;
    if asked.note.as_ref().is_some_and(|note| Path::new(note).file_name() != Some(note.as_ref())) {
        return Err(Fault::Invalid);
    }
    let is_same = || changed(log).filter(|modified| millis(*modified) == asked.modified);
    let goes_on = || Ok(json!({"outcome":"changed", "is_ignored":false}));
    let Some(modified) = is_same() else { return goes_on() };
    // Another log of the chat may have become a note since the list was made.
    let known = match asked.note {
        None => texts(&store.recordings_dir()).map_err(|_| Fault::LibraryUnreadable)?.into_iter().find(|name| id_in(name) == Some(id)),
        note => note,
    };
    if known.as_ref().is_some_and(|note| changed(&store.recordings_dir().join(note)).is_none_or(|written| modified <= written)) {
        return Ok(json!({"outcome":"nothing", "is_ignored":false}));
    }
    let chat = match asked.agent.read(log) {
        Ok(chat) => chat,
        Err(reason) => return Ok(json!({"refused":reason})),
    };
    // It can be resumed while its log is read.
    if is_same().is_none() {
        return goes_on();
    }
    let nothing = Ok(json!({"outcome":"nothing", "is_ignored":true}));
    let Some(chat) = chat else { return nothing };
    let body = format!("# {name} — {}\n\nСессия {name} {}\n\n{}\n", chat.title, id.hyphenated(), chat.dialogue, name = asked.agent.name());
    if let Some(note) = known {
        return match update(store, &note, &body, now)? {
            true => Ok(json!({"outcome":"updated", "file":note, "is_ignored":false})),
            false => nothing,
        };
    }
    let own = file_name(id, chat.date, "txt", 32);
    save(store, &own, id, &body)?;
    Ok(json!({"outcome":"saved", "file":own, "is_ignored":false}))
}

fn save(store: &Store, name: &str, id: Uuid, body: &str) -> Result<(), Fault> {
    store.ensure_dirs().map_err(|_| Fault::Note(sidecar::Refusal::NotSaved))?;
    let file = store.recordings_dir().join(name);
    let fields = json!({
        RECORDING_ID_KEY: spelled(id), FILE_EXTENSION_KEY: "txt", "processingStatus": "completed",
        "origin": {"source":ORIGIN, "sessionId":spelled(id)},
    });
    let Value::Object(fields) = fields else { return Err(Fault::Invalid) };
    // First, so that nobody sees a note that does not say what it is.
    sidecar::upsert(&sidecar_path(&file), fields).map_err(|_| Fault::Note(sidecar::Refusal::NotSaved))?;
    write_atomically(&file, body.as_bytes(), None).map_err(|_| Fault::Note(sidecar::Refusal::NotSaved))
}

/// Only by a longer text: a log that was cut never shortens the note. False: nothing was written.
fn update(store: &Store, name: &str, body: &str, now: DateTime<Local>) -> Result<bool, Fault> {
    let file = store.recordings_dir().join(name);
    let sidecar = sidecar_path(&file);
    let _locked = sidecar::lock_existing(&file, &sidecar).map_err(Fault::Note)?;
    let unreadable = |_| Fault::Note(sidecar::Refusal::Unreadable);
    let before = fs::read(&file).map_err(unreadable)?;
    if body.len() <= before.len() {
        return Ok(false);
    }
    let before = String::from_utf8(before).map_err(|_| Fault::Note(sidecar::Refusal::Unreadable))?;
    if !goes_on(&before, body) {
        history::keep(store, name, &before, now).map_err(|_| Fault::Note(sidecar::Refusal::NotSaved))?;
    }
    let mode = fs::metadata(&file).ok().map(|now| now.permissions());
    write_atomically(&file, body.as_bytes(), mode).map_err(|_| Fault::Note(sidecar::Refusal::NotSaved))?;
    Ok(true)
}

/// Whether all of `before` but its title is in `after`. If not, the user or another program wrote into the note.
fn goes_on(before: &str, after: &str) -> bool {
    let untitled = |text: &str| text.split_once('\n').map(|(_, rest)| rest.trim_end().to_string());
    untitled(before).zip(untitled(after)).is_some_and(|(before, after)| after.starts_with(&before))
}

#[cfg(test)]
mod tests;
