//! `secretary_review_document`: the edits of a secretary's run to the personal document, page by
//! page, each page recorded in the run's log. After the run Swift splits the same two files into
//! pages again and asks whether every one was read (`SecretaryCompletion`), so the pages must be
//! cut exactly as Swift cuts them. Checked against its pages in `tests/marks_parity.rs`.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;

use serde::de::Error;
use serde::{Deserialize, Deserializer};
use unicode_segmentation::UnicodeSegmentation;

use crate::letters::nfc;
use crate::receipts::{append, digest, unrecorded, ReviewReceipt};

/// Characters on a page.
const PAGE: usize = 8_000;

/// The files of one run, as Studio passes them in `WIMM_SECRETARY_REVIEW`.
#[derive(Debug, Clone, Deserialize)]
pub struct Context {
    #[serde(deserialize_with = "file_url")]
    document: PathBuf,
    /// The document before the run.
    #[serde(deserialize_with = "file_url")]
    backup: PathBuf,
    #[serde(deserialize_with = "file_url")]
    log: PathBuf,
}

impl Context {
    pub fn parse(raw: &str) -> Option<Context> {
        serde_json::from_str(raw).ok()
    }
}

/// A `file://` address as Swift writes it, with `%` for all but plain characters.
fn file_url<'de, D: Deserializer<'de>>(from: D) -> Result<PathBuf, D::Error> {
    let raw = String::deserialize(from)?;
    let path = raw.strip_prefix("file://").filter(|path| path.starts_with('/')).and_then(percent_decoded);
    path.map(PathBuf::from).ok_or_else(|| D::Error::custom("not a file address"))
}

fn percent_decoded(text: &str) -> Option<String> {
    let mut parts = text.split('%');
    let mut bytes = parts.next()?.as_bytes().to_vec();
    for part in parts {
        let code = part.get(..2).filter(|code| code.bytes().all(|digit| digit.is_ascii_hexdigit()))?;
        bytes.push(u8::from_str_radix(code, 16).ok()?);
        bytes.extend(&part.as_bytes()[2..]);
    }
    String::from_utf8(bytes).ok()
}

pub(crate) fn review(context: &Context, page: i64) -> Result<String, String> {
    let read = |path: &PathBuf| fs::read(path).map_err(|error| format!("The document cannot be reviewed ({error})."));
    let (before, after) = (read(&context.backup)?, read(&context.document)?);
    let pages = pages(&before, &after);
    let shown = pages.len().max(1);
    let Some(page) = usize::try_from(page).ok().filter(|page| *page < shown) else {
        return Err("Invalid review page; start at page 0.".into());
    };
    let text = pages.get(page).map_or("Document unchanged; no edits to review.", String::as_str);
    let after = digest(&after);
    let receipt = ReviewReceipt { before: digest(&before), after: after.clone(), page, count: pages.len() };
    append(&context.log, &receipt).map_err(unrecorded)?;
    let number = page + 1;
    Ok(format!("Review page {number}/{shown}; document sha256: {after}. Read every page after the final edit.\n\n{text}"))
}

/// Removed and new lines with two lines around each. None when nothing changed.
fn pages(before: &[u8], after: &[u8]) -> Vec<String> {
    if before == after {
        return Vec::new();
    }
    let (before, after) = (String::from_utf8_lossy(before), String::from_utf8_lossy(after));
    let old: Vec<&str> = before.split('\n').collect();
    let new: Vec<&str> = after.split('\n').collect();
    let (removed, inserted) = difference(&old, &new);
    // Where lines were only taken out, show what now stands in their place.
    let mut anchors = inserted.clone();
    let (mut i, mut j) = (0, 0);
    while i < old.len() || j < new.len() {
        if inserted.contains(&j) {
            j += 1;
        } else if removed.contains(&i) {
            anchors.insert(j.min(new.len() - 1));
            i += 1;
        } else {
            i += 1;
            j += 1;
        }
    }
    let output = format!("{}\n{}", marked(&old, &removed, "BEFORE"), marked(&new, &anchors, "AFTER"));
    let characters: Vec<&str> = output.graphemes(true).collect();
    characters.chunks(PAGE).map(|page| page.concat()).collect()
}

fn marked(lines: &[&str], changed: &BTreeSet<usize>, label: &str) -> String {
    let shown: BTreeSet<usize> =
        changed.iter().flat_map(|at| at.saturating_sub(2)..=(at + 2).min(lines.len() - 1)).collect();
    let line = |at: usize| {
        let sign = if changed.contains(&at) { '*' } else { ' ' };
        format!("{label} L{} {sign} {}", at + 1, lines[at])
    };
    shown.into_iter().map(line).collect::<Vec<_>>().join("\n")
}

/// Which old lines are gone and which new ones came, with the fewest edits. There are often
/// several such answers, because blank lines repeat, and another one can give another number of
/// pages. So this is, step by step, the search of `SecretaryCompletion.changes`: Myers in linear
/// space.
fn difference(old: &[&str], new: &[&str]) -> (BTreeSet<usize>, BTreeSet<usize>) {
    // As Swift compares strings: `й` in one character and in two is the same.
    let [old, new] = [old, new].map(|lines| lines.iter().map(|line| nfc(line)).collect::<Vec<_>>());
    let (mut removed, mut inserted) = (BTreeSet::new(), BTreeSet::new());
    let mut parts = vec![(0..old.len(), 0..new.len())];
    while let Some((mut a, mut b)) = parts.pop() {
        while !a.is_empty() && !b.is_empty() && old[a.start] == new[b.start] {
            a.start += 1;
            b.start += 1;
        }
        while !a.is_empty() && !b.is_empty() && old[a.end - 1] == new[b.end - 1] {
            a.end -= 1;
            b.end -= 1;
        }
        if a.is_empty() {
            inserted.extend(b);
        } else if b.is_empty() {
            removed.extend(a);
        } else {
            let [from, to] = middle(&old[a.clone()], &new[b.clone()]);
            let (from, to) = ((a.start + from.0, b.start + from.1), (a.start + to.0, b.start + to.1));
            parts.push((a.start..from.0, b.start..from.1));
            parts.push((from.0..to.0, from.1..to.1));
            parts.push((to.0..a.end, to.1..b.end));
        }
    }
    (removed, inserted)
}

/// One edit from the middle of the shortest way from `old` to `new`, with the equal lines next to
/// it: the places before and after. Searches from both ends until the two ways meet. Neither the
/// first nor the last lines are equal.
fn middle(old: &[Cow<str>], new: &[Cow<str>]) -> [(usize, usize); 2] {
    let (n, m) = (old.len() as isize, new.len() as isize);
    let delta = n - m;
    let most = (n + m + 1) / 2 + 1;
    let at = |k: isize| (k + most) as usize;
    // How many old lines each diagonal k = (old lines - new lines) has passed.
    let mut forward = vec![0; 2 * most as usize + 1];
    let mut backward = forward.clone();
    let place = |x: isize, y: isize| (x as usize, y as usize);
    for d in 0..most {
        for k in (-d..=d).rev().step_by(2) {
            let inserts = k == -d || (k != d && forward[at(k - 1)] < forward[at(k + 1)]);
            let start = if inserts { forward[at(k + 1)] } else { forward[at(k - 1)] };
            let mut x = if inserts { start } else { start + 1 };
            while x < n && x - k < m && old[x as usize] == new[(x - k) as usize] {
                x += 1;
            }
            forward[at(k)] = x;
            if delta % 2 != 0 && (delta - k).abs() < d && x + backward[at(delta - k)] >= n {
                let y = if inserts { start - k - 1 } else { start - k + 1 };
                return [place(start, y), place(x, x - k)];
            }
        }
        for k in (-d..=d).step_by(2) {
            let inserts = k == -d || (k != d && backward[at(k - 1)] + 1 < backward[at(k + 1)]);
            let start = if inserts { backward[at(k + 1)] } else { backward[at(k - 1)] };
            let mut x = if inserts { start } else { start + 1 };
            while x < n && x - k < m && old[(n - 1 - x) as usize] == new[(m - 1 - x + k) as usize] {
                x += 1;
            }
            backward[at(k)] = x;
            if delta % 2 == 0 && (delta - k).abs() <= d && x + forward[at(delta - k)] >= n {
                let y = if inserts { start - k - 1 } else { start - k + 1 };
                return [place(n - x, m - x + k), place(n - start, m - y)];
            }
        }
    }
    unreachable!("two ways of at most half the lines meet")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn file_addresses() {
        let context = |path: &str| {
            Context::parse(&format!(r#"{{"document":"{path}","backup":"file:///b","log":"file:///l"}}"#))
        };
        assert_eq!(context("file:///a%20b/%D0%B9.md").unwrap().document, PathBuf::from("/a b/й.md"));
        for path in ["/a.md", "https://a/b.md", "file://a.md", "file:///a%2", "file:///a%+1", "file:///a%FF"] {
            assert!(context(path).is_none(), "{path}");
        }
    }
}
