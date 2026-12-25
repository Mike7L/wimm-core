//! The packet that a model's reply answers. Its session is the caller's: it says what the packet was made
//! from and what the model was shown.

use std::collections::{BTreeSet, HashSet};
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset};
use serde::Deserialize;
use serde_json::{Map, Value};

use crate::document::Snapshot;
use crate::evidence::Source;
use crate::fingerprint::Fingerprint;
use crate::library::NoteKind;
use crate::prepare::{bytes, bytes_if_any, text, Row};
use crate::receipts::digest;
use crate::registry::{self, Registry};
use crate::review_queue::QUEUE;
use crate::workspace::Workspace;

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Given {
    pub(crate) document: PathBuf,
    pub(crate) sha256: Digests,
    /// What the model was shown: a JSON object.
    pub(crate) input: String,
    /// The registry's rows for the notes this pass adds, as JSON.
    pub(crate) new_sources: String,
    /// In the packet's order.
    pub(crate) sources: Vec<Version>,
    /// Of these the model saw only the beginning and the end.
    pub(crate) previews: Vec<Version>,
    /// Milliseconds since 1970.
    pub(crate) created: i64,
    /// Seconds, at that moment.
    pub(crate) utc_offset: i32,
}

/// Of the files that the packet was made from.
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Digests {
    pub(crate) document: String,
    pub(crate) registry: String,
    pub(crate) queue: String,
}

/// A note as it was when the model got it.
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Version {
    pub(crate) id: String,
    pub(crate) file: String,
    /// Of the sidecar.
    pub(crate) sha256: String,
    pub(crate) text: String,
    pub(crate) analysis: String,
}

impl Version {
    pub(crate) fn is_current(&self) -> bool {
        self.current().is_some()
    }

    /// The note's fingerprint, while the note is still what the model got.
    pub(crate) fn current(&self) -> Option<Fingerprint> {
        let path = Path::new(&self.file);
        let note = Source::of_file(path, NoteKind::of(path));
        let now = Fingerprint::of_source(&note);
        let is_same = note.sidecar.is_some_and(|bytes| digest(&bytes) == self.sha256) && now.text == self.text && now.analysis == self.analysis;
        is_same.then_some(now)
    }
}

pub(crate) struct Packet {
    pub(crate) path: PathBuf,
    pub(crate) text: String,
    pub(crate) document: Snapshot,
    pub(crate) queue: String,
    pub(crate) queue_sha256: String,
    pub(crate) input: Map<String, Value>,
    /// The blocks that the model has.
    pub(crate) supplied: HashSet<usize>,
    /// The registry as it is on disk.
    pub(crate) registry: Vec<u8>,
    /// Of the registry alone.
    pub(crate) rows: Vec<Row>,
    pub(crate) new_sources: Vec<Row>,
    pub(crate) sources: Vec<Version>,
    pub(crate) previews: Vec<Version>,
    /// When the packet was made, by the clock on the wall.
    pub(crate) created: DateTime<FixedOffset>,
}

impl Packet {
    /// Refuses when the workspace is no longer what the packet was made from.
    pub(crate) fn open(given: Given) -> Result<Packet, String> {
        let input: Value = serde_json::from_str(&given.input).map_err(|_| "Packet input is not a JSON object.")?;
        let Value::Object(input) = input else { return Err("Packet input is not a JSON object.".into()) };
        match input.get("response_format").and_then(Value::as_i64) {
            None | Some(2) => {}
            Some(format) => return Err(format!("Run was prepared for response format {format}.")),
        }
        let read = |path: &Path| bytes(path).map_err(|_| CHANGED);
        let document = read(&given.document)?;
        let registry = read(&registry::path(&given.document))?;
        let queue = bytes_if_any(&Workspace::of(&given.document)?.root.join(QUEUE))?;
        let queue_sha256 = digest(&queue);
        let was = &given.sha256;
        if digest(&document) != was.document || digest(&registry) != was.registry || queue_sha256 != was.queue {
            return Err(CHANGED.into());
        }
        let text = String::from_utf8_lossy(&document).into_owned();
        let document = Snapshot::new(&text);
        let shown: HashSet<&str> = blocks(&input).iter().filter_map(|block| block["id"].as_str()).collect();
        let supplied = (0..document.all.len()).filter(|at| shown.contains(document.all[*at].id.as_str())).collect();
        let zone = FixedOffset::east_opt(given.utc_offset).ok_or("Packet has no valid time.")?;
        let created = DateTime::from_timestamp_millis(given.created).ok_or("Packet has no valid time.")?;
        Ok(Packet {
            path: given.document,
            text,
            document,
            queue: String::from_utf8_lossy(&queue).into_owned(),
            queue_sha256,
            input,
            supplied,
            rows: Registry::parse(&registry)?.rows,
            registry,
            new_sources: serde_json::from_str(&given.new_sources).map_err(|_| "Packet has no list of new sources.")?,
            sources: given.sources,
            previews: given.previews,
            created: created.with_timezone(&zone),
        })
    }

    pub(crate) fn has(&self, source: &str) -> bool {
        self.sources.iter().any(|version| version.id == source)
    }

    pub(crate) fn has_preview(&self, source: &str) -> bool {
        self.previews.iter().any(|version| version.id == source)
    }

    pub(crate) fn all_rows(&self) -> impl Iterator<Item = &Row> {
        self.rows.iter().chain(&self.new_sources)
    }

    /// Every source that the registry knows or will know after this pass.
    pub(crate) fn known(&self) -> HashSet<&str> {
        self.all_rows().filter_map(|row| text(row, "source_id")).collect()
    }

    /// A heading's place.
    pub(crate) fn heading(&self, id: &str) -> Option<usize> {
        self.document.place(id).filter(|at| self.document.parsed[*at].is_some())
    }

    /// Whether the model has a heading and all of its own text.
    pub(crate) fn is_whole(&self, heading: usize) -> bool {
        self.document.own_text(heading).all(|at| self.supplied.contains(&at))
    }

    pub(crate) fn ids(&self, places: impl IntoIterator<Item = usize>) -> Vec<String> {
        let places: BTreeSet<usize> = places.into_iter().collect();
        places.into_iter().map(|at| self.document.all[at].id.clone()).collect()
    }
}

pub(crate) const CHANGED: &str = "Packet workspace changed while model was working; nothing applied.";

pub(crate) fn blocks(input: &Map<String, Value>) -> &[Value] {
    input.get("document_blocks").and_then(Value::as_array).map_or(&[], Vec::as_slice)
}
