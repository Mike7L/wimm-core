//! What Swift asks about chats with agents, the evening journal, notes that lack their text, and the versions of a note.

use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::family::{ask_about_private_mode, fields, Fault};
use crate::history::{self, Origin};
use crate::sidecar::{Refusal, Sidecar};
use crate::store::{extension_lowercased, sidecar_path};
use crate::{catch_up, evening, sessions, Store};

pub(crate) const OPS: [&str; 12] = [
    "sessions_due", "sessions_import", "evening_open", "evening_digest", "evening_save", "evening_answer", "evening_close",
    "evening_photos", "catch_up_choose", "history_versions", "history_keep", "history_record",
];

/// These read the chats of agents, which private mode leaves alone. The rest is the user's own window on their own notes.
const NOT_IN_PRIVATE: [&str; 2] = ["sessions_due", "sessions_import"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Versions {
    file: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Keep {
    file: String,
    /// It is about to be replaced.
    text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    file: String,
    previous: String,
    new: String,
    source: Origin,
}

/// `now` is in the zone of the user's evenings: an offset alone does not know when the clock changes.
pub(crate) fn answer(store: &Store, op: &str, mut request: Map<String, Value>, now: DateTime<Local>) -> Result<Value, Fault> {
    ask_about_private_mode(op, &NOT_IN_PRIVATE, &mut request)?;
    match op {
        "sessions_due" => sessions::due(store, fields(request)?, now),
        "sessions_import" => sessions::import(store, fields(request)?, now),
        "evening_open" => evening::open(store, fields(request)?, now),
        "evening_digest" => evening::digest(fields(request)?),
        "evening_save" => evening::save(store, fields(request)?, now),
        "evening_answer" => evening::answer(store, fields(request)?, now),
        "evening_close" => evening::close(store, fields(request)?, now),
        "evening_photos" => evening::photos(store, fields(request)?),
        "catch_up_choose" => catch_up::choose(store, fields(request)?, now),
        "history_versions" => {
            let q: Versions = fields(request)?;
            plain_name(&q.file)?;
            Ok(json!({"versions":history::versions(store, &q.file)}))
        }
        "history_keep" => {
            let q: Keep = fields(request)?;
            plain_name(&q.file)?;
            history::keep(store, &q.file, &q.text, now).map_err(|_| Fault::Note(Refusal::NotSaved))?;
            Ok(json!({}))
        }
        "history_record" => {
            let q: Record = fields(request)?;
            plain_name(&q.file)?;
            let versions = history::record(store, &q.file, &q.previous, &q.new, q.source, now);
            let versions = versions.map_err(|_| Fault::Note(Refusal::NotSaved))?;
            Ok(json!({"versions":versions}))
        }
        _ => Err(Fault::UnknownOp),
    }
}

/// A file in `Recordings/`, not a path that leads out of it.
pub(crate) fn plain_name(name: &str) -> Result<(), Fault> {
    if Path::new(name).file_name() == Some(name.as_ref()) { Ok(()) } else { Err(Fault::Invalid) }
}

/// Of every file in `Recordings/`. No folder yet: none.
pub(crate) fn names(store: &Store) -> Result<Vec<String>, Fault> {
    let entries = match fs::read_dir(store.recordings_dir()) {
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries.map_err(|_| Fault::LibraryUnreadable)?,
    };
    let names: Result<Vec<_>, Fault> =
        entries.map(|entry| Ok(entry.map_err(|_| Fault::LibraryUnreadable)?.file_name().into_string().ok())).collect();
    Ok(names?.into_iter().flatten().collect())
}

/// What the sidecar of a note says. No sidecar says nothing; one that is broken is an error.
pub(crate) fn meta_of(note: &Path) -> Result<Sidecar, Refusal> {
    match fs::read(sidecar_path(note)) {
        Ok(bytes) if bytes.is_empty() => Ok(Sidecar::new()),
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| Refusal::Unreadable),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Sidecar::new()),
        Err(_) => Err(Refusal::Unreadable),
    }
}

/// The types of picture that can be a note.
pub(crate) fn is_image(file: &Path) -> bool {
    matches!(extension_lowercased(file).as_str(), "png" | "jpg" | "jpeg" | "heic" | "gif" | "webp")
}

#[cfg(test)]
#[path = "journals_ops/tests.rs"]
mod tests;
