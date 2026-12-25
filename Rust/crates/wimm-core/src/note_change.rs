//! Every change to a note's sidecar that this program's own work makes: what the recorder
//! and the importers know of a note, its transcripts, the texts of its pictures, its card.
//!
//! One request is one write. Everything that is not named stays, and whatever text is
//! replaced goes to the earlier ones (`runs`). What takes time — decoding, a model, reading
//! a picture — is done before, so the lock is held only for the change itself.

mod card;
mod fields;
mod media;
pub(crate) mod speakers;
mod transcript;

use std::path::{Path, PathBuf};

use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::identity::{iso8601, FILE_EXTENSION_KEY};
use crate::runs::NotAList;
use crate::sidecar::{self, Refusal, Sidecar};
use crate::store::{extension_lowercased, sidecar_path};
use crate::Store;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    /// Its name in `Recordings/`.
    file: String,
    /// The caller is making this note: the file may not be there yet.
    #[serde(default)]
    is_new: bool,
    change: Change,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Change {
    Fields(fields::Fields),
    Recorder(fields::Recorder),
    VoiceMemo(fields::VoiceMemo),
    Journal(fields::Journal),
    Live { text: String },
    Run(Box<transcript::Run>),
    Text { text: String, seconds: Option<f64> },
    Answer { text: String },
    Clear { reason: String },
    Split { transcript: String, split: Sidecar },
    SplitFailed { transcript: String, error: Option<String> },
    SplitSkipped { transcript: String, reason: String },
    Voices { created_at: String, voices: Vec<Value> },
    Speech { transcript: Option<String>, speech_status: Option<String>, found: Sidecar },
    Picture(media::Picture),
    Images { images: Vec<media::Image> },
    Document(Box<media::Document>),
    Card(Box<card::Card>),
    CardAgain {},
}

/// What a change may need to know of the note besides its sidecar.
struct Note<'a> {
    store: &'a Store,
    file: PathBuf,
    now: DateTime<Local>,
}

impl Note<'_> {
    fn stamp(&self) -> String {
        iso8601(self.now)
    }
}

/// What became of it. `Kept`: nothing was written, for the reason that it names.
type Outcome = Result<Done, Refusal>;

enum Done {
    Changed,
    Kept(&'static str),
}

impl From<NotAList> for Refusal {
    fn from(_: NotAList) -> Refusal {
        Refusal::Unreadable
    }
}

/// `is_written` is false also when the note says all of it already.
pub(crate) fn change(store: &Store, asked: Asked, now: DateTime<Local>) -> Result<Value, Refusal> {
    let name = Path::new(&asked.file);
    if name.file_name() != Some(name.as_os_str()) {
        return Err(Refusal::Missing);
    }
    let note = Note { store, file: store.recordings_dir().join(name), now };
    let path = sidecar_path(&note.file);
    let mut outcome = Ok(Done::Changed);
    let apply = |meta: &mut Sidecar| {
        outcome = asked.change.apply(meta, &note);
        let is_changed = matches!(outcome, Ok(Done::Changed));
        let extension = extension_lowercased(&note.file);
        if is_changed && !extension.is_empty() {
            meta.entry(FILE_EXTENSION_KEY).or_insert_with(|| json!(extension));
        }
        is_changed
    };
    let is_written = if asked.is_new {
        store.ensure_dirs().map_err(|_| Refusal::NotSaved)?;
        sidecar::mutate(&path, apply).map_err(|_| Refusal::NotSaved)?
    } else {
        let locked = sidecar::lock_existing(&note.file, &path)?;
        let mut meta = locked.fields.clone();
        apply(&mut meta) && locked.store(meta)?
    };
    let kept = match outcome? {
        Done::Changed => None,
        Done::Kept(why) => Some(why),
    };
    Ok(json!({"is_written":is_written, "kept":kept}))
}

impl Change {
    fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        match self {
            Change::Fields(fields) => fields.apply(meta, note),
            Change::Recorder(state) => state.apply(meta, note),
            Change::VoiceMemo(memo) => memo.apply(meta, note),
            Change::Journal(journal) => journal.apply(meta, note),
            Change::Live { text } => transcript::live(meta, &text),
            Change::Run(run) => run.apply(meta, note),
            Change::Text { text, seconds } => transcript::text(meta, &text, seconds, note),
            Change::Answer { text } => transcript::answer(meta, &text, note),
            Change::Clear { reason } => transcript::clear(meta, &reason, note),
            Change::Split { transcript, split } => speakers::split(meta, &transcript, split),
            Change::SplitFailed { transcript, error } => speakers::failed(meta, &transcript, error.as_deref(), note),
            Change::SplitSkipped { transcript, reason } => speakers::skipped(meta, &transcript, &reason, note),
            Change::Voices { created_at, voices } => speakers::voices(meta, &created_at, voices),
            Change::Speech { transcript, speech_status, found } => {
                speakers::speech(meta, transcript.as_deref(), speech_status.as_deref(), found)
            }
            Change::Picture(picture) => picture.apply(meta, note),
            Change::Images { images } => media::images(meta, images, note),
            Change::Document(document) => document.apply(meta, note),
            Change::Card(card) => card.apply(meta),
            Change::CardAgain {} => card::again(meta),
        }
    }
}

/// An object to be changed in place; anything else there is not ours to replace.
fn object<'a>(meta: &'a mut Sidecar, key: &str) -> Result<&'a mut Sidecar, Refusal> {
    let value = meta.entry(key).or_insert(Value::Null);
    if value.is_null() {
        *value = json!({});
    }
    value.as_object_mut().ok_or(Refusal::Unreadable)
}

#[cfg(test)]
#[path = "note_change/parity.rs"]
mod parity;
#[cfg(test)]
#[path = "note_change/tests.rs"]
mod tests;
