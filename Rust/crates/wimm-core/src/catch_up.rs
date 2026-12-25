//! Which notes still lack their text: recordings that no file run has transcribed, and pictures that nobody has read.
//! Both are made up for on the device itself, at the start and when notes arrive from another one.

use std::collections::HashSet;
use std::path::Path;

use chrono::{DateTime, Local, TimeDelta};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::evidence::{object, raw, Object};
use crate::family::Fault;
use crate::identity::date_from_file_name;
use crate::journals_ops::{is_image, meta_of, names, plain_name};
use crate::letters::{nfc, swift_trim, without_bom};
use crate::library::{files_with_media, SnapshotError};
use crate::retranscription::Queue;
use crate::runs::{is_audio, needs_file_run};
use crate::store::{file_base, strip_derived_audio_suffix};
use crate::Store;

/// Older notes are left as they are.
const SWEPT: TimeDelta = TimeDelta::days(14);
/// The live text of a younger recording may still be on its way.
const SETTLED: TimeDelta = TimeDelta::minutes(3);
/// Captions that programs write, in lower case.
const PLACEHOLDERS: [&str; 9] =
    ["foto", "photo", "фото", "image", "bild", "изображение", "screenshot", "скриншот", "bildschirmfoto"];

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum What {
    Transcripts,
    Pictures,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Choose {
    what: What,
    /// The names of notes that have just come. None: the whole library is looked through.
    files: Option<Vec<String>>,
    /// The recording that is being made.
    active: Option<String>,
}

/// The names of the notes to work on, in that order.
pub(crate) fn choose(store: &Store, asked: Choose, now: DateTime<Local>) -> Result<Value, Fault> {
    for name in asked.files.iter().flatten().chain(&asked.active) {
        plain_name(name)?;
    }
    let files = match asked.what {
        What::Transcripts => match transcripts(store, asked.files, asked.active.as_deref(), now)? {
            Ok(files) => files,
            Err(reason) => return Ok(json!({"refused":reason})),
        },
        What::Pictures => pictures(store, asked.files, now)?,
    };
    Ok(json!({"files":files}))
}

/// Oldest first. The inner error is the queue's: what ran before is unknown, so nothing is chosen.
fn transcripts(
    store: &Store, given: Option<Vec<String>>, active: Option<&str>, now: DateTime<Local>,
) -> Result<Result<Vec<String>, String>, Fault> {
    let settled = if given.is_some() { TimeDelta::zero() } else { SETTLED };
    let mut names = given.map_or_else(|| names(store), Ok)?;
    names.retain(|name| {
        let base = file_base(Path::new(name));
        is_audio(Path::new(name)) && strip_derived_audio_suffix(&base) == base && active != Some(name)
            && dated(name).is_some_and(|date| date >= now - SWEPT && now - date >= settled)
    });
    if names.is_empty() {
        return Ok(Ok(names));
    }
    let queue = match Queue::read(store) {
        Ok(queue) => queue,
        Err(reason) => return Ok(Err(reason)),
    };
    // A request that failed is there too: another try would fail again at each start.
    let asked: HashSet<_> = queue.entries().iter().map(|entry| nfc(entry.name())).collect();
    names.retain(|name| {
        let file = store.recordings_dir().join(name);
        !asked.contains(&nfc(name)) && meta_of(&file).is_ok_and(|meta| needs_file_run(&file, &meta))
    });
    names.sort();
    Ok(Ok(names))
}

fn dated(name: &str) -> Option<DateTime<Local>> {
    name.starts_with("Wimm_").then(|| date_from_file_name(Path::new(name))).flatten()
}

/// Newest first; given ones in the order given, whatever their date.
fn pictures(store: &Store, given: Option<Vec<String>>, now: DateTime<Local>) -> Result<Vec<String>, Fault> {
    let is_given = given.is_some();
    let mut names = match given {
        Some(names) => names,
        // The library's own rule says which picture is a note: a recording's screenshot is none.
        None => match files_with_media(store) {
            Ok(files) => files.iter().filter_map(|(path, _)| Some(path.file_name()?.to_str()?.to_string())).collect(),
            Err(SnapshotError::Missing) => Vec::new(),
            Err(SnapshotError::Unreadable) => return Err(Fault::LibraryUnreadable),
        },
    };
    names.retain(|name| {
        is_image(Path::new(name))
            && (is_given || dated(name).is_some_and(|date| date >= now - SWEPT))
            && meta_of(&store.recordings_dir().join(name)).is_ok_and(|meta| is_unread(&meta))
    });
    if !is_given {
        names.sort_by(|a, b| b.cmp(a));
    }
    Ok(names)
}

/// A picture without any text has an empty `ocr`, so that it is not read again.
fn is_unread(meta: &Object) -> bool {
    let transcription = meta.get("transcription");
    let texts = [
        transcription.and_then(Value::as_str).map(without_bom),
        transcription.and_then(Value::as_object).and_then(|run| raw(run, "transcript")),
        object(meta, "document").and_then(|document| raw(document, "text")),
    ];
    let says_nothing = |text: &str| {
        let text = swift_trim(text);
        text.is_empty() || PLACEHOLDERS.contains(&nfc(&text.to_lowercase()).as_ref())
    };
    !meta.contains_key("ocr") && texts.into_iter().flatten().all(says_nothing)
}

#[cfg(test)]
#[path = "catch_up/tests.rs"]
mod tests;
