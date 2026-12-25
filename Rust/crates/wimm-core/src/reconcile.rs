//! Repairs of the registry and the document that need no model: `wimm-cli secretary reconcile`, and the part of
//! it that every pass does on its way (`apply.rs`). A note that Wimm's Trash proves deleted is marked so in its
//! row, a row whose media file has another name now follows it, and citations get the links they miss.
//!
//! No status and no reading evidence changes here, and nothing a note holds. Swift's results, recorded before this
//! replaced `SecretaryLibraryReconciliation`, are in `tests/swift_reconcile.json`.
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::citation_links::{self, Links};
use crate::letters::nfc;
use crate::library::files_with_media;
use crate::marks::{Marks, Status};
use crate::prepare::{add, bytes, flag, id, is_active, is_removed, is_same_folder, text, words, Row};
use crate::receipts::digest;
use crate::registry::{self, percent_decoded, target, Registry};
use crate::registry_edit::{patched, pretty, Author, Updates};
use crate::sidecar::write_atomically;
use crate::store::sidecar_path;
use crate::waiting::is_derived_audio;
use crate::workspace::{back_up, berlin_day, replace, run_id, RunLock, Workspace};
use crate::Store;

pub(crate) const METHOD: &str = "Wimm applied version-checked source decisions and verified library state";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    document: PathBuf,
    apply: bool,
    /// Sources marked removed or unindexed that the user wants back, when one visible note owns their sidecar.
    relink: Vec<String>,
    /// Seconds east of UTC, for the names of the run and of the document's copy.
    pub(crate) utc_offset: i32,
}

/// What Wimm did to the registry, the document's links and the marks.
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Bookkeeping {
    pub(crate) requested: usize,
    /// Marks.
    pub(crate) stored: usize,
    pub(crate) stored_sources: BTreeSet<String>,
    pub(crate) registry_updated: usize,
    pub(crate) references_added: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) registry_backup: Option<String>,
    /// Notes found in Wimm's Trash.
    pub(crate) removed_sources: BTreeSet<String>,
    /// Rows that follow their note to another file.
    #[serde(skip_serializing_if = "BTreeSet::is_empty")]
    pub(crate) remapped_sources: BTreeSet<String>,
    pub(crate) findings: Vec<String>,
}

/// Without `apply` nothing is written, and the findings are those that would be left. `tag` makes the run's name
/// one of a kind.
pub fn reconcile(store: &Store, asked: &Request, now: DateTime<FixedOffset>, tag: &str) -> Result<Bookkeeping, String> {
    let workspace = Workspace::of(&asked.document)?;
    let run = format!("{}-reconcile", run_id(now, tag));
    let _lock = asked.apply.then(|| RunLock::acquire(&workspace.runs(), &run)).transpose()?;
    let path = registry::path(&asked.document);
    let (document, rows) = (bytes(&asked.document)?, bytes(&path)?);
    let before = words(&asked.document, &document)?;
    let registry = Registry::parse(&rows)?;
    registry.check_counts()?;
    let marks = Marks::read(store)?;

    let day = berlin_day(now);
    let folder = asked.document.parent().unwrap_or(Path::new("/"));
    let mut updates = removals(store, folder, &registry.rows, &day);
    let removed_sources = updates.keys().cloned().collect();
    let mut library = Library { shelf: Shelf::new(store, folder), notes: notes(store)?, rows: &registry.rows, run: &run, day: &day };
    let mut remapped = library.renamed(&marks);
    remapped.extend(library.shown_again(&asked.relink));
    let remapped_sources = remapped.keys().cloned().collect();
    updates.extend(remapped);

    // `parse` found it to be UTF-8.
    let next = patched(&String::from_utf8_lossy(&rows), &registry, &updates, &Author { run: &run, day: &day, method: METHOD })?;
    let after = Registry::parse(next.as_bytes())?;
    let links = citation_links::missing(before, &after.rows);
    let repaired = format!("{before}{}", links.added);
    let mut done = Bookkeeping {
        registry_updated: updates.len(),
        references_added: links.ids.len(),
        removed_sources,
        remapped_sources,
        findings: links.findings(),
        ..Bookkeeping::default()
    };
    done.findings.extend(citation_links::findings(&repaired, &after.rows, &marks, folder));
    let (has_rows, has_links) = (next.as_bytes() != rows, repaired != before);
    if !asked.apply || !(has_rows || has_links) {
        return Ok(done);
    }

    let audit = audit(&run, &registry, &rows, &document, &updates, &links);
    let name = format!("secretary/runs/{run}/registry-before-host.json");
    let failed = |error: std::io::Error| format!("What changes could not be saved first ({error}); nothing applied.");
    fs::create_dir_all(workspace.runs().join(&run)).map_err(failed)?;
    write_atomically(&workspace.root.join(&name), pretty(&audit, 0).as_bytes(), None).map_err(failed)?;
    if has_links {
        back_up(&asked.document, &document, &workspace.root, now).map_err(failed)?;
    }
    if bytes(&path)? != rows || bytes(&asked.document)? != document {
        return Err("Registry or document changed while it was reconciled; nothing applied.".into());
    }
    if has_rows {
        replace(&path, next.as_bytes()).map_err(|error| format!("The registry was not written ({error}). Nothing applied."))?;
    }
    if has_links {
        let kept = if has_rows { "The registry was." } else { "Nothing applied." };
        replace(&asked.document, repaired.as_bytes()).map_err(|error| format!("The document was not written ({error}). {kept}"))?;
    }
    done.registry_backup = Some(name);
    Ok(done)
}

/// The rows that change, as they were, and what the files were before.
pub(crate) fn audit(run: &str, registry: &Registry, rows: &[u8], document: &[u8], updates: &Updates, links: &Links) -> Value {
    json!({
        "run_id":run, "registry_sha256":digest(rows), "document_sha256":digest(document),
        "document_bytes":document.len(), "added_definitions":links.ids,
        "sources":registry.rows.iter().filter(|row| updates.contains_key(id(row))).collect::<Vec<_>>(),
        "counts":registry.root.get("counts"), "updated_on":registry.root.get("updated_on"),
        "batches_count":registry.root.get("batches").and_then(Value::as_array).map_or(0, Vec::len),
    })
}

/// Which rows are of this library. Nearly all name one folder, so each folder is looked at once.
struct Shelf<'a> {
    folder: &'a Path,
    recordings: PathBuf,
    known: HashMap<PathBuf, bool>,
}

impl<'a> Shelf<'a> {
    /// `folder` is the document's.
    fn new(store: &Store, folder: &'a Path) -> Shelf<'a> {
        Shelf { folder, recordings: store.recordings_dir(), known: HashMap::new() }
    }

    /// The row's sidecar, which may be gone.
    fn sidecar(&mut self, row: &Row) -> Option<PathBuf> {
        let sidecar = target(self.folder, &percent_decoded(text(row, "path")?)?);
        let parent = sidecar.parent()?;
        let is_here = *self.known.entry(parent.into()).or_insert_with(|| is_same_folder(parent, &self.recordings));
        is_here.then_some(sidecar)
    }
}

/// Rows of notes that were deleted. Only Wimm's own Trash proves it: the note's sidecar is there, nothing of the
/// note is left among the recordings, and it is the same note.
pub(crate) fn removals(store: &Store, folder: &Path, rows: &[Row], day: &str) -> Updates {
    let mut shelf = Shelf::new(store, folder);
    let mut removed = Updates::new();
    for row in rows.iter().filter(|row| !flag(row, "removed_from_wimm")) {
        let Some(sidecar) = shelf.sidecar(row).filter(|sidecar| !sidecar.exists()) else { continue };
        let Some(name) = sidecar.file_name().and_then(|name| name.to_str()) else { continue };
        let Some(stem) = name.strip_suffix(".meta.json") else { continue };
        const MEDIA: [&str; 12] = ["metadata.json", "m4a", "caf", "wav", "mp3", "txt", "md", "pdf", "heic", "png", "jpg", "jpeg"];
        let named = text(row, "note_file").and_then(|file| Path::new(file).file_name()).map(|file| shelf.recordings.join(file));
        let is_left = |ending: &&str| shelf.recordings.join(format!("{stem}.{ending}")).exists();
        if named.is_some_and(|file| file.exists()) || MEDIA.iter().any(is_left) {
            continue;
        }
        let Ok(bytes) = fs::read(store.trash_dir().join(name)) else { continue };
        let Ok(Value::Object(trashed)) = serde_json::from_slice(&bytes) else { continue };
        let identity = trashed.get("recordingId").or(trashed.get("syncId")).and_then(Value::as_str).filter(|identity| !identity.is_empty());
        let is_same_note = match identity {
            Some(identity) => text(row, "recording_id").is_none_or(|expected| expected == identity),
            // Old imports have no name of their own: then the sidecar must be the one that was read.
            None => text(row, "sha256").is_some_and(|sha256| sha256.to_lowercase() == digest(&bytes)),
        };
        if !is_same_note {
            continue;
        }
        let proof = if identity.is_some() { "" } else { " (sidecar matches registry sha256)" };
        let mut next = row.clone();
        next.insert("removed_from_wimm".into(), json!({
            "date":day, "reason":format!("Confirmed deleted in Wimm Trash{proof}"), "recording_id":identity, "trashed_at":trashed.get("trashedAt"),
        }));
        removed.insert(id(row).into(), next);
    }
    removed
}

/// The library's notes: the composed name of the file, and of its sidecar.
fn notes(store: &Store) -> Result<HashMap<String, String>, String> {
    let files = files_with_media(store).map_err(|_| "The library cannot be read; nothing applied.")?;
    // The library lists the small copy of a recording that is gone; it is no note to follow.
    let files = files.into_iter().map(|(path, _)| path).filter(|path| !is_derived_audio(path));
    Ok(files.filter_map(|path| Some((name(&path)?, name(&sidecar_path(&path))?))).collect())
}

fn name(path: &Path) -> Option<String> {
    Some(nfc(path.file_name()?.to_str()?).into_owned())
}

struct Library<'a> {
    shelf: Shelf<'a>,
    notes: HashMap<String, String>,
    rows: &'a [Row],
    run: &'a str,
    day: &'a str,
}

impl Library<'_> {
    /// Rows that wait for a pass and name a file that is no note, while the one mark of the source is on a note
    /// with the row's sidecar.
    fn renamed(&mut self, marks: &Marks) -> Updates {
        let marked = marks.files_of_sources();
        let mut updates = Updates::new();
        for row in self.rows {
            if text(row, "status") != Some("pending") || flag(row, "primary_text_read") || is_removed(row) || is_active(row) {
                continue;
            }
            let Some([file]) = marked.get(id(row)).map(Vec::as_slice) else { continue };
            let is_pending = marks.of_file(file).is_some_and(|mark| mark.status == Status::Pending);
            let is_named = file_of(row).is_some_and(|file| self.notes.contains_key(&file));
            if !is_pending || is_named {
                continue;
            }
            let sidecar = self.sidecar(row);
            if sidecar.is_none() || sidecar.as_ref() != self.notes.get(file) {
                continue;
            }
            if self.rows.iter().any(|other| id(other) != id(row) && file_of(other).as_ref() == Some(file)) {
                continue;
            }
            let reason = "Unique existing pending source mark and identical sidecar bind this source to the current journal anchor; no reading or status change.";
            updates.insert(id(row).into(), self.moved(row, file, "media_file_history", json!({"reason":reason})));
        }
        updates
    }

    /// The `named` rows that are marked removed or unindexed though one visible note, which no other row has, owns
    /// their sidecar: a note taken out of the Trash, one that became text after its recording was lost, a former
    /// attachment. The user's decision of 2026-11-14.
    fn shown_again(&mut self, named: &[String]) -> Updates {
        let named: HashSet<&str> = named.iter().map(|id| id.trim()).collect();
        let claimed: HashSet<String> = self.rows.iter().filter(|row| !is_removed(row)).filter_map(file_of).collect();
        let mut updates = Updates::new();
        for row in self.rows.iter().filter(|row| named.contains(id(row)) && is_removed(row) && !is_active(row)) {
            let Some(sidecar) = self.sidecar(row) else { continue };
            let owners: Vec<&String> = self.notes.iter().filter(|(_, of_note)| **of_note == sidecar).map(|(file, _)| file).collect();
            let [file] = owners[..] else { continue };
            if claimed.contains(file) {
                continue;
            }
            let was = |key: &str| row.get(key).cloned().unwrap_or_default();
            let reason = "Sidecar belongs to exactly one visible journal note again; source rebound and flag lifted (user decision 2026-11-14). No status or reading change.";
            let entry = json!({"removed_from_wimm":was("removed_from_wimm"), "wimm_unindexed":was("wimm_unindexed"), "reason":reason});
            let mut next = self.moved(row, file, "visibility_history", entry);
            next.remove("removed_from_wimm");
            next.remove("wimm_unindexed");
            updates.insert(id(row).into(), next);
        }
        updates
    }

    /// The composed name of the row's sidecar, if it is there.
    fn sidecar(&mut self, row: &Row) -> Option<String> {
        name(&self.shelf.sidecar(row).filter(|sidecar| sidecar.exists())?)
    }

    /// The row with `file` as its note, and one more `entry` in its history.
    fn moved(&self, row: &Row, file: &str, history: &str, mut entry: Value) -> Row {
        entry["run_id"] = json!(self.run);
        entry["date"] = json!(self.day);
        entry["previous_file"] = row.get("note_file").cloned().unwrap_or_default();
        entry["file"] = json!(file);
        let mut next = row.clone();
        add(&mut next, history, entry);
        next.insert("note_file".into(), json!(file));
        next
    }
}

fn file_of(row: &Row) -> Option<String> {
    text(row, "note_file").map(|file| nfc(file).into_owned())
}
