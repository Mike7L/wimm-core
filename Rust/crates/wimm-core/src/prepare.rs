//! A packet for a secretary's pass: which notes it carries, in full, with the document's blocks and the
//! questions that belong to them. No model, and nothing is written: the marks, the registry
//! and the pass boundary change only when an answer is applied.
//!
//! A note is offered whole or not at all. Each one that stays out is named with the reason, so that no
//! note is taken for read. Swift's answers, recorded before this replaced `SecretaryPacket.prepare`,
//! are in `tests/swift_packet.json`.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Local, TimeDelta, Utc};
use serde::{Deserialize, Serialize, Serializer};
use serde_json::{json, Map, Value};

use crate::document::{Snapshot, LINE_ENDS};
use crate::earlier_passes::{version, EarlierPasses, SKIP_AFTER};
use crate::evidence::{iso, object, raw, read_with_receipt, trimmed, Source};
use crate::fingerprint::Fingerprint;
use crate::letters::nfc;
use crate::library::{files_with_media, listed_note, load_note, stable_id, Note, NoteFile, NoteKind, SnapshotError};
use crate::marks::{state_lines, Mark, Marks, Status};
use crate::packet;
use crate::receipts::{PartialView, ReadReceipt};
use crate::registry::{self, place, spelled, whole, Holds, Registry};
use crate::retranscription::Queue;
use crate::review_queue::QUEUE;
use crate::store::{extension_lowercased, is_listed_extension, preview_image_session_base, sidecar_path, AUDIO_EXTENSIONS};
use crate::waiting::{has_new_words, is_derived_audio, modified, waits};
use crate::workspace::Workspace;
use crate::Store;

pub(crate) type Row = Map<String, Value>;

/// A journal of an agent's session that was written to this lately may still be growing.
const QUIET: TimeDelta = TimeDelta::hours(1);
/// Of a note too large for any packet: this much of its beginning and of its end.
const PREVIEW_BYTES: usize = 2_000;
pub(crate) const QUESTION_BYTES: usize = 24_000;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub(crate) document: PathBuf,
    /// The document's name in the workspace, as the packet shows it.
    pub(crate) name: String,
    pub(crate) run: String,
    /// Milliseconds since 1970.
    pub(crate) now: i64,
    pub(crate) source_bytes: usize,
    pub(crate) document_bytes: usize,
    pub(crate) offer: Offer,
    /// Also the notes that earlier passes skipped or left unfinished.
    pub(crate) retry: bool,
    pub(crate) max_sources: Option<usize>,
    /// The reader can look at a picture itself, so one without words is offered too.
    pub(crate) admit_images: bool,
}

/// Which notes are offered.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Offer {
    /// What changed since the last pass.
    Changed,
    /// These rows of the registry. All must get in.
    Samples(HashSet<String>),
    /// The registry's rows that nobody has read, without these.
    Unread(HashSet<String>),
}

#[derive(Debug, Serialize)]
pub struct Packet {
    /// The packet as JSON text, with the lists of what stayed out.
    pub payload: String,
    /// One for each note, in the packet's order.
    pub receipts: Vec<ReadReceipt>,
    /// By source: notes shown only in part.
    pub previews: HashMap<String, ReadReceipt>,
    /// Rows for notes that the registry does not have, as JSON text.
    pub new_sources: String,
    /// Only for the comparison with what Swift listed.
    #[serde(skip)]
    pub waiting: Vec<WaitingNote>,
    /// The files the packet was made from: an answer is applied only to these versions.
    #[serde(serialize_with = "in_base64")]
    pub document: Vec<u8>,
    #[serde(serialize_with = "in_base64")]
    pub registry: Vec<u8>,
    #[serde(serialize_with = "in_base64")]
    pub queue: Vec<u8>,
}

/// What waited for a pass.
#[derive(Debug, Serialize)]
pub struct WaitingNote {
    pub file: String,
    /// Milliseconds since 1970, cut: a boundary later than the note would skip it.
    pub changed: i64,
    pub mark_text: Option<String>,
    pub mark_analysis: Option<String>,
}

#[derive(Debug)]
pub enum Refusal {
    /// Nothing waits.
    Nothing,
    LibraryMissing,
    LibraryUnreadable,
    /// In words, which may name files and rows.
    Because(String),
}

impl From<String> for Refusal {
    fn from(reason: String) -> Refusal {
        Refusal::Because(reason)
    }
}

pub fn prepare(store: &Store, asked: &Request) -> Result<Packet, Refusal> {
    let now = DateTime::from_timestamp_millis(asked.now).ok_or_else(|| "The packet has no time.".to_string())?;
    let workspace = Workspace::of(&asked.document)?;
    let folder = asked.document.parent().unwrap_or(Path::new("/"));
    let registry_bytes = bytes(&registry::path(&asked.document))?;
    let registry = Registry::parse(&registry_bytes)?;
    registry.check_counts()?;
    // An answer is written to all of these, so whether it can be is known before a model is paid.
    registry.check_batches()?;
    let document_bytes = bytes(&asked.document)?;
    let document = Snapshot::new(words(&asked.document, &document_bytes)?);
    let queue_path = workspace.root.join(QUEUE);
    let queue = bytes_if_any(&queue_path)?;
    let queue_text = words(&queue_path, &queue)?;
    let log = workspace.root.join("secretary/change_log.md");
    words(&log, &bytes_if_any(&log)?)?;

    let marks = Marks::read(store)?;
    let since = marks.pass.as_ref().map_or(DateTime::<Utc>::MIN_UTC, |pass| pass.as_of.to_utc());
    let picked = pick(asked, &registry, &marks, &workspace)?;
    let changed = changed(store, &registry, folder, picked.as_ref(), since)?;
    let holds = Holds::of(&registry, folder);

    let mut journals = 0;
    let (mut offered, mut waiting) = (Vec::new(), Vec::new());
    for candidate in changed {
        let mark = marks.of_file(&candidate.name);
        let is_changed = candidate.changed >= since;
        let is_journal = is_changed && is_growing_journal(&candidate, now);
        journals += usize::from(is_journal);
        let is_due = is_changed && candidate.waits(mark, since);
        if is_due && holds.of_note(&candidate.name, &candidate.sidecar).is_none() {
            waiting.push(WaitingNote {
                file: candidate.name.clone(),
                changed: candidate.changed.timestamp_millis(),
                mark_text: mark.map(|mark| mark.text.clone()),
                mark_analysis: mark.map(|mark| mark.analysis.clone()),
            });
        }
        let is_offered = match &picked {
            None => is_due && !is_journal,
            Some(picked) => picked.files.contains(nfc(&candidate.name).as_ref()),
        };
        if is_offered {
            offered.push(candidate);
        }
    }
    if picked.is_some() {
        journals = 0;
    }

    let earlier = if asked.retry { EarlierPasses::default() } else { EarlierPasses::read(&workspace, &document, &queue) };
    let desk = Desk {
        store,
        asked,
        marked: marks.files_of_sources(),
        marks: Ok(marks),
        requests: Queue::read(store),
        rows: Rows::of(&registry, folder),
        holds,
        earlier,
        is_own_library: is_same_folder(&store.recordings_dir(), &workspace.root.join("recordings")),
        last_number: registry.max_number,
        is_picked: picked.is_some(),
    };
    let mut chosen = Chosen::default();
    if let Some(large) = desk.fill(&mut chosen, &offered, None)? {
        chosen = Chosen::default();
        desk.fill(&mut chosen, &offered, Some(large))?;
    }
    if chosen.sources.is_empty() && chosen.previews.is_empty() {
        return Err(chosen.why_empty());
    }
    if let Some(picked) = picked.filter(|picked| picked.all) {
        let got: HashSet<&String> = chosen.sources.iter().map(|source| &source.id).collect();
        let mut missing: Vec<&str> = picked.ids.iter().filter(|id| !got.contains(id)).map(String::as_str).collect();
        if !missing.is_empty() {
            missing.sort_unstable();
            return Err(Refusal::Because(format!("Sample sources unavailable or over budget: {}.", missing.join(", "))));
        }
    }

    let texts: Vec<&str> = chosen.sources.iter().map(|source| source.text.as_str()).collect();
    let ids: Vec<String> = chosen.sources.iter().map(|source| source.id.clone()).collect();
    let own: Vec<_> = texts.iter().map(|text| packet::evidence_terms(text)).collect();
    let pooled = texts.iter().flat_map(|text| packet::words(text)).collect();
    let mut blocks = packet::choose(&document, &ids, &own, &pooled, asked.document_bytes);
    packet::add_named_matters(&document, &texts, &mut blocks);
    let questions = packet::questions(queue_text, &document, &blocks, &texts, QUESTION_BYTES);
    let voices = packet::voice_cards(&texts, &asked.document);

    let files: HashSet<&str> = chosen.sources.iter().map(|source| source.file.as_str()).collect();
    let remaining = waiting.iter().filter(|note| !files.contains(note.file.as_str())).count();
    let sources: Value =
        chosen.sources.iter().map(|source| json!({"source":source.id, "previous":source.previous, "full_text":source.text})).collect();
    let mut payload = json!({
        "run":asked.run, "as_of":iso(now.with_timezone(&Local)), "document":asked.name, "response_format":2,
        "sources":sources, "selected_count":chosen.sources.len(), "remaining":remaining,
        "document_blocks":packet::blocks(&document, &blocks), "outline":packet::outline(&document), "outline_truncated":false,
        "source_text_truncated":false, "solo_large_source":chosen.bytes > asked.source_bytes, "review_queue":questions,
        "blocked_sources":chosen.blocked, "held_sources":chosen.held, "no_text_sources":chosen.no_text,
        "viewing_sources":chosen.viewing, "skipped_sources":chosen.skipped, "unfinished_sources":chosen.unfinished,
        "oversize_previews":chosen.previews, "session_journals_waiting":journals,
    });
    if !voices.is_empty() {
        payload["voice_cards"] = Value::Object(voices);
    }
    Ok(Packet {
        payload: payload.to_string(),
        receipts: chosen.sources.drain(..).map(|source| source.receipt).collect(),
        previews: chosen.preview_receipts,
        new_sources: Value::Array(chosen.new_sources).to_string(),
        waiting,
        document: document_bytes,
        registry: registry_bytes,
        queue,
    })
}

// MARK: - Which notes

/// Rows of the registry a caller asked for.
struct Picked {
    ids: HashSet<String>,
    /// Their notes, by composed name.
    files: HashSet<String>,
    /// A packet without one of them is no answer.
    all: bool,
}

fn pick(asked: &Request, registry: &Registry, marks: &Marks, workspace: &Workspace) -> Result<Option<Picked>, Refusal> {
    let (ids, all) = match &asked.offer {
        Offer::Changed => return Ok(None),
        Offer::Samples(ids) => (ids.clone(), true),
        Offer::Unread(without) => {
            let recordings = workspace.root.join("recordings");
            let unread = registry.rows.iter().filter(|row| is_unread(row, &recordings, marks)).map(id);
            (unread.filter(|id| !without.contains(*id)).map(String::from).collect(), false)
        }
    };
    if ids.is_empty() {
        return Err(Refusal::Nothing);
    }
    let rows: Vec<&Row> = registry.rows.iter().filter(|row| ids.contains(id(row))).collect();
    let files: HashSet<String> = rows.iter().filter_map(|row| Some(nfc(text(row, "note_file")?).into_owned())).collect();
    if rows.len() != ids.len() || files.len() != ids.len() {
        return Err(Refusal::Because("Sample IDs must identify distinct registry notes with a media file.".into()));
    }
    Ok(Some(Picked { ids, files, all }))
}

/// A row that waits and whose text nobody has read. One that failed counts when its note has a new text since.
fn is_unread(row: &Row, recordings: &Path, marks: &Marks) -> bool {
    let Some(file) = text(row, "note_file").filter(|file| !file.is_empty()) else { return false };
    let is_open = match text(row, "status") {
        Some("pending") => !flag(row, "primary_text_read"),
        Some("failed") => !file.contains('/') && has_new_text(&recordings.join(file), marks),
        _ => false,
    };
    // Any hold of the user's, also one that `Holds` does not take because its row is not complete.
    let hold = row.get("user_exclusion").and_then(Value::as_object);
    let is_held = hold.is_some_and(|hold| hold.get("active").and_then(whole) == Some(1) && text(hold, "authority") == Some("user"));
    is_open && !is_held && !is_removed(row)
}

/// Whether a note marked `failed` got other words since: a new comma counts, for the mark was about the reading.
fn has_new_text(path: &Path, marks: &Marks) -> bool {
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or_default();
    let Some(mark) = marks.of_file(name).filter(|mark| mark.status == Status::Failed && path.exists()) else { return false };
    let kind = NoteKind::of(path);
    let source = Source::of_file(path, kind);
    has_new_words(&source, path, kind, mark.marked_at.to_utc()) && Fingerprint::of_source(&source).text != mark.text
}

pub(crate) struct Candidate {
    path: PathBuf,
    pub(crate) name: String,
    /// `None` for a file the library lists only as a part of another note. It is offered by name and never
    /// waits for a pass, as in `waiting`; Swift counted it when it was asked for.
    file: Option<NoteFile>,
    pub(crate) sidecar: PathBuf,
    changed: DateTime<Utc>,
}

/// The library's notes that changed since the last pass, or the picked ones, the newest first.
fn changed(
    store: &Store, registry: &Registry, folder: &Path, picked: Option<&Picked>, since: DateTime<Utc>,
) -> Result<Vec<Candidate>, Refusal> {
    let files = files_with_media(store).map_err(|error| match error {
        SnapshotError::Missing => Refusal::LibraryMissing,
        SnapshotError::Unreadable => Refusal::LibraryUnreadable,
    })?;
    let mut candidates: Vec<Candidate> = files.into_iter().filter_map(|(path, file)| Candidate::of(path, Some(file))).collect();
    if let Some(picked) = picked.filter(|picked| !picked.all) {
        let known: HashSet<String> = candidates.iter().map(|candidate| nfc(&candidate.name).into_owned()).collect();
        let rows = registry.rows.iter().filter(|row| picked.ids.contains(id(row)));
        candidates.extend(rows.filter_map(|row| attachment(store, row, folder, &known)));
    }
    candidates.retain(|candidate| {
        candidate.changed >= since || picked.is_some_and(|picked| picked.files.contains(nfc(&candidate.name).as_ref()))
    });
    // Swift compares times to the microsecond.
    let micros = |candidate: &Candidate| (candidate.changed + TimeDelta::nanoseconds(500)).timestamp_micros();
    candidates.sort_by_cached_key(|candidate| std::cmp::Reverse((micros(candidate), stable_id(store, &candidate.path))));
    Ok(candidates)
}

impl Candidate {
    pub(crate) fn of(path: PathBuf, mut file: Option<NoteFile>) -> Option<Candidate> {
        let name = path.file_name()?.to_str()?.to_string();
        // The small copy of a recording that is gone: Swift does not list it, so no pass offers it.
        if is_derived_audio(&path) {
            return None;
        }
        let known = file.as_ref().and_then(|file| file.sidecar());
        let sidecar = known.map_or_else(|| sidecar_path(&path), Path::to_path_buf);
        let changed = [&path, &sidecar].into_iter().filter_map(|path| modified(path)).max()?;
        if let Some(file) = &mut file {
            file.set_sidecar(Some(sidecar.clone()));
        }
        Some(Candidate { path, name, file, sidecar, changed })
    }

    fn waits(&self, mark: Option<&Mark>, since: DateTime<Utc>) -> bool {
        let source = Source::of_file(&self.path, NoteKind::of(&self.path));
        self.file.as_ref().is_some_and(|file| waits(&source, &self.path, file, mark, since))
    }

    pub(crate) fn note(&self, store: &Store) -> Option<Note> {
        match &self.file {
            Some(file) => listed_note(store, file),
            None => load_note(store, &self.path),
        }
    }
}

/// A row's own file that the library shows only under another note, such as an attached document. A text
/// or a document named `…_mini` is one too; Swift took it for a small copy of a recording.
pub(crate) fn attachment(store: &Store, row: &Row, folder: &Path, known: &HashSet<String>) -> Option<Candidate> {
    let name = text(row, "note_file").filter(|name| !name.contains('/') && !known.contains(nfc(name).as_ref()))?;
    let path = store.recordings_dir().join(name);
    let sidecar = sidecar_path(&path);
    let is_its_own = place(folder, text(row, "path")?)? == spelled(&sidecar);
    if !is_its_own || !is_listed_extension(&extension_lowercased(&path)) || !path.is_file() {
        return None;
    }
    // A page picture of a document or of a recording that is here is no source of its own.
    let is_page = preview_image_session_base(&path).is_some_and(|base| {
        let main = |extension: &str| store.recordings_dir().join(format!("{base}.{extension}")).exists();
        main("pdf") || AUDIO_EXTENSIONS.iter().any(|extension| main(extension))
    });
    let is_canceled = Source::of_file(&path, NoteKind::of(&path)).is_canceled();
    if is_page || is_canceled { None } else { Candidate::of(path, None) }
}

/// An imported journal of an agent's session that was rewritten within the last hour. Every rewrite
/// would put it back into the queue.
fn is_growing_journal(candidate: &Candidate, now: DateTime<Utc>) -> bool {
    if !modified(&candidate.path).is_some_and(|modified| now - modified < QUIET) {
        return false;
    }
    let source = Source::of_file(&candidate.path, NoteKind::Document);
    let origin = object(&source.meta, "origin").and_then(|origin| raw(origin, "source"));
    origin == Some("studio-session-import") || has_journal_header(&candidate.path)
}

/// Imports from before that key: `# title`, then `Сессия Codex <uuid>`.
fn has_journal_header(path: &Path) -> bool {
    let mut start = Vec::new();
    let read = fs::File::open(path).and_then(|file| file.take(1024).read_to_end(&mut start));
    if extension_lowercased(path) != "txt" || read.is_err() {
        return false;
    }
    let start = String::from_utf8_lossy(&start);
    let mut lines = start.split(LINE_ENDS).filter(|line| !line.is_empty());
    let is_titled = lines.next().is_some_and(|line| line.starts_with("# "));
    let session = lines.next().and_then(|line| line.strip_prefix("Сессия ")).and_then(|line| line.split_once(' '));
    is_titled
        && session.is_some_and(|(agent, id)| {
            ["Codex", "Claude", "Cursor", "Antigravity"].contains(&agent) && id.len() == 36 && uuid::Uuid::try_parse(id).is_ok()
        })
}

// MARK: - What gets into the packet

/// The registry's rows by the sidecar they name, in the registry's order.
struct Rows<'a>(HashMap<String, Vec<&'a Row>>);

impl<'a> Rows<'a> {
    fn of(registry: &'a Registry, folder: &Path) -> Rows<'a> {
        let mut rows: HashMap<String, Vec<&Row>> = HashMap::new();
        for row in &registry.rows {
            if let Some(sidecar) = text(row, "path").and_then(|path| place(folder, path)) {
                rows.entry(sidecar).or_default().push(row);
            }
        }
        Rows(rows)
    }
}

struct Desk<'a> {
    store: &'a Store,
    asked: &'a Request,
    marks: Result<Marks, String>,
    /// The notes whose marks name a row, by its id.
    marked: HashMap<String, Vec<String>>,
    requests: Result<Queue, String>,
    rows: Rows<'a>,
    holds: Holds,
    earlier: EarlierPasses,
    /// The workspace's `recordings` is this library.
    is_own_library: bool,
    /// The highest `S<n>` in the registry.
    last_number: i64,
    is_picked: bool,
}

#[derive(Default)]
struct Chosen {
    sources: Vec<SourceText>,
    bytes: usize,
    new_sources: Vec<Value>,
    previews: Vec<Value>,
    preview_receipts: HashMap<String, ReadReceipt>,
    blocked: Vec<Value>,
    held: Vec<Value>,
    no_text: Vec<Value>,
    viewing: Vec<Value>,
    skipped: Vec<Value>,
    unfinished: Vec<Value>,
}

struct SourceText {
    id: String,
    file: String,
    /// What the registry says of it.
    previous: Row,
    text: String,
    receipt: ReadReceipt,
}

impl Desk<'_> {
    /// Fills the packet with the offered notes, or with `alone` and nothing else. Gives back the note
    /// that is to have a packet of its own: one above the limit, met while this one is mostly empty.
    fn fill(&self, chosen: &mut Chosen, offered: &[Candidate], alone: Option<usize>) -> Result<Option<usize>, Refusal> {
        let limit = self.asked.source_bytes;
        for (at, candidate) in offered.iter().enumerate() {
            if chosen.bytes >= limit || self.asked.max_sources.is_some_and(|most| chosen.sources.len() >= most) {
                break;
            }
            let rows = self.rows.0.get(&spelled(&candidate.sidecar)).map(Vec::as_slice).unwrap_or_default();
            if let Some(hold) = self.holds.of_note(&candidate.name, &candidate.sidecar) {
                chosen.held.push(json!({"source":hold.source, "reason":hold.reason,
                                        "scope":"user_excluded; not read or acknowledged in this pass"}));
                continue;
            }
            // The first row names the note where several do.
            let entry = |reason: String| {
                let mut entry = json!({"file":candidate.name, "reason":reason});
                if let Some(row) = rows.first() {
                    entry["source"] = json!(id(row));
                }
                entry
            };
            if rows.len() == 1 && is_removed(rows[0]) {
                chosen.blocked.push(entry("Registry marks source removed/unindexed; manual reconciliation required. Not admitted or acknowledged.".into()));
                continue;
            }
            let Some(note) = candidate.note(self.store) else { continue };
            let Some((text, receipt)) = whole_text(&note, &self.marks, &self.requests) else { continue };
            let text = text.as_str();

            let is_image = note.kind == NoteKind::Image;
            if (receipt.supplied_text.is_empty() && !is_silent(&candidate.path))
                || (is_image && !self.asked.admit_images && packet::evidence_terms(text).len() < 3)
            {
                if is_image {
                    chosen.viewing.push(entry("Image with almost no readable text; waits for viewing. Not admitted or acknowledged.".into()));
                } else {
                    chosen.no_text.push(entry("No transcript or text yet; waits for (re)transcription. Not admitted or acknowledged.".into()));
                }
                continue;
            }
            let version = version(&receipt.file, &receipt.sha256, &receipt.text, &receipt.analysis);
            if let Some(earlier) = self.earlier.unfinished.get(&version) {
                let obstacle = earlier.reason.as_deref().unwrap_or("obstacle not stated");
                let section = earlier.section.as_deref().unwrap_or("the document section");
                chosen.unfinished.push(entry(format!("Unfinished: {obstacle}; returns when its text, {section} or the review queue changes.")));
                continue;
            }
            if let Some(passes) = self.earlier.skipped.get(&version).filter(|passes| **passes >= SKIP_AFTER) {
                chosen.skipped.push(entry(format!("Not used or reviewed in {passes} passes; skipped until its text changes. Not acknowledged.")));
                continue;
            }
            // Told before the packet is full, as the next one is: a large note would come back alone for ever.
            let row = row_of(rows, &candidate.name);
            if row.is_some() || rows.is_empty() {
                let source = row.map_or_else(|| self.next_id(chosen), |row| Ok(id(row).to_string()))?;
                if let Some(conflict) = self.mark_conflict(&candidate.name, &source, row.is_some()) {
                    let mut entry = entry(format!("{conflict} Correct the mark or the registry. Not admitted or acknowledged."));
                    if row.is_some() {
                        entry["source"] = json!(source);
                    }
                    chosen.blocked.push(entry);
                    continue;
                }
            }
            // Too large even alone. Told before the packet is full, so that every pass names it.
            if text.len() > limit.saturating_mul(2) {
                let mut entry = entry(format!("Complete source is {} bytes, above the solo packet limit; not truncated, admitted or acknowledged. Needs the regular agent workflow or a user hold.", text.len()));
                if rows.len() <= 1 && self.is_own_library {
                    let id = match rows.first() {
                        Some(row) => id(row).to_string(),
                        None => self.add_source(chosen, candidate, &note, "Above the solo packet limit; partial preview only")?,
                    };
                    entry["source"] = json!(id);
                    entry["reason"] = json!(format!("{} Offered as a partial preview (not_a_note only).", entry["reason"].as_str().unwrap_or_default()));
                    chosen.show_ends(id, &note, text, receipt);
                }
                chosen.blocked.push(entry);
                continue;
            }
            if alone.is_some_and(|alone| alone != at) {
                continue;
            }
            // A note that does not fit the rest waits, and smaller ones behind it still get in. The
            // first one is admitted alone even above the limit, or it would block the queue for good.
            if chosen.bytes + text.len() > limit && !chosen.sources.is_empty() {
                if alone.is_none() && !self.is_picked && text.len() > limit && chosen.bytes < limit / 2 {
                    return Ok(Some(at));
                }
                continue;
            }
            if !self.is_own_library {
                return Err(Refusal::Because("Packet library does not match the workspace recordings directory.".into()));
            }
            if row.is_none() && !rows.is_empty() {
                return Err(Refusal::Because("Several registry sources name one packet note without a unique media-file match.".into()));
            }
            let id = match row {
                Some(row) if is_removed(row) => {
                    return Err(Refusal::Because(format!("{}: source marked removed/unindexed needs manual reconciliation.", id(row))));
                }
                Some(row) => id(row).to_string(),
                None => self.add_source(chosen, candidate, &note, "Awaiting version-checked packet decision")?,
            };
            let previous = [
                "status", "reason", "read_scope", "primary_text_read", "audio_listened", "original_image_viewed", "reviewed_on",
                "duplicate_of", "merged_with",
            ];
            let previous = previous.iter().filter_map(|key| Some((key.to_string(), row?.get(*key)?.clone()))).collect();
            chosen.bytes += text.len();
            chosen.sources.push(SourceText { id, file: candidate.name.clone(), previous, text: text.to_string(), receipt });
        }
        Ok(None)
    }

    /// The id of the next new row.
    fn next_id(&self, chosen: &Chosen) -> Result<String, Refusal> {
        let number = self.last_number.checked_add(chosen.new_sources.len() as i64 + 1).filter(|number| *number < i64::MAX);
        Ok(format!("S{}", number.ok_or_else(|| "Registry source numbers are exhausted.".to_string())?))
    }

    /// Why a note could not be marked with `source`: a mark ties one note to one row, and none is overwritten.
    /// Found only after an answer, it would leave the text in the document and the note to be offered again.
    fn mark_conflict(&self, name: &str, source: &str, is_listed: bool) -> Option<String> {
        let named = self.marks.as_ref().ok()?.of_file(name).and_then(|mark| mark.source.as_deref());
        if let Some(named) = named.filter(|named| *named != source) {
            let registry = if is_listed { format!("the registry lists the note as {source}") } else { "the registry has no row for the note".into() };
            return Some(format!("The note's Wimm mark names {named}, but {registry}."));
        }
        let other = self.marked.get(source)?.iter().find(|file| **file != *nfc(name))?;
        Some(format!("The Wimm mark of {other} names {source}, which {} this note.", if is_listed { "the registry gives to" } else { "would be the new row of" }))
    }

    /// A row for a note the registry does not have. It is written only with an answer.
    fn add_source(&self, chosen: &mut Chosen, candidate: &Candidate, note: &Note, reason: &str) -> Result<String, Refusal> {
        let id = self.next_id(chosen)?;
        let sidecar = candidate.sidecar.file_name().unwrap_or_default().to_string_lossy();
        chosen.new_sources.push(json!({
            "source_id":id, "path":format!("../recordings/{sidecar}"), "note_file":candidate.name, "status":"pending", "reason":reason,
            "primary_text_read":false, "audio_listened":false, "original_image_viewed":false,
            "recorded_at_local":iso(note.date), "timestamp_basis":"Wimm captured date; not event date",
        }));
        Ok(id)
    }
}

impl Chosen {
    /// The beginning and the end of a note no packet can hold: enough to see that it is no note at all.
    fn show_ends(&mut self, id: String, note: &Note, text: &str, mut receipt: ReadReceipt) {
        let (head, tail) = packet::partial_view(text, PREVIEW_BYTES);
        receipt.partial_view = Some(PartialView { total_bytes: text.len(), head_bytes: head.len(), tail_bytes: tail.len() });
        self.previews.push(json!({
            "source":id, "file":note.file_name, "kind":note.kind.as_str(), "total_bytes":text.len(),
            "label":"PARTIAL VIEW, not the full source: only its beginning and end are shown.", "head":head, "tail":tail,
            "allowed_outcome":"not_a_note only, or leave it out; never an edit, done_no_additions or unfinished",
        }));
        self.bytes += head.len() + tail.len();
        self.preview_receipts.insert(id, receipt);
    }

    /// Why a packet has no notes, when some were offered.
    fn why_empty(&self) -> Refusal {
        let (viewing, unfinished, skipped) = (self.viewing.len(), self.unfinished.len(), self.skipped.len());
        let word = |entry: &Value, key: &str| entry[key].as_str().map(String::from);
        Refusal::Because(if !self.blocked.is_empty() {
            let name = |entry: &Value| word(entry, "source").or_else(|| word(entry, "file")).unwrap_or_default();
            let blocked: BTreeSet<String> =
                self.blocked.iter().map(|entry| format!("{}: {}", name(entry), word(entry, "reason").unwrap_or_default())).collect();
            let blocked: Vec<String> = blocked.into_iter().collect();
            format!("No admissible sources; blocked: {} Nothing acknowledged.", blocked.join("; "))
        } else if !self.held.is_empty() {
            let held: Vec<String> = self.held.iter().filter_map(|entry| word(entry, "source")).collect();
            format!("Candidate sources are explicitly held by the user: {}. Nothing read or acknowledged.", held.join(", "))
        } else if viewing + unfinished + skipped > 0 {
            format!("Only notes waiting for text ({}), for viewing ({viewing}), unfinished ({unfinished}) or skipped ({skipped}) remain. Nothing read or acknowledged.", self.no_text.len())
        } else if !self.no_text.is_empty() {
            format!("Only notes without text remain ({}); retranscribe them first. Nothing read or acknowledged.", self.no_text.len())
        } else {
            return Refusal::Nothing;
        })
    }
}

/// The note in full, as a reader who cites sources gets it: its id means nothing there. `None` without a
/// receipt, because then nothing says which version was read.
pub(crate) fn whole_text(note: &Note, marks: &Result<Marks, String>, requests: &Result<Queue, String>) -> Option<(String, ReadReceipt)> {
    let (shown, receipt) = read_with_receipt(note, true, state_lines(marks, requests, note));
    Some((shown.split_once('\n').map_or("", |(_, text)| text).to_string(), receipt?))
}

/// A recording whose current transcript says that nobody speaks. It is offered, to be settled as silence.
fn is_silent(path: &Path) -> bool {
    let source = Source::of_file(path, NoteKind::of(path));
    let run = object(&source.meta, "transcription");
    run.is_some_and(|run| trimmed(run.get("transcript")).is_none() && raw(run, "speechStatus") == Some("no_speech"))
}

// MARK: - Fields and files

pub(crate) fn text<'a>(row: &'a Row, key: &str) -> Option<&'a str> {
    row.get(key).and_then(Value::as_str)
}

/// The row of a note among those with its sidecar. Several are told apart by the media file.
fn row_of<'a>(rows: &[&'a Row], name: &str) -> Option<&'a Row> {
    if let [row] = rows {
        return Some(*row);
    }
    let mut same = rows.iter().filter(|row| text(row, "note_file").is_some_and(|file| nfc(file) == nfc(name)));
    same.next().filter(|_| same.next().is_none()).copied()
}

/// Every row of a parsed registry has one.
pub(crate) fn id(row: &Row) -> &str {
    text(row, "source_id").unwrap_or_default()
}

/// Any value but `false` counts: `wimm_unindexed` holds a reason.
pub(crate) fn flag(row: &Row, key: &str) -> bool {
    !matches!(row.get(key), None | Some(Value::Null | Value::Bool(false))) && row.get(key).and_then(whole) != Some(0)
}

pub(crate) fn is_removed(row: &Row) -> bool {
    flag(row, "removed_from_wimm") || flag(row, "wimm_unindexed")
}

/// Anything but a clear no: a hold with an odd `active` is never taken for a free row.
pub(crate) fn is_active(row: &Row) -> bool {
    let active = row.get("user_exclusion").and_then(Value::as_object).and_then(|hold| hold.get("active"));
    active.is_some_and(|active| !active.is_null() && whole(active) != Some(0))
}

/// Appends to a list in the row, which is made if there is none.
pub(crate) fn add(row: &mut Row, key: &str, entry: Value) {
    match row.get_mut(key) {
        Some(Value::Array(list)) => list.push(entry),
        _ => drop(row.insert(key.into(), json!([entry]))),
    }
}

/// On a volume that ignores case, one folder has several names.
pub(crate) fn is_same_folder(one: &Path, other: &Path) -> bool {
    let key = |path: &Path| fs::metadata(path).ok().map(|folder| (folder.dev(), folder.ino()));
    key(one).is_some_and(|one| Some(one) == key(other))
}

pub(crate) fn bytes(path: &Path) -> Result<Vec<u8>, String> {
    fs::read(path).map_err(|error| unreadable(path, &error))
}

/// Empty while there is no such file. One that is there and cannot be read is an error.
pub(crate) fn bytes_if_any(path: &Path) -> Result<Vec<u8>, String> {
    match fs::read(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(unreadable(path, &error)),
        read => Ok(read.unwrap_or_default()),
    }
}

/// Other bytes than UTF-8 would be lost when the file is written again.
pub(crate) fn words<'a>(path: &Path, bytes: &'a [u8]) -> Result<&'a str, String> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    std::str::from_utf8(bytes).map_err(|_| format!("{name} is not UTF-8 text; repair it first. Nothing read or acknowledged."))
}

fn unreadable(path: &Path, error: &io::Error) -> String {
    format!("{} could not be read ({error}).", path.file_name().unwrap_or_default().to_string_lossy())
}

fn in_base64<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&base64(bytes))
}

pub(crate) fn base64(bytes: &[u8]) -> String {
    const LETTERS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for group in bytes.chunks(3) {
        let bits = group.iter().fold(0, |bits, byte| bits << 8 | u32::from(*byte)) << (8 * (3 - group.len()));
        for place in 0..4 {
            text.push(if place > group.len() { '=' } else { LETTERS[(bits >> (18 - 6 * place) & 63) as usize] as char });
        }
    }
    text
}
