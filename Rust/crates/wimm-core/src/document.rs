//! Read-only access to the personal Markdown document: the outline, whole
//! sections, literal/term search, exact blocks and the open matters.
//!
//! A port of the Swift reader (`SecretaryDocumentReader`, `SecretaryPacket.blocks`
//! and `contextSelection`, `SecretaryDocumentTools`): the same block IDs, the
//! same section ranges and the same result shapes, so an agent can move between
//! the two servers. Nothing here writes, and no tool takes a path.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::SystemTime;

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

use crate::letters::{compose, swift_trim, without_bom};
use crate::store::Store;

/// The document the tools read; without it, a mirror's single Markdown file.
pub const DOCUMENT_ENV: &str = "WIMM_DOCUMENT";

pub const INSTRUCTIONS: &str = "The user's personal Markdown document (their knowledge base) is readable with \
document_outline (headings with block IDs), document_section (one or several sections in one call), \
document_find (one or several searches in one call) and document_blocks. Ask for everything you need in \
one call rather than one call per section. Block IDs belong to one document version: pass the returned \
`version` back to detect a document that changed in between. Search with the rare words of the topic \
(names, places, amounts) rather than whole questions; a found block carries `path`, the headings above \
it, which give the year and the topic its first line leaves out. Answer from block text: quote it and \
keep its source links ([S…]). A summary chapter is true as of the date in its heading, and a chapter \
that calls itself a model's opinion is not evidence. For a question about tasks, to-dos or what is still \
open, call document_open_items first: the paragraphs that carry a **[D12]** marker are the open matters, \
and the rest of the document is history.";

const MAX_BYTES: usize = 120_000;
/// The whole serialized reply of `document_open_items` (a client limit, see the Swift tools).
const OPEN_ITEMS_BYTES: usize = 45_000;
const STOP_TERMS: [&str; 14] = [
    "только", "потом", "который", "которые", "потому", "сейчас", "запись", "заметка", "transcript", "source",
    "document", "refined", "current", "fallback",
];

/// The configured document: `WIMM_DOCUMENT`, else the one Markdown file a
/// mirror keeps beside `Recordings/`.
pub fn configured(store: &Store) -> Option<PathBuf> {
    if let Some(raw) = std::env::var_os(DOCUMENT_ENV).filter(|raw| !raw.is_empty()) {
        let path = PathBuf::from(raw);
        return Some(match (path.strip_prefix("~"), std::env::var_os("HOME")) {
            (Ok(rest), Some(home)) => PathBuf::from(home).join(rest),
            _ => path,
        });
    }
    let base = store.base_dir();
    if !base.join(".wimm-outbox").exists() {
        return None;
    }
    let mut found = std::fs::read_dir(base).ok()?.filter_map(|entry| {
        let path = entry.ok()?.path();
        let markdown = path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("md"));
        (markdown && path.is_file()).then_some(path)
    });
    let only = found.next()?;
    found.next().is_none().then_some(only)
}

// MARK: - Blocks

pub(crate) struct Block {
    pub(crate) id: String,
    pub(crate) section: String,
    pub(crate) text: String,
}

pub(crate) struct Heading {
    /// `## Работа`
    pub(crate) line: String,
    /// `работа`
    title: String,
    pub(crate) depth: usize,
}

/// A paragraph ends with its blank line (`\n[ \t]*\n`), the last one with the text.
///
/// Swift cuts blocks with NSRegularExpression `(?s).+?(?:\n[ \t]*\n|\z)`, whose `.` takes
/// CR LF as one character. The scan never stands on the LF of a CR LF pair, so a blank
/// line cannot begin there: `a\r\n\nb` is one block, and so is a document of CR LF lines.
fn split_blocks(text: &str) -> Vec<&str> {
    let bytes = text.as_bytes();
    let mut blocks = Vec::new();
    let mut start = 0;
    while start < bytes.len() {
        let mut end = bytes.len();
        let mut at = start;
        loop {
            // One `.`: CR LF together, otherwise one character. A byte at a time is the
            // same, because no byte inside a UTF-8 character is `\r` or `\n`.
            at += if bytes[at] == b'\r' && bytes.get(at + 1) == Some(&b'\n') { 2 } else { 1 };
            if at >= bytes.len() {
                break;
            }
            if bytes[at] == b'\n' {
                let mut next = at + 1;
                while next < bytes.len() && (bytes[next] == b' ' || bytes[next] == b'\t') {
                    next += 1;
                }
                if next < bytes.len() && bytes[next] == b'\n' {
                    end = next + 1;
                    break;
                }
            }
        }
        blocks.push(&text[start..end]);
        start = end;
    }
    blocks
}

fn skip_blank(text: &str) -> &str {
    text.trim_start_matches([' ', '\t'])
}

pub(crate) fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// An ATX heading at the start of a block; HTML anchor lines may stand before it.
fn heading(text: &str) -> Option<Heading> {
    let mut rest = text;
    loop {
        let line = rest.split('\n').next().unwrap_or("");
        let body = skip_blank(line);
        let anchor = body.strip_prefix("<a").is_some_and(|after| !after.chars().next().is_some_and(is_word))
            && body.trim_end_matches([' ', '\t']).ends_with("</a>")
            && rest.len() > line.len();
        if !anchor {
            break;
        }
        rest = &rest[line.len() + 1..];
    }
    let line = skip_blank(rest.split('\n').next().unwrap_or(""));
    let depth = line.bytes().take_while(|b| *b == b'#').count();
    if !(1..=6).contains(&depth) {
        return None;
    }
    let after = &line[depth..];
    let title = skip_blank(after);
    let blanks = after.len() - title.len();
    // `#` needs a blank and then at least one character, which may be a second blank.
    if blanks == 0 || (title.is_empty() && blanks < 2) {
        return None;
    }
    let title = swift_trim(title);
    Some(Heading { line: format!("{} {title}", &line[..depth]), title: compose(title).to_lowercase(), depth })
}

/// Where Swift's `(?m)^` starts a line: after any of these.
pub(crate) const LINE_ENDS: [char; 7] = ['\n', '\u{B}', '\u{C}', '\r', '\u{85}', '\u{2028}', '\u{2029}'];

/// A citation definition: a line that starts `[S12]:` (also U and W).
pub(crate) fn is_definition(text: &str) -> bool {
    text.contains("]:")
        && text.split(LINE_ENDS).any(|line| {
            let Some(rest) = line.strip_prefix('[') else { return false };
            let Some(rest) = rest.strip_prefix(['S', 'U', 'W']) else { return false };
            let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
            digits > 0 && rest[digits..].starts_with("]:")
        })
}

/// Source ids as whole words: `S12`, `U3`, `W40`.
pub(crate) fn context_ids(text: &str) -> HashSet<String> {
    let chars: Vec<char> = text.chars().collect();
    let mut out = HashSet::new();
    let mut i = 0;
    while i < chars.len() {
        if matches!(chars[i], 'S' | 'U' | 'W') && (i == 0 || !is_word(chars[i - 1])) {
            let mut end = i + 1;
            while end < chars.len() && chars[end].is_ascii_digit() {
                end += 1;
            }
            if end > i + 1 && (end == chars.len() || !is_word(chars[end])) {
                out.insert(chars[i..end].iter().collect());
                i = end;
                continue;
            }
        }
        i += 1;
    }
    out
}

/// Sources cited as `[S12]`.
pub(crate) fn citations(text: &str) -> BTreeSet<String> {
    let cited = text.match_indices("[S").filter_map(|(at, _)| {
        let id = &text[at + 1..];
        let digits = id[1..].bytes().take_while(u8::is_ascii_digit).count();
        (digits > 0 && id[1 + digits..].starts_with(']')).then(|| id[..1 + digits].to_string())
    });
    cited.collect()
}

/// Words of four letters or more, lowercased, without the filler words.
pub(crate) fn terms(text: &str) -> HashSet<String> {
    compose(text)
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| word.chars().count() >= 4 && !STOP_TERMS.contains(word))
        .map(str::to_string)
        .collect()
}

fn has_letter(word: &str) -> bool {
    word.chars().any(char::is_alphabetic)
}

/// A query word without its last two letters (at least four left).
fn query_stem(word: &str) -> String {
    let count = word.chars().count();
    word.chars().take(count.saturating_sub(2).max(4)).collect()
}

/// `**[D12]**` numbers in order, each once, as Swift's `\*\*\[D(\d+)\]\*\*` finds them:
/// a marker is taken whole, so its closing `**` never opens the next one, and the
/// number is a Swift `Int`.
pub(crate) fn open_numbers(text: &str) -> Vec<i64> {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find("**[D") {
        let after = &rest[at + 4..];
        let digits = after.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 && after[digits..].starts_with("]**") {
            if let Ok(number) = after[..digits].parse() {
                if !out.contains(&number) {
                    out.push(number);
                }
            }
            rest = &after[digits + 3..];
        } else {
            rest = &rest[at + 1..];
        }
    }
    out
}

// MARK: - Snapshot

/// What the search needs from every block, built on the first `find`.
struct Index {
    citations: Vec<HashSet<String>>,
    lowered: Vec<String>,
    postings: HashMap<String, Vec<usize>>,
    /// Words of the headings above each block, not of its own heading line.
    path_terms: Vec<Arc<HashSet<String>>>,
    searchable: usize,
}

/// One document version parsed once.
pub struct Snapshot {
    pub(crate) all: Vec<Block>,
    pub(crate) parsed: Vec<Option<Heading>>,
    pub(crate) definitions: Vec<bool>,
    /// The headings above every block, outermost first.
    pub(crate) paths: Vec<String>,
    index: OnceLock<Index>,
}

/// What a search found, by the blocks' places in the document.
pub(crate) struct Found {
    /// Those that fit, in order.
    pub(crate) blocks: Vec<usize>,
    /// One for each query.
    pub(crate) reports: Vec<Report>,
}

pub(crate) struct Report {
    query: String,
    pub(crate) status: &'static str,
    /// In order, also those that did not fit.
    pub(crate) matched: Vec<usize>,
    omitted: Vec<usize>,
    pub(crate) unmatched: Vec<String>,
}

/// The first 200 characters as Swift counts them (`prefix(200)`): a flag, an emoji
/// sequence or a letter with its marks is never cut in half.
fn clip(line: &str) -> String {
    // 200 bytes hold at most 200 characters: most headings stop here.
    if line.len() <= 200 {
        return line.to_string();
    }
    match line.grapheme_indices(true).nth(200) {
        Some((end, _)) => line[..end].to_string(),
        None => line.to_string(),
    }
}

impl Snapshot {
    pub fn new(document: &str) -> Snapshot {
        let mut section = String::new();
        let mut all = Vec::new();
        let mut parsed = Vec::new();
        for (index, text) in split_blocks(document).into_iter().enumerate() {
            let found = heading(text);
            if let Some(found) = &found {
                section = clip(&found.line);
            }
            all.push(Block { id: format!("b{index}"), section: section.clone(), text: text.to_string() });
            parsed.push(found);
        }
        let definitions = all.iter().map(|block| is_definition(&block.text)).collect();
        let mut chain: Vec<(usize, String)> = Vec::new();
        let mut above = String::new();
        let join = |chain: &[(usize, String)]| {
            chain.iter().map(|(_, line)| line.as_str()).collect::<Vec<_>>().join(" › ")
        };
        let paths = parsed
            .iter()
            .map(|found| {
                let Some(found) = found else { return above.clone() };
                while chain.last().is_some_and(|(depth, _)| *depth >= found.depth) {
                    chain.pop();
                }
                let path = join(&chain);
                chain.push((found.depth, clip(&found.line)));
                above = join(&chain);
                path
            })
            .collect();
        Snapshot { all, parsed, definitions, paths, index: OnceLock::new() }
    }

    fn block(&self, index: usize, with_path: bool) -> Value {
        let block = &self.all[index];
        let mut out = Map::new();
        out.insert("id".into(), json!(block.id));
        out.insert("section".into(), json!(block.section));
        out.insert("text".into(), json!(block.text));
        if with_path && !self.paths[index].is_empty() {
            out.insert("path".into(), json!(self.paths[index]));
        }
        Value::Object(out)
    }

    pub(crate) fn place(&self, id: &str) -> Option<usize> {
        self.all.iter().position(|block| block.id == id)
    }

    /// A heading and its own text: up to the next heading of any level or the citation definitions.
    pub(crate) fn own_text(&self, heading: usize) -> Range<usize> {
        let rest = heading + 1..self.all.len();
        heading..heading + 1 + rest.take_while(|at| self.parsed[*at].is_none() && !self.definitions[*at]).count()
    }

    /// The heading and every block up to the next heading of the same or a
    /// higher level, without citation definitions.
    pub(crate) fn section_indices(&self, start: usize) -> Vec<usize> {
        let depth = self.parsed[start].as_ref().map_or(0, |found| found.depth);
        let mut end = start + 1;
        while end < self.all.len() && !self.parsed[end].as_ref().is_some_and(|found| found.depth <= depth) {
            end += 1;
        }
        (start..end).filter(|index| !self.definitions[*index]).collect()
    }

    pub(crate) fn heading(&self, index: usize) -> Value {
        let found = self.parsed[index].as_ref().expect("a heading block");
        let bytes: usize = self.section_indices(index).iter().map(|i| self.all[*i].text.len()).sum();
        json!({"id": self.all[index].id, "title": found.line, "depth": found.depth, "bytes": bytes})
    }

    pub(crate) fn headings(&self, max_depth: usize) -> Vec<usize> {
        (0..self.all.len())
            .filter(|index| self.parsed[*index].as_ref().is_some_and(|found| found.depth <= max_depth))
            .collect()
    }

    /// Headings with this block ID, title or whole line.
    pub(crate) fn named(&self, query: &str) -> Vec<usize> {
        let lowered = compose(query).to_lowercase();
        let trimmed = swift_trim(&lowered);
        let is_named = |index: &usize| {
            self.parsed[*index].as_ref().is_some_and(|heading| {
                self.all[*index].id == query || heading.title == trimmed || compose(&heading.line).to_lowercase() == lowered
            })
        };
        (0..self.all.len()).filter(is_named).collect()
    }

    /// One section by heading block ID, title or whole heading line; whole
    /// blocks from `offset` up to `limit` bytes, at least one. Returns the read
    /// and the bytes of block text it carries.
    pub(crate) fn section(&self, query: &str, offset: usize, limit: usize) -> (Value, usize) {
        let lowered = compose(query).to_lowercase();
        let trimmed = swift_trim(&lowered);
        let found = self.named(query);
        if found.len() != 1 {
            let mut candidates = found.clone();
            if found.is_empty() && !trimmed.is_empty() {
                candidates = (0..self.all.len())
                    .filter(|index| self.parsed[*index].as_ref().is_some_and(|h| h.title.contains(trimmed)))
                    .take(10)
                    .collect();
            }
            let read = json!({
                "status": if found.is_empty() { "not_found" } else { "ambiguous" },
                "blocks": [], "total_blocks": 0,
                "matches": candidates.into_iter().map(|index| self.heading(index)).collect::<Vec<_>>(),
            });
            return (read, 0);
        }
        let section = self.section_indices(found[0]);
        let mut next = offset.min(section.len());
        let mut bytes = 0;
        let mut page = Vec::new();
        while next < section.len() {
            let cost = self.all[section[next]].text.len();
            if !page.is_empty() && bytes + cost > limit {
                break;
            }
            page.push(self.block(section[next], false));
            bytes += cost;
            next += 1;
        }
        let mut read = Map::new();
        read.insert("status".into(), json!(if next == section.len() { "complete" } else { "partial" }));
        read.insert("heading".into(), self.heading(found[0]));
        read.insert("blocks".into(), Value::Array(page));
        read.insert("total_blocks".into(), json!(section.len()));
        if next < section.len() {
            read.insert("next_offset".into(), json!(next));
        }
        read.insert("matches".into(), json!([]));
        (Value::Object(read), bytes)
    }

    pub(crate) fn sections(&self, queries: &[String], offset: usize, limit: usize) -> Value {
        let mut remaining = limit as i64;
        let mut reads = Vec::new();
        let mut not_read = Vec::new();
        for query in queries {
            if remaining <= 0 {
                not_read.push(query.clone());
                continue;
            }
            let (read, bytes) = self.section(query, offset, remaining as usize);
            remaining -= bytes as i64;
            reads.push(json!({"query": query, "read": read}));
        }
        json!({"sections": reads, "not_read": not_read})
    }

    pub(crate) fn blocks(&self, ids: &[String]) -> Value {
        let wanted: HashSet<&str> = ids.iter().map(String::as_str).collect();
        let found: Vec<usize> = (0..self.all.len())
            .filter(|index| wanted.contains(self.all[*index].id.as_str()) && !self.definitions[*index])
            .collect();
        let present: HashSet<&str> = found.iter().map(|index| self.all[*index].id.as_str()).collect();
        json!({
            "blocks": found.iter().map(|index| self.block(*index, true)).collect::<Vec<_>>(),
            "missing": ids.iter().filter(|id| !present.contains(id.as_str())).collect::<Vec<_>>(),
        })
    }

    /// Paragraphs with a `**[D12]**` marker, one entry per number, in document order.
    pub(crate) fn open_items(&self) -> Vec<Value> {
        let mut items = Vec::new();
        for (index, block) in self.all.iter().enumerate() {
            if self.definitions[index] || !block.text.contains("**[D") {
                continue;
            }
            for number in open_numbers(&block.text) {
                let mut item = Map::new();
                item.insert("number".into(), json!(number));
                item.insert("id".into(), json!(block.id));
                if !self.paths[index].is_empty() {
                    item.insert("path".into(), json!(self.paths[index]));
                }
                item.insert("text".into(), json!(swift_trim(&block.text)));
                items.push(Value::Object(item));
            }
        }
        items
    }

    fn index(&self) -> &Index {
        self.index.get_or_init(|| {
            let mut postings: HashMap<String, Vec<usize>> = HashMap::new();
            for (index, block) in self.all.iter().enumerate() {
                if !self.definitions[index] {
                    for word in terms(&block.text) {
                        postings.entry(word).or_default().push(index);
                    }
                }
            }
            let mut chain: Vec<(usize, HashSet<String>)> = Vec::new();
            let mut above = Arc::new(HashSet::new());
            let union = |chain: &[(usize, HashSet<String>)]| {
                Arc::new(chain.iter().flat_map(|(_, words)| words.iter().cloned()).collect::<HashSet<_>>())
            };
            let path_terms = self
                .parsed
                .iter()
                .map(|found| {
                    let Some(found) = found else { return above.clone() };
                    while chain.last().is_some_and(|(depth, _)| *depth >= found.depth) {
                        chain.pop();
                    }
                    let path = union(&chain);
                    chain.push((found.depth, terms(&found.title)));
                    above = union(&chain);
                    path
                })
                .collect();
            Index {
                citations: self.all.iter().map(|block| context_ids(&block.text)).collect(),
                lowered: self.all.iter().map(|block| compose(&block.text).to_lowercase()).collect(),
                postings,
                path_terms,
                searchable: self.definitions.iter().filter(|definition| !**definition).count(),
            }
        })
    }

    /// Blocks with `word` as a whole word: three-letter query words are matched
    /// literally, not as a stem.
    fn blocks_with_word(&self, word: &str) -> HashSet<usize> {
        let index = self.index();
        let mut out = HashSet::new();
        for (i, text) in index.lowered.iter().enumerate() {
            if self.definitions[i] {
                continue;
            }
            let whole = text.match_indices(word).any(|(at, found)| {
                let before = text[..at].chars().next_back();
                let after = text[at + found.len()..].chars().next();
                !before.is_some_and(char::is_alphanumeric) && !after.is_some_and(char::is_alphanumeric)
            });
            if whole {
                out.insert(i);
            }
        }
        out
    }

    fn blocks_starting_with(&self, stem: &str) -> HashSet<usize> {
        let mut out = HashSet::new();
        for (word, blocks) in &self.index().postings {
            if word.starts_with(stem) {
                out.extend(blocks.iter().copied());
            }
        }
        out
    }

    /// The Swift context search: per clause (`;` separates alternatives) every
    /// block is scored by citation, section, literal match and the weighted share
    /// of the words; clauses take turns under one byte budget, and a heading
    /// comes with its first body block.
    pub(crate) fn search(&self, requests: &[String], limit: usize) -> Found {
        let index = self.index();
        let count = self.all.len();
        let mut stems: HashMap<String, Arc<HashSet<usize>>> = HashMap::new();
        let mut matching = |stem: &str| -> Arc<HashSet<usize>> {
            if let Some(known) = stems.get(stem) {
                return known.clone();
            }
            let found = Arc::new(if stem.chars().count() == 3 {
                self.blocks_with_word(stem)
            } else {
                self.blocks_starting_with(stem)
            });
            stems.insert(stem.to_string(), found.clone());
            found
        };
        let covers = |words: &HashSet<String>, stem: &str| words.iter().any(|word| word.starts_with(stem));

        let mut lanes: Vec<Vec<usize>> = Vec::new();
        let mut matched: Vec<HashSet<usize>> = vec![HashSet::new(); requests.len()];
        for (request_index, request) in requests.iter().enumerate() {
            for clause in request.split(';').filter(|clause| !clause.is_empty()) {
                let lower = compose(clause).to_lowercase();
                let ids = context_ids(clause);
                let mut query: HashSet<String> = terms(clause).iter().map(|word| query_stem(word)).collect();
                query.extend(
                    lower
                        .split(|c: char| !c.is_alphanumeric())
                        .filter(|word| word.chars().count() == 3)
                        .map(str::to_string),
                );
                // A word found in more than a tenth of the blocks names no topic.
                query.retain(|stem| matching(stem).len() <= (count / 10).max(3));
                let prefix = clause.split(':').find(|part| !part.is_empty()).unwrap_or(clause);
                let prefix_words: HashSet<String> =
                    terms(prefix).iter().filter(|word| has_letter(word)).map(|word| query_stem(word)).collect();
                let mut sections = HashSet::new();
                for (i, found) in self.parsed.iter().enumerate() {
                    let Some(found) = found else { continue };
                    let title_words: HashSet<String> =
                        terms(&found.title).into_iter().filter(|word| has_letter(word)).collect();
                    let overlap = query.iter().filter(|stem| covers(&title_words, stem)).count();
                    let prefix_match = clause.contains(':')
                        && !prefix_words.is_empty()
                        && prefix_words.iter().all(|stem| covers(&title_words, stem));
                    let titled = !found.title.is_empty() && lower.contains(&found.title);
                    if !(titled || prefix_match || (overlap >= 2 && overlap * 2 >= title_words.len())) {
                        continue;
                    }
                    sections.insert(i);
                    for j in i + 1..count {
                        if self.parsed[j].as_ref().is_some_and(|next| next.depth <= found.depth) {
                            break;
                        }
                        sections.insert(j);
                    }
                }
                let needle = swift_trim(&lower);
                let mut query: Vec<String> = query.into_iter().collect();
                query.sort(); // A sum's last bit depends on the order, and it decides ties.
                let query_blocks: Vec<Arc<HashSet<usize>>> = query.iter().map(|stem| matching(stem)).collect();
                let weights: Vec<f64> = query_blocks
                    .iter()
                    .map(|found| (1.0 + index.searchable as f64 / (1 + found.len()) as f64).ln())
                    .collect();
                let total = weights.iter().sum::<f64>().max(f64::MIN_POSITIVE);
                let mut ranked: Vec<(usize, i64)> = Vec::new();
                for i in 0..count {
                    if self.definitions[i] {
                        continue;
                    }
                    let citation = !index.citations[i].is_disjoint(&ids);
                    let exact = !needle.is_empty() && index.lowered[i].contains(needle);
                    // Rare words count more; a word found only in the headings above
                    // the block counts half, and only once the block itself matches.
                    let (mut own, mut in_path) = (0.0, 0.0);
                    for (k, found) in query_blocks.iter().enumerate() {
                        if found.contains(&i) {
                            own += weights[k];
                        } else if index.path_terms[i].iter().any(|word| word.starts_with(query[k].as_str())) {
                            in_path += weights[k];
                        }
                    }
                    let words = if own > 0.0 { 1 + (99.0 * ((own + in_path / 2.0) / total).min(1.0)).round() as i64 } else { 0 };
                    let score = if citation { 1200 } else { 0 }
                        + if sections.contains(&i) { 800 } else { 0 }
                        + if exact { 1000 } else { 0 }
                        + words;
                    if score > 0 {
                        ranked.push((i, score));
                        matched[request_index].insert(i);
                    }
                }
                ranked.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
                lanes.push(ranked.into_iter().map(|(i, _)| i).collect());
            }
        }

        let mut chosen: HashSet<usize> = HashSet::new();
        let mut bytes = 0;
        let mut positions = vec![0; lanes.len()];
        let mut progress = true;
        while progress {
            progress = false;
            for (lane, candidates) in lanes.iter().enumerate() {
                let Some(&i) = candidates.get(positions[lane]) else { continue };
                positions[lane] += 1;
                progress = true;
                let mut unit = vec![i];
                if let Some(found) = &self.parsed[i] {
                    for next in i + 1..count {
                        if self.definitions[next] {
                            break;
                        }
                        match &self.parsed[next] {
                            Some(child) if child.depth <= found.depth => break,
                            Some(_) => unit.push(next),
                            None => {
                                unit.push(next);
                                break;
                            }
                        }
                    }
                } else if let Some(parent) = (0..i).rev().find(|j| self.parsed[*j].is_some()) {
                    unit.push(parent);
                }
                unit.retain(|j| !chosen.contains(j));
                let cost: usize = unit.iter().map(|j| self.all[*j].text.len()).sum();
                if bytes + cost <= limit {
                    chosen.extend(unit);
                    bytes += cost;
                }
            }
        }

        let reports: Vec<Report> = requests
            .iter()
            .enumerate()
            .map(|(request_index, request)| {
                let mut all: Vec<usize> = matched[request_index].iter().copied().collect();
                all.sort_unstable();
                let omitted: Vec<usize> = all.iter().filter(|i| !chosen.contains(i)).copied().collect();
                let mut unmatched: Vec<String> = terms(request)
                    .into_iter()
                    .filter(|word| has_letter(word) && matching(&query_stem(word)).is_empty())
                    .collect();
                unmatched.sort();
                Report {
                    query: request.clone(),
                    status: if all.is_empty() {
                        "not_found"
                    } else if omitted.is_empty() {
                        "matched"
                    } else {
                        "partial"
                    },
                    matched: all,
                    omitted,
                    unmatched,
                }
            })
            .collect();
        let mut blocks: Vec<usize> = chosen.into_iter().collect();
        blocks.sort_unstable();
        Found { blocks, reports }
    }

    pub(crate) fn find(&self, requests: &[String], limit: usize) -> Value {
        let found = self.search(requests, limit);
        json!({
            "blocks": found.blocks.into_iter().map(|i| self.block(i, true)).collect::<Vec<_>>(),
            "reports": found.reports.iter().map(|report| json!({
                "query": report.query, "status": report.status,
                "omitted_for_budget": report.omitted.iter().map(|i| &self.all[*i].id).collect::<Vec<_>>(),
                "unmatched_terms": report.unmatched,
            })).collect::<Vec<_>>(),
        })
    }

    /// Blocks that hold the words exactly as written, but for upper and lower case; `ß` is `SS` in upper case.
    pub(crate) fn mentions(&self, words: &str) -> Vec<usize> {
        let needle = compose(swift_trim(words)).to_lowercase().replace('ß', "ss");
        let lowered = &self.index().lowered;
        let is_mentioned = |i: &usize| {
            let text = &lowered[*i];
            !self.definitions[*i] && if text.contains('ß') { text.replace('ß', "ss").contains(&needle) } else { text.contains(&needle) }
        };
        (0..self.all.len()).filter(|_| !needle.is_empty()).filter(is_mentioned).collect()
    }
}

// MARK: - Tools

#[derive(PartialEq)]
struct Stamp {
    path: PathBuf,
    size: u64,
    modified: SystemTime,
}

/// The document tools of the MCP server. The document is parsed once per file
/// version (path, size and modification time), so a call is a lookup.
#[derive(Default)]
pub struct DocumentTools {
    loaded: Option<(Stamp, Arc<Snapshot>, String)>,
}

/// Keys in sorted order whatever `serde_json` was built with, as the Swift
/// encoder prints them.
pub(crate) fn sorted(value: &Value) -> String {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let fields: Vec<String> =
                keys.into_iter().map(|key| format!("{}:{}", Value::String(key.clone()), sorted(&map[key]))).collect();
            format!("{{{}}}", fields.join(","))
        }
        Value::Array(items) => format!("[{}]", items.iter().map(sorted).collect::<Vec<_>>().join(",")),
        other => other.to_string(),
    }
}

fn strings(value: Option<&Value>) -> Vec<String> {
    let list: Vec<&str> = match value {
        Some(Value::Array(items)) => items.iter().filter_map(Value::as_str).collect(),
        Some(Value::String(one)) => vec![one.as_str()],
        _ => Vec::new(),
    };
    list.into_iter().map(swift_trim).filter(|item| !item.is_empty()).map(str::to_string).collect()
}

pub(crate) fn integer(value: Option<&Value>) -> Option<i64> {
    match value? {
        // Swift reads the argument with `as? Int`, which takes a whole float (700.0) too.
        Value::Number(number) => number.as_i64().or_else(|| {
            let float = number.as_f64()?;
            let whole = float.fract() == 0.0 && (-9.0e18..=9.0e18).contains(&float);
            whole.then_some(float as i64)
        }),
        // Swift's `Int(String)` does not trim: " 3" is no number.
        Value::String(text) => text.parse().ok(),
        _ => None,
    }
}

fn offset(arguments: &Map<String, Value>) -> usize {
    integer(arguments.get("offset")).unwrap_or(0).max(0) as usize
}

fn byte_limit(arguments: &Map<String, Value>) -> usize {
    (integer(arguments.get("limit_bytes")).unwrap_or(48_000).max(1) as usize).min(MAX_BYTES)
}

impl DocumentTools {
    pub fn handles(name: &str) -> bool {
        name.starts_with("document_")
    }

    fn load(&mut self, document: Option<&Path>) -> Result<(Arc<Snapshot>, String), String> {
        let Some(path) = document else {
            return Err(format!(
                "No personal document is configured: start the server with {DOCUMENT_ENV}=/path/to/document.md."
            ));
        };
        let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        let (Ok(meta), true) = (std::fs::metadata(path), path.is_file()) else {
            return Err(format!("The personal document is not readable: {name}"));
        };
        let stamp =
            Stamp { path: path.to_path_buf(), size: meta.len(), modified: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH) };
        if let Some((known, snapshot, version)) = &self.loaded {
            if *known == stamp {
                return Ok((snapshot.clone(), version.clone()));
            }
        }
        let text = std::fs::read(path)
            .ok()
            .and_then(|data| String::from_utf8(data).ok())
            .ok_or_else(|| format!("The personal document is not readable UTF-8 text: {name}"))?;
        // The version covers the file's bytes, a BOM included; the reader never sees that BOM.
        let digest = Sha256::digest(text.as_bytes());
        let version: String = digest[..6].iter().map(|byte| format!("{byte:02x}")).collect();
        let snapshot = Arc::new(Snapshot::new(without_bom(&text)));
        self.loaded = Some((stamp, snapshot.clone(), version.clone()));
        Ok((snapshot, version))
    }

    /// Runs one `document_*` tool; the result is `{"result": …, "version": …}`.
    pub fn call(&mut self, document: Option<&Path>, name: &str, arguments: &Map<String, Value>) -> Result<String, String> {
        let (snapshot, version) = self.load(document)?;
        if let Some(expected) = arguments.get("version").and_then(Value::as_str) {
            if expected != version {
                return Err(format!(
                    "The document changed (version {version}, not {expected}): block IDs moved. Read document_outline again."
                ));
            }
        }
        let result = match name {
            "document_outline" => {
                let depth = integer(arguments.get("max_depth")).unwrap_or(6).max(0) as usize;
                let offset = offset(arguments);
                let headings = snapshot.headings(depth);
                let page: Vec<Value> =
                    headings.iter().skip(offset).take(1_000).map(|index| snapshot.heading(*index)).collect();
                let mut out = Map::new();
                if offset + page.len() < headings.len() {
                    out.insert("next_offset".into(), json!(offset + page.len()));
                }
                out.insert("total".into(), json!(headings.len()));
                out.insert("headings".into(), Value::Array(page));
                Value::Object(out)
            }
            "document_section" => {
                let queries = strings(arguments.get("sections"));
                if !(1..=8).contains(&queries.len()) {
                    return Err("sections must list 1 to 8 heading IDs or titles".into());
                }
                let offset = offset(arguments);
                if offset != 0 && queries.len() != 1 {
                    return Err("offset continues one section: pass a single section with it".into());
                }
                snapshot.sections(&queries, offset, byte_limit(arguments))
            }
            "document_find" => {
                let queries = strings(arguments.get("queries"));
                if !(1..=5).contains(&queries.len()) || queries.iter().any(|query| query.graphemes(true).count() > 200) {
                    return Err("queries must list 1 to 5 non-empty strings of at most 200 characters".into());
                }
                snapshot.find(&queries, byte_limit(arguments))
            }
            "document_blocks" => {
                let ids = strings(arguments.get("ids"));
                if !(1..=50).contains(&ids.len()) {
                    return Err("ids must list 1 to 50 block IDs".into());
                }
                snapshot.blocks(&ids)
            }
            "document_open_items" => {
                let all = snapshot.open_items();
                let offset = offset(arguments).min(all.len());
                let limit = (integer(arguments.get("limit_bytes")).unwrap_or(OPEN_ITEMS_BYTES as i64).max(1) as usize)
                    .min(OPEN_ITEMS_BYTES);
                // The envelope (version, total, next_offset, brackets) is a fixed allowance.
                let mut bytes = 160;
                let mut page = Vec::new();
                for item in all.iter().skip(offset) {
                    let cost = sorted(item).len() + 1;
                    if !page.is_empty() && bytes + cost > limit {
                        break;
                    }
                    page.push(item.clone());
                    bytes += cost;
                }
                let mut out = Map::new();
                if offset + page.len() < all.len() {
                    out.insert("next_offset".into(), json!(offset + page.len()));
                }
                out.insert("total".into(), json!(all.len()));
                out.insert("items".into(), Value::Array(page));
                Value::Object(out)
            }
            _ => return Err(format!("Unknown tool: {name}")),
        };
        Ok(sorted(&json!({"version": version, "result": result})))
    }
}

pub fn tools() -> Vec<Value> {
    let version = json!({"type": "string", "description": "`version` from an earlier result; the call fails if the document changed since"});
    let limit = json!({"type": "integer", "description": format!("Maximum UTF-8 bytes of block text in this result (default 48000, max {MAX_BYTES})")});
    let tool = |name: &str, description: String, mut properties: Value, required: &[&str]| {
        properties["version"] = version.clone();
        json!({"name": name, "description": description,
               "inputSchema": {"type": "object", "properties": properties, "required": required}})
    };
    vec![
        tool(
            "document_outline",
            "Headings of the user's personal document with block IDs, depth and subtree size in bytes. Start here. max_depth 2 gives a short map of a large document.".into(),
            json!({"max_depth": {"type": "integer", "minimum": 1, "maximum": 6},
                   "offset": {"type": "integer", "minimum": 0, "description": "First heading of the page (from next_offset)"}}),
            &[],
        ),
        tool(
            "document_section",
            "Read whole sections (with subsections) of the personal document: up to 8 heading block IDs (b12) or exact heading titles in one call. Sections share limit_bytes in the order given; a section that did not fit entirely returns status partial with next_offset, the ones not started are listed in not_read. offset continues one section.".into(),
            json!({"sections": {"type": "array", "items": {"type": "string"}, "minItems": 1, "maxItems": 8},
                   "offset": {"type": "integer", "minimum": 0, "description": "First block of the page; only with a single section"},
                   "limit_bytes": limit}),
            &["sections"],
        ),
        tool(
            "document_find",
            "Search the personal document: up to 5 literal phrases or word sets in one call (a `;` inside a query separates alternatives). Picks the best matches first (rare words weigh more) and returns them in document order, each with its heading and `path` (all headings above it), under one shared limit_bytes, round-robin across queries, and per query a status (matched / partial / not_found), the block IDs left out for budget and the words that occur nowhere. Lexical only: no match does not prove the topic is absent.".into(),
            json!({"queries": {"type": "array", "items": {"type": "string"}, "minItems": 1, "maxItems": 5},
                   "limit_bytes": limit}),
            &["queries"],
        ),
        tool(
            "document_blocks",
            "Read exact blocks of the personal document by ID (from an outline, a section or omitted_for_budget), up to 50, each with `path` (the headings above it).".into(),
            json!({"ids": {"type": "array", "items": {"type": "string"}, "minItems": 1, "maxItems": 50}}),
            &["ids"],
        ),
        tool(
            "document_open_items",
            format!("Open matters of the personal document: every paragraph that carries a **[D12]** marker, in document order, each with its number, block ID, `path` (the headings above it) and whole text. Start here for any question about tasks, to-dos or what is still open: the list is complete and needs no search, the rest of the document is history. The whole result stays under {OPEN_ITEMS_BYTES} bytes; a longer list continues from next_offset."),
            json!({"offset": {"type": "integer", "minimum": 0, "description": "First item of the page (from next_offset)"},
                   "limit_bytes": {"type": "integer", "description": format!("Maximum UTF-8 bytes of this whole result (default and max {OPEN_ITEMS_BYTES})")}}),
            &[],
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    const DOCUMENT: &str = "# Жизнь\n\nВступление без темы.\n\n## Работа\n\nДоговор с Ромашкой подписан [S12]. **[D3]** Нужно отправить счёт.\n\n\
        ### Налоги\n\nНалоговая прислала письмо в марте.\n\n## Дом\n\n<a id=\"x\"></a>\n### Ремонт\n\nКупить краску. **[D7]** и **[D3]**\n\n\
        [S12]: Wimm_2026-01-01_10-00-00_AAAAAAAA\n";

    fn call(tools: &mut DocumentTools, path: &Path, name: &str, arguments: Value) -> Value {
        let text = tools.call(Some(path), name, arguments.as_object().unwrap()).unwrap();
        serde_json::from_str::<Value>(&text).unwrap()["result"].clone()
    }

    fn document() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("me.md");
        std::fs::write(&path, DOCUMENT).unwrap();
        (dir, path)
    }

    #[test]
    fn blocks_and_headings_follow_the_swift_rules() {
        assert_eq!(split_blocks("a\n\n\nb"), ["a\n\n", "\nb"]);
        assert_eq!(split_blocks("a\n \t\nb\n"), ["a\n \t\n", "b\n"]);
        let found = heading("  <a id=\"x\"></a>\n ##  Мой Дом \nтекст").unwrap();
        assert_eq!((found.line.as_str(), found.title.as_str(), found.depth), ("## Мой Дом", "мой дом", 2));
        assert!(heading("#######  семь").is_none() && heading("#без пробела").is_none() && heading("текст").is_none());
        assert!(is_definition("x\n[S12]: файл") && !is_definition("см. [S12]: вот"));
        assert_eq!(context_ids("S12, U3 и WS4 xS5"), HashSet::from(["S12".to_string(), "U3".to_string()]));
        assert_eq!(open_numbers("**[D7]** и **[D3]**, снова **[D7]**, **[D]**"), [7, 3]);
    }

    #[test]
    fn outline_sections_blocks_and_open_items() {
        let (_dir, path) = document();
        let mut tools = DocumentTools::default();
        let outline = call(&mut tools, &path, "document_outline", json!({"max_depth": 2}));
        let titles: Vec<&str> = outline["headings"].as_array().unwrap().iter().map(|h| h["title"].as_str().unwrap()).collect();
        assert_eq!(titles, ["# Жизнь", "## Работа", "## Дом"]);
        assert_eq!(outline["total"], 3);

        let read = call(&mut tools, &path, "document_section", json!({"sections": ["работа", "нет такого"]}));
        let work = &read["sections"][0]["read"];
        assert_eq!(work["status"], "complete");
        assert_eq!(work["total_blocks"], 4, "the heading, its paragraph and the subsection");
        assert_eq!(read["sections"][1]["read"]["status"], "not_found");

        let page = call(&mut tools, &path, "document_section", json!({"sections": "b2", "limit_bytes": 10}));
        let work = &page["sections"][0]["read"];
        assert_eq!((work["status"].as_str(), work["next_offset"].as_i64()), (Some("partial"), Some(1)));

        let blocks = call(&mut tools, &path, "document_blocks", json!({"ids": ["b5", "b9", "b99"]}));
        assert_eq!(blocks["blocks"][0]["path"], "# Жизнь › ## Работа › ### Налоги");
        assert_eq!(blocks["missing"], json!(["b9", "b99"]), "a citation definition is not a block to read");

        let open = call(&mut tools, &path, "document_open_items", json!({}));
        let numbers: Vec<i64> = open["items"].as_array().unwrap().iter().map(|i| i["number"].as_i64().unwrap()).collect();
        assert_eq!(numbers, [3, 7, 3]);
        assert_eq!(open["items"][1]["path"], "# Жизнь › ## Дом › ### Ремонт");
    }

    #[test]
    fn find_ranks_and_reports() {
        let (_dir, path) = document();
        let mut tools = DocumentTools::default();
        let found = call(&mut tools, &path, "document_find", json!({"queries": ["налоговой письмо", "самолёт"]}));
        let ids: Vec<&str> = found["blocks"].as_array().unwrap().iter().map(|b| b["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["b4", "b5"], "the paragraph comes with its heading");
        assert_eq!(found["reports"][0]["status"], "matched");
        assert_eq!(found["reports"][1]["status"], "not_found");
        assert_eq!(found["reports"][1]["unmatched_terms"], json!(["самолёт"]));

        let cited = call(&mut tools, &path, "document_find", json!({"queries": ["S12"], "limit_bytes": 1}));
        assert_eq!(cited["reports"][0]["status"], "partial");
        assert_eq!(cited["reports"][0]["omitted_for_budget"], json!(["b3"]));
    }

    #[test]
    fn version_guards_block_ids() {
        let (_dir, path) = document();
        let mut tools = DocumentTools::default();
        let first = tools.call(Some(&path), "document_outline", &Map::new()).unwrap();
        let version = serde_json::from_str::<Value>(&first).unwrap()["version"].as_str().unwrap().to_string();
        assert_eq!(version.len(), 12);
        assert!(first.starts_with("{\"result\":{\"headings\":"), "keys are sorted: {first}");
        std::fs::write(&path, "# Другое\n\nТекст длиннее прежнего, чтобы размер файла изменился.\n").unwrap();
        let stale = tools.call(Some(&path), "document_outline", json!({"version": version}).as_object().unwrap());
        assert!(stale.unwrap_err().contains("The document changed"));
        assert!(tools.call(None, "document_outline", &Map::new()).unwrap_err().contains("No personal document"));
    }

    /// The edge rules that Rust/crates/wimm-core/tests/document_parity.rs holds against Swift.
    #[test]
    fn edges_follow_foundation() {
        assert_eq!(split_blocks("a\r\n\nb"), ["a\r\n\nb"], "CR LF is one character for the blank line");
        assert_eq!(split_blocks("a\r\n\n\nb"), ["a\r\n\n\n", "b"]);
        assert!(is_definition("дело\u{2028}[S1]: a") && is_definition("дело\r[U2]: a") && !is_definition("дело [S1]: a"));
        assert_eq!(open_numbers("**[D5]**[D6]** **[D007]** **[D9223372036854775808]** **[D7]**"), [5, 7]);
        assert_eq!(swift_trim("\u{200B}\u{3000} a\u{A0}\u{2028}\u{200B}\r\n"), "a");
        assert_eq!(swift_trim("\u{FEFF}a\u{2060}"), "\u{FEFF}a\u{2060}");
        assert_eq!(heading("# Дела\u{200B}\n\n").unwrap().line, "# Дела");
        assert_eq!(without_bom("\u{FEFF}\u{FEFF}# a"), "\u{FEFF}# a");
        let flags = "🇩🇪".repeat(250);
        assert_eq!(clip(&flags), "🇩🇪".repeat(200));
        assert_eq!(clip(&"я".repeat(250)), "я".repeat(200));
        assert_eq!(integer(Some(&json!(" 3"))), None);
        assert_eq!(integer(Some(&json!("3"))), Some(3));
        assert_eq!(integer(Some(&json!(700.0))), Some(700));
        assert_eq!(integer(Some(&json!(2.5))), None);
        assert_eq!(integer(Some(&json!(u64::MAX))), None);
    }
}
