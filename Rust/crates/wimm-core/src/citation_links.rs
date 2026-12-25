//! The links below the document, `[S12]: ../recordings/….meta.json`, and what does not agree between the
//! document, the registry, the notes and the marks after a pass. Links are only added: a wrong one stays
//! and is reported.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};

use unicode_segmentation::UnicodeSegmentation;

use crate::document::LINE_ENDS;
use crate::letters::nfc;
use crate::marks::Marks;
use crate::prepare::{flag, id, text, Row};
use crate::registry::{percent_decoded, target};
use crate::store::sidecar_path;

pub(crate) struct Links {
    /// What to add at the end of the document.
    pub(crate) added: String,
    pub(crate) ids: Vec<String>,
    /// Rows whose path cannot be a link.
    pub(crate) unsafe_paths: Vec<String>,
}

impl Links {
    pub(crate) fn findings(&self) -> Vec<String> {
        self.unsafe_paths.iter().map(|id| format!("{id}: unsafe citation target in registry.")).collect()
    }
}

/// Links for the citations that have none and stand in the registry.
pub(crate) fn missing(document: &str, rows: &[Row]) -> Links {
    let defined: HashSet<&str> = definitions(document).into_iter().map(|(id, _)| id).collect();
    let used = uses(document).into_iter().filter(|id| id.starts_with('S') && !defined.contains(id));
    let used: BTreeSet<&str> = used.collect();
    let rows: HashMap<&str, &Row> = rows.iter().map(|row| (id(row), row)).collect();
    let mut links = Links { added: String::new(), ids: Vec::new(), unsafe_paths: Vec::new() };
    let mut lines = Vec::new();
    // A number that the registry does not have is reported afterwards.
    for (id, row) in used.into_iter().filter_map(|id| Some((id, *rows.get(id)?))) {
        match text(row, "path").and_then(percent_decoded).filter(|path| is_safe(path)) {
            Some(path) => {
                lines.push(format!("[{id}]: {}", encoded(&path)));
                links.ids.push(id.into());
            }
            None => links.unsafe_paths.push(id.into()),
        }
    }
    if !lines.is_empty() {
        // CR LF is one character, and no line feed.
        let ends = document.graphemes(true).rev().take(2).take_while(|c| *c == "\n").count();
        links.added = format!("{}{}\n", &"\n\n"[ends..], lines.join("\n"));
    }
    links
}

fn is_safe(path: &str) -> bool {
    path.starts_with("../recordings/") && !path[3..].split('/').any(|part| part == "..") && !path.contains(LINE_ENDS) && !path.contains('\\')
}

fn encoded(path: &str) -> String {
    let is_plain = |byte: &u8| byte.is_ascii_alphanumeric() || b"!$&'()*+,-./:=@_~".contains(byte);
    path.bytes().map(|byte| if is_plain(&byte) { char::from(byte).to_string() } else { format!("%{byte:02X}") }).collect()
}

/// `[S12]` at the start of `text` → `S12`.
fn reference(text: &str) -> Option<&str> {
    let rest = text.strip_prefix('[')?;
    let digits = rest.strip_prefix(['S', 'U', 'W'])?.bytes().take_while(u8::is_ascii_digit).count();
    rest.get(..=digits).filter(|_| digits > 0 && rest[digits + 1..].starts_with(']'))
}

/// The lines `[S12]: target`, in order.
fn definitions(document: &str) -> Vec<(&str, &str)> {
    let mut found = Vec::new();
    let mut next = 0;
    let starts = std::iter::once(0).chain(document.match_indices(LINE_ENDS).map(|(at, end)| at + end.len()));
    for start in starts {
        if start < next {
            continue;
        }
        let Some(id) = reference(&document[start..]) else { continue };
        let Some(rest) = document[start + id.len() + 2..].strip_prefix(':') else { continue };
        let target = rest.trim_start().split(char::is_whitespace).next().unwrap_or_default();
        if !target.is_empty() {
            next = document.len() - rest.trim_start().len() + target.len();
            found.push((id, target));
        }
    }
    found
}

/// Every citation outside a definition.
fn uses(document: &str) -> HashSet<&str> {
    let cited = document.match_indices('[').filter_map(|(at, _)| {
        let id = reference(&document[at..])?;
        (!document[at + id.len() + 2..].starts_with(':')).then_some(id)
    });
    cited.collect()
}

/// What does not agree, each once. `folder` is the document's.
pub(crate) fn findings(document: &str, rows: &[Row], marks: &Marks, folder: &Path) -> BTreeSet<String> {
    let mut findings = BTreeSet::new();
    let mut links: BTreeMap<&str, &str> = BTreeMap::new();
    for (id, target) in definitions(document) {
        if links.insert(id, target).is_some() {
            findings.insert(format!("Duplicate reference definition [{id}]."));
        }
    }
    let undefined = uses(document).into_iter().filter(|id| !links.contains_key(id));
    findings.extend(undefined.map(|id| format!("Reference [{id}] has no definition.")));

    let by_id: HashMap<&str, &Row> = rows.iter().map(|row| (id(row), row)).collect();
    for (id, link) in links {
        let row = by_id.get(id);
        if id.starts_with('S') && row.is_none() {
            findings.insert(format!("[{id}] is not in registry."));
        }
        if link.starts_with("http://") || link.starts_with("https://") || row.is_some_and(|row| flag(row, "removed_from_wimm")) {
            continue;
        }
        let path = link.split('#').next().unwrap_or_default();
        let file = target(folder, percent_decoded(path).as_deref().unwrap_or(link));
        let expected = row.and_then(|row| text(row, "path")).and_then(percent_decoded);
        if expected.is_some_and(|path| !is_same(&target(folder, &path), &file)) {
            findings.insert(format!("[{id}] points to a different registry target."));
        }
        if !file.exists() {
            findings.insert(format!("[{id}] references a missing file."));
        }
    }

    let marked = marks.files_of_sources();
    // `wimm_unindexed` says of a source that Wimm shows no note for it, mostly because its files are gone.
    for row in rows.iter().filter(|row| !flag(row, "removed_from_wimm") && !flag(row, "wimm_unindexed")) {
        let id = id(row);
        let Some(sidecar) = text(row, "path").and_then(percent_decoded).filter(|path| is_sidecar(path)) else {
            findings.insert(format!("{id}: invalid recording path in the registry."));
            continue;
        };
        let sidecar = target(folder, &sidecar);
        if !sidecar.exists() {
            findings.insert(format!("{id}: registry source file is missing."));
        }
        let files = marked.get(id).map_or(&[][..], Vec::as_slice);
        let status = match text(row, "status") {
            Some("duplicate") => Some("applied"),
            status => status,
        };
        let agrees = |file: &String| marks.of_file(file).map(|mark| mark.status.as_str()) == status;
        if files.len() != 1 || !agrees(&files[0]) {
            findings.insert(format!("{id}: Wimm mark does not match registry status."));
        }
        let name = |path: &Path| path.file_name().map(|name| nfc(&name.to_string_lossy()).into_owned());
        if files.first().is_some_and(|file| name(&sidecar_path(Path::new(file))) != name(&sidecar)) {
            findings.insert(format!("{id}: Wimm mark points to a different recording."));
        }
    }
    // A mark without a source was set by the user or an outside agent and is not checked.
    if marked.keys().any(|source| !by_id.contains_key(source.as_str())) {
        findings.insert("Wimm mark has no matching registry source.".into());
    }
    findings
}

fn is_sidecar(path: &str) -> bool {
    path.strip_prefix("../recordings/").is_some_and(|name| name.ends_with(".meta.json") && !name.contains(['/', '\\']))
}

fn is_same(one: &PathBuf, other: &PathBuf) -> bool {
    one == other || nfc(&one.to_string_lossy()) == nfc(&other.to_string_lossy())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_definition_is_no_citation_and_its_target_may_stand_on_the_next_line() {
        let document = "[S1] и [S2]: да\n[S3]: a.md\r\n[U4]:\nb.md [S5\n[S6]:";
        assert_eq!(definitions(document), [("S3", "a.md"), ("U4", "b.md")]);
        assert_eq!(uses(document), HashSet::from(["S1"]));
    }
}
