//! What earlier passes said about a note, from their reports (`secretary/runs/*/packet-edit-report.json`):
//! a note a model passed over twice, and one it could not finish, are not offered again until something
//! about them changes. Checked in `tests/packet_parity.rs`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;

use serde::Deserialize;

use crate::document::Snapshot;
use crate::letters::nfc;
use crate::receipts::digest;
use crate::workspace::{is_run_id, Workspace};

/// This many passes in a row without a word about a note, or with a refused reply.
pub(crate) const SKIP_AFTER: usize = 2;
/// A reply about more notes than this that leaves out most of them was not worked through.
const LARGE_PACKET: usize = 5;
const REPORTS: usize = 20;
const REPORT_BYTES: u64 = 2_000_000;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Report {
    sources: Vec<Outcome>,
    lazy_reply: bool,
}

#[derive(Clone, Deserialize)]
pub(crate) struct Outcome {
    file: String,
    sha256: String,
    text: String,
    analysis: String,
    /// `used`, `reviewed`, `unfinished`, `unmentioned` or `rejected`.
    outcome: String,
    pub(crate) reason: Option<String>,
    /// What an unfinished note waits for: a chapter by its headings, with its text then, and the queue then.
    pub(crate) section: Option<String>,
    #[serde(rename = "sectionSHA256")]
    section_digest: Option<String>,
    #[serde(rename = "queueSHA256")]
    queue_digest: Option<String>,
}

/// One version of a note, the same in a report and in a receipt.
pub(crate) fn version(file: &str, sha256: &str, text: &str, analysis: &str) -> String {
    let name = Path::new(file).file_name().and_then(|name| name.to_str()).unwrap_or(file);
    [nfc(name).as_ref(), sha256, text, analysis].join("|")
}

impl Outcome {
    fn version(&self) -> String {
        version(&self.file, &self.sha256, &self.text, &self.analysis)
    }
}

#[derive(Default)]
pub(crate) struct EarlierPasses {
    /// Passes in a row that passed a note over.
    pub(crate) skipped: HashMap<String, usize>,
    pub(crate) unfinished: HashMap<String, Outcome>,
}

impl EarlierPasses {
    pub(crate) fn read(workspace: &Workspace, document: &Snapshot, queue: &[u8]) -> EarlierPasses {
        let reports = reports(&workspace.runs());
        let (mut skipped, mut settled) = (HashMap::new(), HashSet::new());
        for report in &reports {
            // Such a reply says nothing about the notes it leaves out. A lazy one still counts.
            let left_out = report.sources.iter().filter(|source| source.outcome == "unmentioned").count();
            let is_unworked = !report.lazy_reply && report.sources.len() > LARGE_PACKET && left_out * 2 > report.sources.len();
            for source in &report.sources {
                let version = source.version();
                if settled.contains(&version) || (is_unworked && source.outcome == "unmentioned") {
                    continue;
                }
                if ["unmentioned", "rejected"].contains(&source.outcome.as_str()) {
                    *skipped.entry(version).or_default() += 1;
                } else {
                    settled.insert(version);
                }
            }
        }

        let mut unfinished: HashMap<String, Outcome> = HashMap::new();
        for source in reports.into_iter().flat_map(|report| report.sources) {
            unfinished.entry(source.version()).or_insert(source);
        }
        let queue = digest(queue);
        unfinished.retain(|_, source| {
            source.outcome == "unfinished"
                && source.queue_digest.as_ref() == Some(&queue)
                && source.section.as_ref().is_none_or(|section| section_digest(document, section) == source.section_digest)
        });
        EarlierPasses { skipped, unfinished }
    }
}

/// The newest first. One that cannot be read says nothing.
fn reports(runs: &Path) -> Vec<Report> {
    // `phone-install-…` stands there too.
    let is_run = |run: &std::path::PathBuf| run.file_name().and_then(|name| name.to_str()).is_some_and(is_run_id);
    let mut runs: Vec<_> = fs::read_dir(runs).into_iter().flatten().flatten().map(|run| run.path()).filter(is_run).collect();
    runs.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
    let report = |run: &std::path::PathBuf| {
        let file = run.join("packet-edit-report.json");
        let is_small = fs::metadata(&file).ok()?.len() <= REPORT_BYTES;
        is_small.then(|| serde_json::from_slice(&fs::read(&file).ok()?).ok()).flatten()
    };
    runs.iter().take(REPORTS).filter_map(report).collect()
}

/// The digest of a chapter's own text up to the next heading. `path` is its headings, `## A > ### B`;
/// `None` when no chapter has them any more.
pub(crate) fn section_digest(document: &Snapshot, path: &str) -> Option<String> {
    let start = (0..document.all.len()).find(|at| heading_path(document, *at).is_some_and(|own| own == path))?;
    let text: String = document.all[document.own_text(start)].iter().map(|block| block.text.as_str()).collect();
    Some(digest(text.as_bytes()))
}

/// A heading with those above it, `## A > ### B`: a title alone can stand twice in a document.
pub(crate) fn heading_path(document: &Snapshot, at: usize) -> Option<String> {
    let mut lowest = document.parsed[at].as_ref()?;
    let mut path = vec![lowest.line.as_str()];
    for above in document.parsed[..at].iter().rev().flatten() {
        if above.depth < lowest.depth {
            path.push(&above.line);
            lowest = above;
        }
    }
    path.reverse();
    Some(path.join(" > "))
}
