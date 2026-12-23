//! Requests to transcribe a note again and their outcome. This module adds requests, by the rules
//! of `docs/adr-002-writes.md`; the Swift worker (`RetranscriptionQueue`) runs them and writes the
//! outcome. Reading is checked against the Swift server's frozen answers in `tests/marks_parity.rs`,
//! requests with the running worker by `scripts/test_mcp_rust_handoff.py`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::sync::Arc;

use chrono::{DateTime, Local, SubsecRound};
use serde::de::Error;
use serde::{Deserialize, Deserializer};
use serde_json::{json, Value};

use crate::evidence::{iso, parse_whole, Object};
use crate::identity::iso8601;
use crate::letters::nfc;
use crate::library::{Note, NoteKind};
use crate::marking::{is_only_sidecar, limited, lock};
use crate::marks::{self, date, read_state};
use crate::outbox;
use crate::recall;
use crate::sidecar::write_atomically;
use crate::store::Store;

const FILE: &str = "retranscription-queue.json";
const MAX_REQUESTS: usize = 200;
/// Finished requests kept for the agent to read back.
const FINISHED_LIMIT: usize = 500;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Queued,
    Running,
    Done,
    Failed,
}

impl State {
    pub fn parse(name: &str) -> Option<State> {
        [State::Queued, State::Running, State::Done, State::Failed].into_iter().find(|state| state.as_str() == name)
    }

    fn as_str(self) -> &'static str {
        match self {
            State::Queued => "queued",
            State::Running => "running",
            State::Done => "done",
            State::Failed => "failed",
        }
    }

    fn is_open(self) -> bool {
        matches!(self, State::Queued | State::Running)
    }
}

/// The fields with `_` are not used here, but another type in one and Swift reads no request.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    /// The path of the audio file.
    file: String,
    note_id: String,
    /// The note that the audio file is attached to.
    parent_file: Option<String>,
    #[serde(rename = "attachmentID")]
    _attachment: Option<String>,
    model: String,
    #[serde(rename = "analyze")]
    _analyze: bool,
    #[serde(rename = "reason")]
    _reason: Option<String>,
    #[serde(deserialize_with = "date")]
    requested_at: DateTime<Local>,
    state: State,
    #[serde(default, deserialize_with = "optional_date")]
    started_at: Option<DateTime<Local>>,
    #[serde(default, deserialize_with = "optional_date")]
    finished_at: Option<DateTime<Local>>,
    #[serde(rename = "workerPID")]
    _worker: Option<i32>,
    outcome: Option<String>,
}

fn optional_date<'de, D: Deserializer<'de>>(from: D) -> Result<Option<DateTime<Local>>, D::Error> {
    let raw = Option::<String>::deserialize(from)?;
    raw.map(|raw| parse_whole(&raw).ok_or_else(|| D::Error::custom("not a date"))).transpose()
}

impl Entry {
    fn describe(&self) -> String {
        let time = |date: Option<DateTime<Local>>| date.map_or("?".to_string(), iso);
        let (state, model) = (self.state.as_str(), &self.model);
        match self.state {
            State::Queued => format!("{state} {} ({model})", iso(self.requested_at)),
            State::Running => format!("{state} since {} ({model})", time(self.started_at)),
            State::Done | State::Failed => {
                format!("{state} {} ({model}): {}", time(self.finished_at), self.outcome.as_deref().unwrap_or_default())
            }
        }
    }
}

fn file_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

#[derive(Debug, Default)]
pub struct Queue {
    /// Oldest first.
    entries: Vec<Entry>,
    /// The newest entry of each file, by composed name. Swift compares whole paths, but a library
    /// has one folder of recordings, and its path can be spelled in more than one way.
    by_file: HashMap<String, usize>,
}

impl Queue {
    /// Empty while there is no queue file. One that is there but cannot be read is an error.
    pub fn read(store: &Store) -> Result<Queue, String> {
        let Some(bytes) = read_bytes(store)? else { return Ok(Queue::default()) };
        let entries = parse(&bytes)?.entries;
        let mut by_file = HashMap::new();
        for (at, entry) in entries.iter().enumerate() {
            for path in [Some(&entry.file), entry.parent_file.as_ref()].into_iter().flatten() {
                by_file.insert(nfc(file_name(path)).into_owned(), at);
            }
        }
        Ok(Queue { entries, by_file })
    }

    /// The line about the newest request for the note or for audio attached to it.
    pub fn line(&self, note: &Note) -> Option<String> {
        let at = self.by_file.get(nfc(&note.file_name).as_ref())?;
        Some(format!("retranscription: {}", self.entries[*at].describe()))
    }
}

#[derive(Deserialize)]
struct File {
    #[serde(rename = "schema")]
    _schema: String,
    entries: Vec<Entry>,
}

fn read_bytes(store: &Store) -> Result<Option<Vec<u8>>, String> {
    read_state(store, FILE).map_err(|error| unreadable(&error.to_string()))
}

fn parse(bytes: &[u8]) -> Result<File, String> {
    serde_json::from_slice(bytes).map_err(|_| unreadable(&format!("it is not a valid queue file, {} bytes", bytes.len())))
}

fn unreadable(reason: &str) -> String {
    format!(
        "AgentState/retranscription-queue.json cannot be read ({reason}), so nothing is queued or run from it and the \
         file is left as it is. Restore it from a backup or move it aside: that loses only the requests and their \
         outcomes, never a transcript."
    )
}

/// The requests, newest first.
pub fn render(queue: &Queue, state: Option<State>, limit: usize) -> String {
    let all: Vec<&Entry> =
        queue.entries.iter().rev().filter(|entry| state.is_none_or(|state| entry.state == state)).collect();
    let of_state = state.map(|state| format!(" in state {}", state.as_str())).unwrap_or_default();
    if all.is_empty() {
        return format!("No retranscription requests{of_state}.");
    }
    let rows: Vec<String> = all
        .iter()
        .take(limit)
        .map(|entry| format!("[{}] {} · {}\n  {}", entry.note_id, file_name(&entry.file), entry.model, entry.describe()))
        .collect();
    format!("{} request(s){of_state}:\n\n{}", all.len(), rows.join("\n"))
}

/// What `request_retranscription` did.
pub struct Requested {
    pub answer: String,
    /// How many requests are new. They wait until a worker runs.
    pub queued: usize,
}

/// How the recordings are to be transcribed.
pub struct Choice<F> {
    pub analyze: bool,
    /// In private mode no audio leaves the Mac.
    pub is_private: bool,
    /// The model of Settings, asked only when the call names none.
    pub chosen: F,
}

/// Parakeet with its variant, as `ParakeetModel.isParakeet` in Swift: the only model on the Mac.
fn is_on_device(model: &str) -> bool {
    model.trim().to_lowercase().strip_prefix("parakeet:").is_some_and(|variant| !variant.is_empty())
}

/// Adds a request for every recording named in `ids` that has no open one.
pub fn request(
    store: &Store, notes: &[Arc<Note>], arguments: &Object, now: DateTime<Local>,
    Choice { analyze, is_private, chosen }: Choice<impl FnOnce() -> Result<String, String>>,
) -> Result<Requested, String> {
    let references = strings(arguments.get("ids"));
    if references.is_empty() {
        return Err("ids is required: one or more note ids or file names.".into());
    }
    if references.len() > MAX_REQUESTS {
        return Err(format!("At most {MAX_REQUESTS} ids per call, got {}.", references.len()));
    }
    if !matches!(outbox::directory(store), Ok(None)) || !marks::directory(store).is_dir() {
        return Err("Nothing was queued: recordings are transcribed on the Mac, in a library with an AgentState folder.".into());
    }
    let model = match limited(arguments.get("model"), 120) {
        Some(model) => model,
        None => chosen()?,
    };
    if is_private && !is_on_device(&model) {
        return Err(format!(
            "Wimm is in private mode: {model} would send the audio to the cloud. Use model parakeet:ultra \
             (on-device), or turn private mode off in Wimm."
        ));
    }
    let reason = limited(arguments.get("reason"), 500);
    let requested_at = iso8601(now.trunc_subsecs(0));
    // Swift does not list a sidecar left without its file, so it cannot make a reference ambiguous.
    let notes: Vec<Arc<Note>> = notes.iter().filter(|note| !is_only_sidecar(note)).cloned().collect();
    let mut lines = Vec::new();
    let mut requests = Vec::new();
    for reference in &references {
        let Ok(note) = recall::resolve(&notes, reference) else {
            lines.push(format!("{reference}: no single note matches"));
            continue;
        };
        if note.kind != NoteKind::Audio {
            lines.push(format!("{reference}: not audio ({}) — nothing to transcribe", note.kind.as_str()));
            continue;
        }
        let Some(file) = note.path.to_str().filter(|_| note.path.is_file()) else {
            lines.push(format!("{reference}: the recording file is missing ({})", note.path.display()));
            continue;
        };
        let mut request = json!({
            "analyze": analyze, "file": file, "model": model, "noteId": note.id,
            "requestedAt": requested_at, "state": State::Queued.as_str(),
        });
        if let Some(reason) = &reason {
            request["reason"] = json!(reason);
        }
        requests.push((note, request));
    }

    let mut queued = 0;
    let open = change(store, |file| {
        let mut known = file.entries;
        let mut added = Vec::new();
        for (note, request) in requests {
            let name = nfc(&note.file_name);
            let head = format!("[{}] {}", note.id, note.file_name);
            let open = known.iter().rev().find(|entry| entry.state.is_open() && nfc(file_name(&entry.file)) == name);
            if let Some(open) = open {
                lines.push(format!("{head}: already {}", open.describe()));
                continue;
            }
            known.push(Entry::deserialize(&request).map_err(|error| format!("Nothing was queued ({error})."))?);
            added.push(request);
            lines.push(format!("{head}: queued"));
        }
        queued = added.len();
        Ok((added, known.iter().filter(|entry| entry.state.is_open()).count()))
    })?;
    let analysis = if analyze { ", analysis after speech" } else { ", no analysis" };
    Ok(Requested {
        answer: format!(
            "{queued} of {} queued with {model}{analysis}; {open} open in the queue.\nResults show up in changed_notes \
             (changes: transcript); a no-speech verdict leaves the note unchanged — retranscription_queue or get_note \
             shows it.\n\n{}",
            references.len(), lines.join("\n")
        ),
        queued,
    })
}

/// A list of words, or one.
fn strings(value: Option<&Value>) -> Vec<String> {
    let words = match value {
        Some(Value::Array(list)) => list.iter().filter_map(Value::as_str).collect(),
        Some(Value::String(one)) => vec![one.as_str()],
        _ => Vec::new(),
    };
    words.into_iter().map(str::trim).filter(|word| !word.is_empty()).map(String::from).collect()
}

/// The one door to the queue file. `add` sees what is on disk under the lock that Swift uses, and
/// gives the requests to append. Fields this code does not know stay in the others.
fn change<T>(store: &Store, add: impl FnOnce(File) -> Result<(Vec<Value>, T), String>) -> Result<T, String> {
    let dir = marks::directory(store);
    let _lock = lock(&dir, "retranscription-queue")
        .map_err(|error| format!("Nothing was queued: the queue cannot be locked ({error})."))?;
    let bytes = read_bytes(store)?
        .unwrap_or_else(|| br#"{"schema":"RetranscriptionQueue@v1","entries":[]}"#.to_vec());
    // Checked as strictly as for reading, then changed as plain JSON.
    let (added, result) = add(parse(&bytes)?)?;
    if added.is_empty() {
        return Ok(result);
    }
    let mut file: Value = serde_json::from_slice(&bytes).map_err(|error| unreadable(&error.to_string()))?;
    let entries = file["entries"].as_array_mut().expect("checked when the file was read");
    entries.extend(added);
    let is_finished = |entry: &Value| !["queued", "running"].contains(&entry["state"].as_str().unwrap_or_default());
    let finished: Vec<usize> = (0..entries.len()).filter(|at| is_finished(&entries[*at])).collect();
    let dropped: HashSet<usize> = finished[..finished.len().saturating_sub(FINISHED_LIMIT)].iter().copied().collect();
    let mut at = 0;
    entries.retain(|_| {
        at += 1;
        !dropped.contains(&(at - 1))
    });
    // Sorted explicitly, see `sidecar::mutate`.
    file.sort_all_objects();
    let path = dir.join(FILE);
    let mode = fs::metadata(&path).ok().map(|now| now.permissions());
    let stored = serde_json::to_vec_pretty(&file).map_err(io::Error::from);
    stored
        .and_then(|bytes| write_atomically(&path, &bytes, mode))
        .map_err(|error| format!("Nothing was queued: the queue could not be written ({error})."))?;
    Ok(result)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::library::Library;
    use crate::recall::parse_date;

    const NOTE: &str = "Wimm_2026-12-01_10-00-00_AAAAAAAA";

    /// Two recordings, a text and the folder of the queue.
    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(marks::directory(&store)).unwrap();
        for name in [&format!("{NOTE}.m4a"), "Wimm_2026-12-02_10-00-00_BBBBBBBB.m4a", "Wimm_2026-12-03_10-00-00_CCCCCCCC.txt"] {
            fs::write(store.recordings_dir().join(name), "Полить цветы").unwrap();
        }
        (dir, store)
    }

    fn ask(store: &Store, arguments: Value) -> Result<Requested, String> {
        ask_in(store, arguments, false)
    }

    fn ask_in(store: &Store, arguments: Value, is_private: bool) -> Result<Requested, String> {
        let mut library = Library::new(store.clone());
        let now = parse_date("2026-12-05T08:00:00Z").unwrap();
        let choice = Choice { analyze: false, is_private, chosen: || Ok("chosen".into()) };
        request(store, library.refresh().unwrap(), arguments.as_object().unwrap(), now, choice)
    }

    fn stored(store: &Store) -> Value {
        serde_json::from_slice(&fs::read(marks::directory(store).join(FILE)).unwrap()).unwrap()
    }

    fn finished(number: usize) -> Value {
        json!({"file": format!("/old/{number}.m4a"), "noteId": "N", "model": "m", "analyze": false, "state": "done",
               "requestedAt": "2026-12-01T08:00:00Z", "later": number})
    }

    #[test]
    fn recordings_are_queued_once() {
        let (_dir, store) = library();
        let asked = ask(&store, json!({"ids": [NOTE, "Wimm_2026-12-03_10-00-00_CCCCCCCC", "nope", NOTE], "reason": " looped "})).unwrap();
        assert_eq!(asked.queued, 1);
        assert!(asked.answer.starts_with("1 of 4 queued with chosen, no analysis; 1 open in the queue.\n"), "{}", asked.answer);
        for line in ["CCCCCCCC: not audio (text) — nothing to transcribe", "nope: no single note matches", ".m4a: queued",
                     ".m4a: already queued 2026-12-05T"] {
            assert!(asked.answer.contains(line), "{line}: {}", asked.answer);
        }
        let entry = &stored(&store)["entries"][0];
        assert_eq!((&entry["reason"], &entry["requestedAt"]), (&json!("looped"), &json!("2026-12-05T08:00:00Z")));

        let again = ask(&store, json!({"ids": NOTE, "model": "parakeet:ultra"})).unwrap();
        assert_eq!((again.queued, stored(&store)["entries"].as_array().unwrap().len()), (0, 1));
        let queue = Queue::read(&store).unwrap();
        assert!(render(&queue, Some(State::Queued), 10).starts_with("1 request(s) in state queued"));
    }

    #[test]
    fn in_private_mode_only_the_mac_transcribes() {
        let (_dir, store) = library();
        for model in [json!(null), json!("gemini-3-flash-preview"), json!("parakeet:"), json!("parakeet")] {
            let refused = ask_in(&store, json!({"ids": [NOTE], "model": model}), true).err().unwrap();
            assert!(refused.contains("would send the audio to the cloud"), "{refused}");
        }
        assert!(!marks::directory(&store).join(FILE).exists());
        assert_eq!(ask_in(&store, json!({"ids": [NOTE], "model": " Parakeet:Ultra "}), true).unwrap().queued, 1);
    }

    #[test]
    fn what_others_wrote_stays_and_old_outcomes_go() {
        let (_dir, store) = library();
        let running = json!({"file": "/x/run.m4a", "noteId": "R", "model": "m", "analyze": false, "state": "running",
                             "requestedAt": "2026-11-01T08:00:00Z", "workerPID": 7});
        let mut entries = vec![running.clone()];
        entries.extend((0..FINISHED_LIMIT + 2).map(finished));
        let file = json!({"schema": "RetranscriptionQueue@v1", "later": [1.5], "entries": entries});
        fs::write(marks::directory(&store).join(FILE), file.to_string()).unwrap();
        let asked = ask(&store, json!({"ids": [NOTE]})).unwrap();
        assert!(asked.answer.contains("; 2 open in the queue."), "{}", asked.answer);
        let now = stored(&store);
        let entries = now["entries"].as_array().unwrap();
        assert_eq!(now["later"], json!([1.5]));
        assert_eq!((entries.len(), &entries[0], &entries[1]["later"]), (FINISHED_LIMIT + 2, &running, &json!(2)));
    }

    #[test]
    fn nothing_is_written_when_it_cannot_be() {
        let (dir, store) = library();
        let path = marks::directory(&store).join(FILE);
        for bad in ["{\"entries\":", "{\"schema\":\"x\",\"entries\":[{\"file\":1}]}"] {
            fs::write(&path, bad).unwrap();
            assert!(ask(&store, json!({"ids": [NOTE]})).err().unwrap().contains("cannot be read"));
            assert_eq!(fs::read_to_string(&path).unwrap(), bad);
        }
        fs::remove_file(&path).unwrap();
        assert_eq!(ask(&store, json!({"ids": ["nope"]})).unwrap().queued, 0);
        for arguments in [json!({}), json!({"ids": [" "]}), json!({"ids": vec![NOTE; 201]})] {
            assert!(ask(&store, arguments).is_err());
        }
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        assert!(ask(&store, json!({"ids": [NOTE]})).err().unwrap().contains("on the Mac"));
        assert!(!path.exists());
    }
}
