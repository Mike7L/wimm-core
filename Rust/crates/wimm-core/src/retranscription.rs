//! Requests to transcribe a note again and their outcome. Read only: Swift
//! (`RetranscriptionQueue`) writes the file and runs the requests. Checked against the Swift
//! server's frozen answers in `tests/marks_parity.rs`.

use std::collections::HashMap;

use chrono::{DateTime, Local};
use serde::de::Error;
use serde::{Deserialize, Deserializer};

use crate::evidence::{iso, parse_whole};
use crate::letters::nfc;
use crate::library::Note;
use crate::marks::{date, read_state};
use crate::store::Store;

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
        #[derive(Deserialize)]
        struct File {
            #[serde(rename = "schema")]
            _schema: String,
            entries: Vec<Entry>,
        }
        let bytes = read_state(store, "retranscription-queue.json").map_err(|error| unreadable(&error.to_string()))?;
        let Some(bytes) = bytes else { return Ok(Queue::default()) };
        let file: File = serde_json::from_slice(&bytes)
            .map_err(|_| unreadable(&format!("it is not a valid queue file, {} bytes", bytes.len())))?;
        let mut by_file = HashMap::new();
        for (at, entry) in file.entries.iter().enumerate() {
            for path in [Some(&entry.file), entry.parent_file.as_ref()].into_iter().flatten() {
                by_file.insert(nfc(file_name(path)).into_owned(), at);
            }
        }
        Ok(Queue { entries: file.entries, by_file })
    }

    /// The line about the newest request for the note or for audio attached to it.
    pub fn line(&self, note: &Note) -> Option<String> {
        let at = self.by_file.get(nfc(&note.file_name).as_ref())?;
        Some(format!("retranscription: {}", self.entries[*at].describe()))
    }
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
