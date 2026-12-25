//! The secretary's marks: what it did with each note, and whether the note changed since.
//!
//! Reads the file that `marking` and Swift (`AgentMarkStore`) write. Checked against the Swift
//! server's frozen answers in `tests/marks_parity.rs`.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::{fs, io};

use chrono::{DateTime, Local};
use serde::de::Error;
use serde::{Deserialize, Deserializer};
use serde_json::Value;

use crate::evidence::{iso, parse_whole};
use crate::fingerprint::Fingerprint;
use crate::letters::nfc;
use crate::library::Note;
use crate::recall::entry;
use crate::retranscription::Queue;
use crate::store::{is_sidecar_name, Store};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    /// Built into the personal document.
    Applied,
    /// Seen, not built in yet.
    Pending,
    /// Nothing worth keeping.
    Noise,
    /// Could not be processed.
    Failed,
}

impl Status {
    pub fn parse(name: &str) -> Option<Status> {
        let all = [Status::Applied, Status::Pending, Status::Noise, Status::Failed];
        all.into_iter().find(|status| status.as_str() == name.to_lowercase())
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Status::Applied => "applied",
            Status::Pending => "pending",
            Status::Noise => "noise",
            Status::Failed => "failed",
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mark {
    pub status: Status,
    /// The secretary's own reference, such as `S1157`.
    pub source: Option<String>,
    pub comment: Option<String>,
    #[serde(deserialize_with = "date")]
    pub marked_at: DateTime<Local>,
    pub note_id: String,
    /// The note's `Fingerprint` when the mark was set.
    pub(crate) text: String,
    pub(crate) analysis: String,
    /// Absent on marks older than this hash.
    wording: Option<String>,
    /// Not used here. Another type in it and Swift reads none of the marks.
    #[serde(rename = "sidecarSHA256")]
    _sidecar: Option<String>,
}

impl Mark {
    /// What changed in the note since the mark; nothing when only a sync or another write
    /// touched it.
    pub fn changed(&self, note: &Note) -> Option<&'static str> {
        let now = Fingerprint::of(note);
        let same_wording = || self.wording.as_ref().is_some_and(|wording| *wording == now.wording());
        match (self.text != now.text, self.analysis != now.analysis) {
            (true, true) if same_wording() => Some("punctuation and analysis changed"),
            (true, true) => Some("text and analysis changed"),
            (true, false) if same_wording() => Some("punctuation changed"),
            (true, false) => Some("text changed"),
            (false, true) => Some("analysis changed"),
            (false, false) => None,
        }
    }

    /// Whether a pass has to look at the note again. A note that was settled stays settled when a
    /// new run or a new title left its words as they were: only its punctuation may have moved.
    #[cfg_attr(not(any(target_os = "macos", target_os = "ios")), allow(dead_code))]
    pub(crate) fn needs_pass(&self, now: &Fingerprint) -> bool {
        let settled = matches!(self.status, Status::Applied | Status::Noise);
        (self.text != now.text || self.analysis != now.analysis)
            && !(settled && self.wording.as_ref().is_some_and(|wording| *wording == now.wording()))
    }

    /// `mark: applied · source S1157 · marked … · since mark: unchanged`
    pub fn line(&self, note: &Note) -> String {
        let mut line = self.head();
        line += &format!(" · marked {}", iso(self.marked_at));
        line += &format!(" · since mark: {}", self.changed(note).unwrap_or("unchanged"));
        if let Some(comment) = &self.comment {
            line += &format!(" · comment: {comment}");
        }
        line
    }

    fn head(&self) -> String {
        let source = self.source.as_ref().map(|source| format!(" · source {source}")).unwrap_or_default();
        format!("mark: {}{source}", self.status.as_str())
    }
}

/// Where the secretary's last pass ended.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Pass {
    #[serde(deserialize_with = "date")]
    pub as_of: DateTime<Local>,
    pub(crate) comment: Option<String>,
    /// The page the boundary was taken from.
    pub(crate) cursor: Option<String>,
    #[serde(deserialize_with = "date")]
    pub(crate) set_at: DateTime<Local>,
}

impl Pass {
    pub fn line(&self) -> String {
        format!("last_pass: {}", self.describe())
    }

    pub(crate) fn describe(&self) -> String {
        let comment = self.comment.as_ref().map(|comment| format!(" — {comment}")).unwrap_or_default();
        format!("{} (set {}){comment}", iso(self.as_of), iso(self.set_at))
    }
}

/// Whole seconds, as Swift writes them; it takes a file with any other date for damaged.
pub(crate) fn date<'de, D: Deserializer<'de>>(from: D) -> Result<DateTime<Local>, D::Error> {
    let raw = String::deserialize(from)?;
    parse_whole(&raw).ok_or_else(|| D::Error::custom("not a date"))
}

#[derive(Debug, Default)]
pub struct Marks {
    /// By composed file name: a name can hold `й` as one character or as two.
    by_file: HashMap<String, Mark>,
    pub pass: Option<Pass>,
}

/// What both languages must be able to read.
#[derive(Deserialize)]
pub(crate) struct MarksFile {
    #[serde(rename = "schema")]
    _schema: String,
    marks: HashMap<String, Mark>,
    pass: Option<Pass>,
}

impl Marks {
    /// Empty while there is no marks file. One that is there but cannot be read is an error and
    /// never "no marks": every processed note would look new.
    pub fn read(store: &Store) -> Result<Marks, String> {
        let Some(bytes) = read_bytes(store)? else { return Ok(Marks::default()) };
        let file = parse(&bytes)?;
        let by_file = file.marks.into_iter().map(|(name, mark)| (nfc(&name).into_owned(), mark)).collect();
        Ok(Marks { by_file, pass: file.pass })
    }

    pub fn of(&self, note: &Note) -> Option<&Mark> {
        self.of_file(&note.file_name)
    }

    pub(crate) fn of_file(&self, name: &str) -> Option<&Mark> {
        self.by_file.get(nfc(name).as_ref())
    }

    /// The composed names of the files marked with each source.
    pub(crate) fn files_of_sources(&self) -> HashMap<String, Vec<String>> {
        let mut files: HashMap<String, Vec<String>> = HashMap::new();
        for (file, mark) in &self.by_file {
            if let Some(source) = &mark.source {
                files.entry(source.clone()).or_default().push(file.clone());
            }
        }
        files.values_mut().for_each(|files| files.sort_unstable());
        files
    }
}

pub(crate) fn directory(store: &Store) -> PathBuf {
    store.base_dir().join("AgentState")
}

/// `None` while there is no such file in `AgentState`.
pub(crate) fn read_state(store: &Store, name: &str) -> io::Result<Option<Vec<u8>>> {
    match fs::read(directory(store).join(name)) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// `None` while there is no marks file.
pub(crate) fn read_bytes(store: &Store) -> Result<Option<Vec<u8>>, String> {
    read_state(store, "marks.json").map_err(|error| unreadable(&error.to_string()))
}

pub(crate) fn parse(bytes: &[u8]) -> Result<MarksFile, String> {
    serde_json::from_slice(bytes).map_err(|_| unreadable(&format!("it is not a valid marks file, {} bytes", bytes.len())))
}

pub(crate) fn unreadable(reason: &str) -> String {
    format!(
        "AgentState/marks.json cannot be read ({reason}), so the secretary's marks are unknown and the file is left as \
         it is. Restore it from a backup. Only if there is none, move it aside: every note then counts as unmarked."
    )
}

/// The lines about its mark and its newest retranscription request for one note's answer. The
/// note's text does not depend on these files: an unreadable one costs only its line.
pub fn note_lines(store: &Store, note: &Note) -> impl Iterator<Item = String> {
    state_lines(&Marks::read(store), &Queue::read(store), note)
}

/// `note_lines` for many notes: both files are read once.
pub(crate) fn state_lines(
    marks: &Result<Marks, String>, requests: &Result<Queue, String>, note: &Note,
) -> impl Iterator<Item = String> + use<> {
    let mark = match marks {
        Ok(marks) => marks.of(note).map(|mark| mark.line(note)),
        Err(error) => Some(format!("mark: unknown ({error})")),
    };
    let request = match requests {
        Ok(queue) => queue.line(note),
        Err(error) => Some(format!("retranscription: unknown ({error})")),
    };
    mark.into_iter().chain(request)
}

// MARK: - Listing

#[derive(Debug, Default)]
pub struct Filter<'a> {
    pub status: Option<Status>,
    pub source: Option<&'a str>,
    /// Only notes whose text or analysis changed after the mark.
    pub changed: bool,
}

/// Marked notes, newest mark first, including those that are no longer in the library.
pub fn render(
    marks: &Marks, store: &Store, notes: &[Arc<Note>], filter: &Filter, offset: usize, limit: usize,
) -> String {
    let by_name: HashMap<_, &Arc<Note>> = notes.iter().map(|note| (nfc(&note.file_name), note)).collect();
    let mut rows: Vec<(&String, &Mark, Option<&Arc<Note>>)> = marks
        .by_file
        .iter()
        .filter(|(_, mark)| filter.status.is_none_or(|status| mark.status == status))
        .filter(|(_, mark)| filter.source.is_none_or(|source| mark.source.as_deref() == Some(source)))
        .map(|(file, mark)| (file, mark, by_name.get(file.as_str()).copied()))
        .filter(|(_, mark, note)| !filter.changed || note.is_some_and(|note| mark.changed(note).is_some()))
        .collect();
    if rows.is_empty() {
        return "No marked notes match.".to_string();
    }
    rows.sort_by(|a, b| b.1.marked_at.cmp(&a.1.marked_at).then_with(|| a.0.cmp(b.0)));

    let total = rows.len();
    let shown: Vec<_> = rows.iter().skip(offset).take(limit).collect();
    let end = offset + shown.len();
    let mut out = format!("{total} marked note(s)");
    if shown.len() < total {
        out += &format!(", showing {}–{end}", offset + 1);
        if end < total {
            out += &format!("; next offset {end}");
        }
    }
    if let Some(pass) = &marks.pass {
        out += &format!("\n{}", pass.line());
    }
    let gone = rows.iter().filter(|(_, _, note)| note.is_none()).count();
    if gone > 0 {
        out += &format!("\n{gone} of them no longer in the library (`wimm-cli secretary pending` reports and closes them)");
    }
    if shown.is_empty() {
        return out + "\n\nNo more.";
    }
    let trashed = if shown.iter().any(|(_, _, note)| note.is_none()) { trashed(&store.trash_dir()) } else { HashSet::new() };
    let entries: Vec<String> = shown
        .into_iter()
        .map(|(file, mark, note)| match note {
            Some(note) => entry(note, false, &[mark.line(note)], ""),
            None => {
                let is_trashed = trashed.contains(*file) && !store.recordings_dir().join(file).exists();
                let place = if is_trashed { "in Wimm Trash" } else { "not in Trash either" };
                format!("[{}] {file} — note no longer in the library ({place})\n  {}", mark.note_id, mark.head())
            }
        })
        .collect();
    format!("{out}:\n\n{}", entries.join("\n\n"))
}

/// Names of the files in Trash. One that got another name there keeps its first in the sidecar.
fn trashed(dir: &Path) -> HashSet<String> {
    let mut names = HashSet::new();
    for file in fs::read_dir(dir).into_iter().flatten().flatten() {
        let name = file.file_name().to_string_lossy().into_owned();
        if is_sidecar_name(&name) {
            let meta = fs::read(file.path()).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
            let original = meta.as_ref().and_then(|meta| meta["originalPath"].as_str());
            names.extend(original.and_then(|path| path.rsplit('/').next()).map(|name| nfc(name).into_owned()));
        }
        names.insert(nfc(&name).into_owned());
    }
    names
}
