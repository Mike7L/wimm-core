//! What a window asks about the notes it shows.

use std::fs::File;
use std::io::ErrorKind;
use std::sync::Mutex;

use chrono::DateTime;
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::family::{fields, Fault};
use crate::journals_ops::plain_name;
use crate::library::NoteFile;
use crate::library_view::{self, Ask, Folder, Keep, Look, View, Views};
use crate::pictures::screenshot_names;
use crate::sidecar::Refusal;
use crate::store::extension_lowercased;
use crate::{lost_media, phone_create, view, NoteKind, Store};

pub(crate) const OPS: [&str; 7] =
    ["library_open", "library_view", "library_close", "library_find", "note_view", "phone_drafts", "lost_media"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Open {
    folder: Folder,
    keep: Keep,
    /// Keeps what `library_find` looks through.
    #[serde(default)]
    search: bool,
    /// Starts with what was read before, and leaves on the disk what it reads.
    #[serde(default)]
    kept: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Close {
    view: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Find {
    view: u64,
    query: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct One {
    file: String,
    folder: Folder,
    /// Also what only an open note shows, and the texts as an editor needs them.
    #[serde(default)]
    more: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Drafts {
    now: i64,
    files: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Lost {
    /// Without it nothing is written.
    #[serde(default)]
    apply: bool,
}

pub(crate) fn answer(store: &Store, views: &Mutex<Views>, op: &str, mut request: Map<String, Value>) -> Result<Value, Fault> {
    match op {
        "library_open" => {
            let q: Open = fields(request)?;
            let mut view = View::new(store.clone(), q.folder, q.keep, q.search);
            if q.kept {
                view = view.kept_on_disk().ok_or(Fault::Invalid)?;
            }
            Ok(json!({"view":library_view::open(views, view)}))
        }
        "library_view" => {
            let number = request.remove("view").and_then(|view| view.as_u64()).ok_or(Fault::Invalid)?;
            let look: Look = fields(request)?;
            if let Ask::Files(names) = &look.ask {
                names.iter().try_for_each(|name| plain_name(name))?;
            }
            Ok(library_view::with(views, number, |view| view.look(&look)).ok_or(Fault::UnknownView)??)
        }
        "library_close" => {
            let q: Close = fields(request)?;
            library_view::close(views, q.view);
            Ok(json!({}))
        }
        "library_find" => {
            let q: Find = fields(request)?;
            let found = library_view::with(views, q.view, |view| view.find(&q.query)).ok_or(Fault::UnknownView)?;
            let (files, left) = found.ok_or(Fault::Invalid)?;
            Ok(json!({"files":files, "left":left}))
        }
        "note_view" => {
            let q: One = fields(request)?;
            plain_name(&q.file)?;
            Ok(note(store, &q)?.unwrap_or_else(|| json!({"refused":"note_missing"})))
        }
        "phone_drafts" => {
            let q: Drafts = fields(request)?;
            q.files.iter().flatten().try_for_each(|name| plain_name(name))?;
            let now = DateTime::from_timestamp_millis(q.now).ok_or(Fault::Invalid)?;
            let drafts = phone_create::waiting(store, now, q.files)?;
            Ok(json!({"drafts":drafts}))
        }
        "lost_media" => {
            let q: Lost = fields(request)?;
            lost_media::run(store, q.apply)
        }
        _ => Err(Fault::UnknownOp),
    }
}

fn note(store: &Store, asked: &One) -> Result<Option<Value>, Fault> {
    let folder = match asked.folder {
        Folder::Recordings => store.recordings_dir(),
        Folder::Trash => store.trash_dir(),
    };
    let path = folder.join(&asked.file);
    if !path.is_file() || extension_lowercased(&path) == "json" {
        // A library that is away for a moment has lost nothing.
        let is_away = matches!(asked.folder, Folder::Recordings) && !folder.is_dir();
        return if is_away { Err(Fault::LibraryMissing) } else { Ok(None) };
    }
    // What the sidecar says is not nothing because it cannot be read.
    if let Err(error) = NoteFile::of(path.clone()).sidecar().map_or(Ok(()), |sidecar| File::open(sidecar).map(drop)) {
        if error.kind() != ErrorKind::NotFound {
            return Err(Fault::Note(Refusal::Unreadable));
        }
    }
    let pictures = match NoteKind::of(&path) {
        NoteKind::Image | NoteKind::Pdf => vec![asked.file.clone()],
        NoteKind::Audio => screenshot_names(&folder, &[&asked.file]).into_values().flatten().collect(),
        _ => Vec::new(),
    };
    Ok(view::note(store, &path, &pictures, asked.more))
}

#[cfg(test)]
mod tests;
