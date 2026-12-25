//! The secretary's source registry: `<document>.sources.json` in the workspace, one row
//! for each note the document was made from.
//!
//! An outside agent may edit the workspace, so a malformed row is a refusal that names it.
//! A refusal's text goes to the agent and into reports. Its words are those of Swift's
//! `SecretaryRegistry`, which reads the same file until the last slice of stage 10.
use crate::document::sorted;
use crate::letters::{nfc, swift_trim, without_bom};
use crate::store::resolve;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Component, Path, PathBuf};
use unicode_segmentation::{GraphemeCursor, UnicodeSegmentation};

const STATUSES: [&str; 5] = ["applied", "duplicate", "noise", "pending", "failed"];

/// What `view` shows of a row. A row may hold more.
const SHOWN: [&str; 16] = [
    "source_id",
    "path",
    "note_file",
    "status",
    "reason",
    "sha256",
    "read_sha256",
    "read_scope",
    "primary_text_read",
    "audio_listened",
    "original_image_viewed",
    "reviewed_on",
    "duplicate_of",
    "merged_with",
    "removed_from_wimm",
    "wimm_unindexed",
];

pub fn path(document: &Path) -> PathBuf {
    document.with_extension("sources.json")
}

pub(crate) struct Registry {
    /// Without its `sources`.
    pub(crate) root: Map<String, Value>,
    /// Every row has its own `S<n>` `source_id`, a known `status` and a text `path`.
    pub(crate) rows: Vec<Map<String, Value>>,
    counts: BTreeMap<String, i64>,
    /// The highest `S<n>` in use, 0 for an empty registry.
    pub(crate) max_number: i64,
}

impl Registry {
    pub(crate) fn parse(bytes: &[u8]) -> Result<Registry, String> {
        let text = std::str::from_utf8(bytes).map_err(|_| "registry: not valid JSON (it is not UTF-8)")?;
        let root = serde_json::from_str(without_bom(text)).map_err(|error| format!("registry: not valid JSON ({error})"))?;
        let Value::Object(mut root) = root else { return Err("registry: top level is not an object".into()) };
        let list = match root.remove("sources") {
            None => return Err("registry: no sources array".into()),
            Some(Value::Array(list)) => list,
            Some(_) => return Err("registry: sources is not an array".into()),
        };
        let mut registry = Registry { root, rows: Vec::with_capacity(list.len()), counts: BTreeMap::new(), max_number: 0 };
        let mut known = HashSet::with_capacity(list.len());
        for (index, element) in list.into_iter().enumerate() {
            let at = format!("registry: sources[{index}]");
            let Value::Object(row) = element else { return Err(format!("{at} is not an object")) };
            let id = match row.get("source_id") {
                None => return Err(format!("{at}: missing source_id")),
                Some(Value::String(id)) => id.clone(),
                Some(_) => return Err(format!("{at}: source_id is not a string")),
            };
            let Some(number) = number(&id) else { return Err(format!("{at}: source_id {} is not S<number>", quoted(&id))) };
            if !known.insert(id.clone()) {
                return Err(format!("{at}: duplicate source_id {id}"));
            }
            let at = format!("{at} ({id})");
            let status = match row.get("status") {
                None => return Err(format!("{at}: missing status")),
                Some(Value::String(status)) => status.clone(),
                Some(_) => return Err(format!("{at}: status is not a string")),
            };
            if !STATUSES.contains(&status.as_str()) {
                return Err(format!("{at}: unknown status {}; expected one of {}", quoted(&status), STATUSES.join(", ")));
            }
            match row.get("path") {
                None => return Err(format!("{at}: missing path")),
                Some(Value::String(_)) => {}
                Some(_) => return Err(format!("{at}: path is not a string")),
            }
            *registry.counts.entry(status).or_default() += 1;
            registry.max_number = registry.max_number.max(number);
            registry.rows.push(row);
        }
        Ok(registry)
    }

    /// Each pass adds one.
    pub(crate) fn check_batches(&self) -> Result<(), String> {
        match self.root.get("batches") {
            None | Some(Value::Array(_)) => Ok(()),
            Some(_) => Err("Registry batches must be an array.".into()),
        }
    }

    /// `source_count` and `counts` must agree with the rows.
    pub(crate) fn check_counts(&self) -> Result<(), String> {
        let total = self.root.get("source_count").and_then(whole);
        let counts = self.root.get("counts").and_then(Value::as_object).and_then(|counts| {
            counts.iter().map(|(status, count)| Some((status.clone(), whole(count)?))).collect::<Option<BTreeMap<_, _>>>()
        });
        if total != i64::try_from(self.rows.len()).ok() || counts.as_ref() != Some(&self.counts) {
            return Err("Registry source_count/counts disagree with sources.".into());
        }
        Ok(())
    }
}

/// Notes the user put on hold, by their media file's name. A pass never offers one.
#[derive(Default)]
pub(crate) struct Holds(HashMap<String, Hold>);

pub(crate) struct Hold {
    pub(crate) source: String,
    pub(crate) reason: String,
    sidecar: String,
}

impl Holds {
    /// A registry that cannot be read holds nothing: the note then counts and the boundary waits.
    pub(crate) fn read(document: &Path) -> Holds {
        let registry = fs::read(path(document)).ok().and_then(|bytes| Registry::parse(&bytes).ok());
        registry.zip(document.parent()).map(|(registry, folder)| Holds::of(&registry, folder)).unwrap_or_default()
    }

    /// `folder` is the document's.
    pub(crate) fn of(registry: &Registry, folder: &Path) -> Holds {
        let mut rows: HashMap<Cow<str>, Vec<&Map<String, Value>>> = HashMap::new();
        for row in registry.rows.iter().filter(|row| is_held(row)) {
            rows.entry(nfc(row.get("note_file").and_then(Value::as_str).unwrap_or_default())).or_default().push(row);
        }
        // Two rows for one file and neither says which note is meant.
        let held = rows.into_iter().filter(|(file, rows)| !file.is_empty() && rows.len() == 1);
        Holds(held.filter_map(|(file, rows)| {
            let text = |of: &Map<String, Value>, key: &str| Some(of.get(key)?.as_str()?.to_string());
            let hold = Hold {
                source: text(rows[0], "source_id")?,
                reason: text(rows[0].get("user_exclusion")?.as_object()?, "reason")?,
                sidecar: place(folder, rows[0].get("path")?.as_str()?)?,
            };
            Some((file.into_owned(), hold))
        }).collect())
    }

    pub(crate) fn of_note(&self, file: &str, sidecar: &Path) -> Option<&Hold> {
        self.0.get(nfc(file).as_ref()).filter(|hold| hold.sidecar == spelled(sidecar))
    }
}

/// The file a row's `path` names, to compare with `spelled`.
pub(crate) fn place(folder: &Path, path: &str) -> Option<String> {
    Some(spelled(&target(folder, &percent_decoded(path)?)))
}

/// Where a relative path of the registry or of a citation leads from the document's `folder`.
pub(crate) fn target(folder: &Path, path: &str) -> PathBuf {
    without_dots(&folder.join(path.trim_start_matches('/')))
}

/// Only what the user asked for in so many words, as `SecretaryUserHold` writes it.
fn is_held(row: &Map<String, Value>) -> bool {
    let Some(hold) = row.get("user_exclusion").and_then(Value::as_object) else { return false };
    let text = |key: &str| hold.get(key).and_then(Value::as_str).unwrap_or_default();
    hold.get("active").and_then(whole) == Some(1)
        && (text("authority"), text("scope"), text("resume")) == ("user", "source", "explicit_user_release")
        && !swift_trim(text("reason")).is_empty()
}

/// `..` goes before links are followed, as in Foundation: the folder may itself be a link.
fn without_dots(path: &Path) -> PathBuf {
    path.components().fold(PathBuf::new(), |mut clean, part| {
        match part {
            Component::CurDir => {}
            Component::ParentDir => drop(clean.pop()),
            part => clean.push(part),
        }
        clean
    })
}

pub(crate) fn spelled(path: &Path) -> String {
    nfc(&resolve(path).to_string_lossy()).into_owned()
}

/// `S<n>` → n, below the largest number so that the next one still fits.
fn number(id: &str) -> Option<i64> {
    let digits = id.strip_prefix('S')?;
    if digits.is_empty() || !digits.bytes().all(|digit| digit.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok().filter(|number| *number < i64::MAX)
}

/// Swift reads 1.0 and `true` as 1 here.
pub(crate) fn whole(value: &Value) -> Option<i64> {
    match value {
        Value::Bool(flag) => Some(i64::from(*flag)),
        Value::Number(number) => number.as_i64().or_else(|| {
            let number = number.as_f64().filter(|number| number.fract() == 0.0 && number.abs() < 9e15)?;
            Some(number as i64)
        }),
        _ => None,
    }
}

fn quoted(text: &str) -> String {
    format!("\"{}\"", first(text, 80).unwrap_or(text))
}

/// The first `count` characters, as Swift counts them. None when there are no more than that.
fn first(text: &str, count: usize) -> Option<&str> {
    if text.len() <= count {
        return None;
    }
    text.grapheme_indices(true).nth(count).map(|(end, _)| &text[..end])
}

/// Which rows to show. All that is asked for must fit; a request for nothing shows only the counts.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct View {
    document: PathBuf,
    /// Source IDs, or notes by their file, sidecar or path. Only a whole name fits.
    references: Vec<String>,
    /// Words that a row must all have.
    query: Option<String>,
    limit: i64,
    offset: i64,
}

/// A bounded part of the registry as JSON text, or why there is none.
pub fn view(asked: &View) -> Result<String, String> {
    let file = path(&asked.document);
    let name = file.file_name().unwrap_or_default().to_string_lossy();
    let bytes = fs::read(&file).map_err(|error| format!("registry: {name} could not be read ({error})"))?;
    let registry = Registry::parse(&bytes)?;
    registry.check_counts()?;

    let references: Vec<Reference> = asked.references.iter().map(|reference| Reference::new(reference)).collect();
    let words = lowercased(asked.query.as_deref().unwrap_or_default());
    let words: Vec<&str> = words.split_whitespace().collect();
    let selecting = !references.is_empty() || !words.is_empty();
    let matches: Vec<&Map<String, Value>> = registry
        .rows
        .iter()
        .filter(|row| selecting && (references.is_empty() || references.iter().any(|one| one.fits(row))) && has(row, &words))
        .collect();

    let from = usize::try_from(asked.offset.max(0)).unwrap_or(usize::MAX).min(matches.len());
    let to = matches.len().min(from + asked.limit.clamp(1, 20) as usize);
    let shown: Vec<Value> = matches[from..to].iter().map(|row| shown(row)).collect();
    let mut answer = json!({
        "registry": name, "source_count": registry.rows.len(), "counts": registry.counts,
        "next_source_id": format!("S{}", registry.max_number + 1), "selection_requested": selecting,
        "matched": matches.len(), "offset": from, "sources": shown,
        "projection": "Selected fields only. Preserve unshown fields when editing; do not replace a full registry row with this projection.",
    });
    if to < matches.len() {
        answer["next_offset"] = json!(to);
    }
    if let Some(Value::String(period)) = registry.root.get("period_end") {
        let cut = first(period, 200);
        answer["period_end"] = json!(cut.unwrap_or(period));
        if cut.is_some() {
            answer["period_end_truncated"] = json!(true);
        }
    }
    Ok(sorted(&answer))
}

fn shown(row: &Map<String, Value>) -> Value {
    let mut out = Map::new();
    let mut cut = Vec::new();
    for key in SHOWN {
        let Some(value) = row.get(key) else { continue };
        let short = match value {
            Value::String(text) => first(text, 1200).map(|start| json!(start)),
            Value::Array(list) if list.len() > 20 => Some(json!(list[..20])),
            _ => None,
        };
        if short.is_some() {
            cut.push(key);
        }
        out.insert(key.into(), short.unwrap_or_else(|| value.clone()));
    }
    if !cut.is_empty() {
        out.insert("truncated_fields".into(), json!(cut));
    }
    Value::Object(out)
}

struct Reference<'a> {
    whole: Cow<'a, str>,
    name: Cow<'a, str>,
    /// The name of the sidecar of a note file with this name.
    sidecar: String,
}

impl Reference<'_> {
    fn new(reference: &str) -> Reference<'_> {
        let name = nfc(last_component(reference));
        let sidecar = format!("{}.meta.json", stem(&name));
        Reference { whole: nfc(reference), name, sidecar }
    }

    fn fits(&self, row: &Map<String, Value>) -> bool {
        let field = |key: &str| row.get(key).and_then(Value::as_str);
        if field("source_id") == Some(&*self.whole) {
            return true;
        }
        let path = field("path").unwrap_or_default();
        let decoded = percent_decoded(path).unwrap_or_default();
        let file = nfc(last_component(&decoded));
        nfc(path) == self.whole
            || file == self.name
            || file == self.sidecar
            || field("note_file").is_some_and(|note| nfc(note) == self.name)
    }
}

/// A file's name without its extension; `note.` has none to take away.
pub(crate) fn stem(name: &str) -> &str {
    name.rsplit_once('.').filter(|(base, end)| !base.is_empty() && !end.is_empty()).map_or(name, |(base, _)| base)
}

fn last_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() && !path.is_empty() {
        return "/";
    }
    trimmed.rsplit('/').next().unwrap_or_default()
}

pub(crate) fn percent_decoded(text: &str) -> Option<String> {
    let mut parts = text.split('%');
    let mut bytes = parts.next()?.as_bytes().to_vec();
    for part in parts {
        let code = part.get(..2).filter(|code| code.bytes().all(|digit| digit.is_ascii_hexdigit()))?;
        bytes.push(u8::from_str_radix(code, 16).ok()?);
        bytes.extend(&part.as_bytes()[2..]);
    }
    String::from_utf8(bytes).ok()
}

/// Letter by letter, as Swift does: `str::to_lowercase` writes a Greek word's last sigma differently.
fn lowercased(text: &str) -> String {
    nfc(&text.chars().flat_map(char::to_lowercase).collect::<String>()).into_owned()
}

fn has(row: &Map<String, Value>, words: &[&str]) -> bool {
    if words.is_empty() {
        return true;
    }
    let fields = ["source_id", "path", "note_file", "status", "reason"];
    let text = lowercased(&fields.iter().filter_map(|key| row.get(*key)?.as_str()).collect::<Vec<_>>().join("\n"));
    words.iter().all(|word| holds(&text, word))
}

/// Whether `word` stands in `text` as whole characters: `👩` is no part of `👨‍👩‍👧`.
fn holds(text: &str, word: &str) -> bool {
    let is_edge = |at: usize| GraphemeCursor::new(at, text.len(), true).is_boundary(text, 0).unwrap_or(false);
    let mut from = 0;
    while let Some(found) = text[from..].find(word) {
        let start = from + found;
        if is_edge(start) && is_edge(start + word.len()) {
            return true;
        }
        from = start + word.chars().next().map_or(1, char::len_utf8);
    }
    false
}
