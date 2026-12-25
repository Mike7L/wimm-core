//! What the logs of an agent's MCP server show it was given: the notes, and its own edits of the document.
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::json;

use crate::apply::SUPPLIED;
use crate::prepare::bytes;
use crate::receipts::{digest, ReviewReceipt};
use crate::review::pages;
use crate::session_store::file_address;

/// The server's setting for reading the edits of `document` since `backup` (`review::Context`).
pub(super) fn review_context(document: &Path, backup: &Path, log: &Path) -> String {
    let address = |path: &Path| file_address(&path.to_string_lossy());
    json!({"document":address(document), "backup":address(backup), "log":address(&review_log(log))}).to_string()
}

/// Beside the log of the notes.
pub(super) fn review_log(log: &Path) -> PathBuf {
    log.with_extension("jsonl.review")
}

/// Notes of which the last answer did not hold every text, and edits after the last reading of all of them.
pub(super) fn findings(document: &Path, before: &[u8], log: &Path) -> Vec<String> {
    let mut findings = Vec::new();
    let mut check = || -> Result<(), String> {
        let incomplete = |file| format!("{file}: incomplete source coverage; use get_note with full: true.");
        findings.extend(partly_read(log)?.into_iter().map(incomplete));
        if !is_reviewed(before, &bytes(document)?, &review_log(log))? {
            findings.push("Final document edits lack complete secretary_review_document coverage; reread every page after the last edit. Agent checks are self-reported.".into());
        }
        Ok(())
    };
    if let Err(reason) = check() {
        findings.push(format!("Cannot verify secretary completion: {reason}"));
    }
    findings
}

/// A log that is not there is empty: nothing was read.
fn logged<T: DeserializeOwned>(log: &Path) -> Result<Vec<T>, String> {
    let failed = |error: &dyn std::fmt::Display| format!("{} cannot be read ({error}).", log.display());
    let bytes = match fs::read(log) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        read => read.map_err(|error| failed(&error))?,
    };
    let lines = bytes.split(|byte| *byte == b'\n').filter(|line| !line.is_empty());
    lines.map(|line| serde_json::from_slice(line).map_err(|error| failed(&error))).collect()
}

fn partly_read(log: &Path) -> Result<Vec<String>, String> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Read {
        file: String,
        sidecar: String,
        supplied_text: Option<Vec<Part>>,
    }
    #[derive(Deserialize)]
    struct Part {
        state: String,
    }
    let last: BTreeMap<String, Read> = logged(log)?.into_iter().map(|read: Read| (read.sidecar.clone(), read)).collect();
    let is_whole = |read: &Read| read.supplied_text.as_ref().is_some_and(|parts| parts.iter().all(|part| SUPPLIED.contains(&part.state.as_str())));
    let mut partly: Vec<String> = last.into_values().filter(|read| !is_whole(read)).map(|read| read.file).collect();
    partly.sort();
    Ok(partly.iter().map(|file| Path::new(file).file_name().unwrap_or_default().to_string_lossy().into_owned()).collect())
}

/// Whether every page of the edits from `before` to `after` was given out.
fn is_reviewed(before: &[u8], after: &[u8], log: &Path) -> Result<bool, String> {
    let count = pages(before, after).len();
    if count == 0 {
        return Ok(true);
    }
    let (before, after) = (digest(before), digest(after));
    let of_these = |page: &ReviewReceipt| page.before == before && page.after == after && page.count == count;
    let given: BTreeSet<usize> = logged(log)?.into_iter().filter(of_these).map(|page| page.page).collect();
    Ok((0..count).all(|page| given.contains(&page)))
}
