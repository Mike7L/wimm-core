//! Changes rows of the registry in its text: rows nobody touched keep their bytes and order. What
//! is written anew has the layout of Apple's `JSONSerialization`, which wrote the rest.
use std::cmp::Reverse;
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::fmt;
use std::io;
use std::ops::Range;
use std::path::Path;

use serde::de::{MapAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;
use serde_json::{json, Map, Value};

use crate::letters::without_bom;
use crate::registry::Registry;
use crate::sidecar::write_atomically;

/// New rows by `source_id`.
pub(crate) type Updates = BTreeMap<String, Map<String, Value>>;

/// Who changed the rows, for the registry's history.
pub(crate) struct Author<'a> {
    pub(crate) run: &'a str,
    pub(crate) day: &'a str,
    pub(crate) method: &'a str,
}

/// The registry's text, with the place of each member.
struct Text<'a> {
    file: &'a str,
    members: Vec<(String, &'a RawValue)>,
    edits: Vec<(Range<usize>, String)>,
    /// Members that are not there yet.
    missing: Vec<String>,
}

impl<'a> Text<'a> {
    fn of(text: &'a str) -> Result<Text<'a>, String> {
        let file = without_bom(text);
        let Members(members) = serde_json::from_str(file).map_err(|error| format!("registry: not valid JSON ({error})"))?;
        Ok(Text { file, members, edits: Vec::new(), missing: Vec::new() })
    }

    fn member(&self, key: &str) -> Result<Option<&'a RawValue>, String> {
        // Which of two equal keys counts is up to the reader.
        let mut found = self.members.iter().filter(|(name, _)| name == key).map(|(_, value)| *value);
        let first = found.next();
        found.next().map_or(Ok(first), |_| Err(format!("registry: {key} stands there twice")))
    }

    fn sources(&self) -> Result<&'a RawValue, String> {
        self.member("sources")?.ok_or_else(|| "registry: no sources array".into())
    }

    fn span(&self, value: &RawValue) -> Range<usize> {
        let start = value.get().as_ptr() as usize - self.file.as_ptr() as usize;
        start..start + value.get().len()
    }

    fn set(&mut self, key: &str, value: &Value) -> Result<(), String> {
        match self.member(key)? {
            Some(raw) => self.edits.push((self.span(raw), pretty(value, 2))),
            None => self.missing.push(format!("\"{key}\": {}", pretty(value, 2))),
        }
        Ok(())
    }

    /// More elements at the end of an array.
    fn extend(&mut self, array: &RawValue, items: &[String]) {
        let kept = array.get().strip_suffix(']').unwrap_or_default().trim_end_matches(SPACES);
        let comma = if kept.trim_end_matches(SPACES).ends_with('[') { "" } else { "," };
        self.edits.push((self.span(array), format!("{kept}{comma}\n    {}\n  ]", items.join(",\n    "))));
    }

    fn finish(mut self) -> Result<String, String> {
        if !self.missing.is_empty() {
            let end = self.file.rfind('}').ok_or("Registry JSON has no closing brace.")?;
            self.edits.push((end..end, format!(",\n  {}\n", self.missing.join(",\n  "))));
        }
        let mut next = self.file.to_string();
        self.edits.sort_by_key(|(at, _)| Reverse(at.start));
        for (at, new) in self.edits {
            next.replace_range(at, &new);
        }
        Registry::parse(next.as_bytes())?.check_counts()?;
        Ok(next)
    }
}

const SPACES: [char; 4] = [' ', '\t', '\r', '\n'];

/// The registry's text with `updates` in place of their rows, new counts and one more entry in
/// `batches`. `registry` is `text` parsed. Without updates the text stays as it is.
pub(crate) fn patched(text: &str, registry: &Registry, updates: &Updates, author: &Author) -> Result<String, String> {
    if updates.is_empty() {
        return Ok(text.to_string());
    }
    let mut next = Text::of(text)?;
    let sources: Vec<&RawValue> =
        serde_json::from_str(next.sources()?.get()).map_err(|error| format!("registry: sources is not an array ({error})"))?;

    let mut revised = Vec::new();
    let mut counts: BTreeMap<&str, i64> = BTreeMap::new();
    for (raw, before) in sources.iter().zip(&registry.rows) {
        let after = before["source_id"].as_str().and_then(|id| updates.get(id));
        *counts.entry(after.unwrap_or(before)["status"].as_str().unwrap_or_default()).or_default() += 1;
        let Some(after) = after else { continue };
        let at = next.span(raw);
        let row = pretty(&Value::Object(after.clone()), indentation(next.file, at.start));
        next.edits.push((at, row));
        let field = |row: &Map<String, Value>, key: &str| row.get(key).cloned().unwrap_or_default();
        revised.push(json!({
            "source_id":before["source_id"],
            "previous_status":field(before, "status"), "status":field(after, "status"),
            "previous_reason":field(before, "reason"), "reason":field(after, "reason"),
            "previous_sha256":field(before, "sha256"), "sha256":field(after, "sha256"),
            "previous_removed_from_wimm":field(before, "removed_from_wimm"), "removed_from_wimm":field(after, "removed_from_wimm"),
        }));
    }
    let batch = json!({
        "kind":"host_review", "run_id":author.run, "date":author.day, "method":author.method,
        "count":revised.len(), "revised_sources":revised, "last_scan_changed":false,
    });
    match next.member("batches")? {
        Some(raw) => {
            registry.check_batches()?;
            next.extend(raw, &[pretty(&batch, 4)]);
        }
        None => next.set("batches", &json!([batch]))?,
    }
    next.set("counts", &json!(counts))?;
    next.set("source_count", &json!(registry.rows.len()))?;
    next.set("updated_on", &json!(author.day))?;
    next.finish()
}

/// The registry's text with new rows at its end. `registry` is `text` parsed.
pub(crate) fn with_rows(text: &str, registry: &Registry, rows: &[Map<String, Value>]) -> Result<String, String> {
    if rows.is_empty() {
        return Ok(text.to_string());
    }
    let mut counts: BTreeMap<&str, i64> = BTreeMap::new();
    for row in registry.rows.iter().chain(rows) {
        *counts.entry(row.get("status").and_then(Value::as_str).unwrap_or_default()).or_default() += 1;
    }
    let mut next = Text::of(text)?;
    let rows: Vec<String> = rows.iter().map(|row| pretty(&Value::Object(row.clone()), 4)).collect();
    next.extend(next.sources()?, &rows);
    next.set("counts", &json!(counts))?;
    next.set("source_count", &json!(registry.rows.len() + rows.len()))?;
    next.finish()
}

/// The members of an object in their order, with the text of each value.
struct Members<'a>(Vec<(String, &'a RawValue)>);

impl<'de> Deserialize<'de> for Members<'de> {
    fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Self, D::Error> {
        struct InOrder;
        impl<'de> Visitor<'de> for InOrder {
            type Value = Members<'de>;

            fn expecting(&self, out: &mut fmt::Formatter) -> fmt::Result {
                out.write_str("an object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Members<'de>, A::Error> {
                let mut members = Vec::new();
                while let Some(member) = map.next_entry()? {
                    members.push(member);
                }
                Ok(Members(members))
            }
        }
        from.deserialize_map(InOrder)
    }
}

/// The spaces that the line of `at` begins with.
fn indentation(text: &str, at: usize) -> usize {
    let line = text[..at].rsplit('\n').next().unwrap_or_default();
    line.len() - line.trim_start_matches(' ').len()
}

/// `value` as `JSONSerialization` lays it out, with `indent` more spaces on every line but the
/// first. Three things stay unlike it: a number is written as short as it can be (`0.1`, not
/// `0.10000000000000001`), `1.0` keeps its point, and keys stand in the order of their bytes, which
/// for the registry's own names is the same order. A number of more digits than an `f64` or a
/// 64-bit integer holds would lose them; nothing writes such a number into the registry.
pub(crate) fn pretty(value: &Value, indent: usize) -> String {
    // No text holds a line's end: it is written as an escape.
    laid_out(value, 0).replace('\n', &format!("\n{:indent$}", ""))
}

fn laid_out(value: &Value, indent: usize) -> String {
    let inner = indent + 2;
    let wrapped = |open: char, items: Vec<String>, close: char| {
        let items = if items.is_empty() { String::new() } else { format!("{:inner$}{}", "", items.join(&format!(",\n{:inner$}", ""))) };
        format!("{open}\n{items}\n{:indent$}{close}", "")
    };
    match value {
        Value::Object(map) => {
            let mut fields: Vec<_> = map.iter().collect();
            fields.sort_by_key(|(key, _)| *key);
            let field = |(key, value): (&String, &Value)| format!("{} : {}", json!(key), laid_out(value, inner));
            wrapped('{', fields.into_iter().map(field).collect(), '}')
        }
        Value::Array(items) => wrapped('[', items.iter().map(|item| laid_out(item, inner)).collect(), ']'),
        other => other.to_string(),
    }
}

/// The registry as it was before a run, beside the run's other files.
pub(crate) fn snapshot(registry: &[u8], run: &Path) -> io::Result<()> {
    write_atomically(&run.join("registry-before-agent.json.lzfse"), &compressed(registry)?, None)
}

#[link(name = "compression")]
extern "C" {
    fn compression_encode_buffer(to: *mut u8, room: usize, from: *const u8, size: usize, scratch: *mut c_void, algorithm: u32) -> usize;
}

fn compressed(bytes: &[u8]) -> io::Result<Vec<u8>> {
    const LZFSE: u32 = 0x801;
    let mut out = vec![0; bytes.len() + 4096];
    // SAFETY: both buffers are as long as said, and without a scratch buffer the function makes its own.
    let size = unsafe { compression_encode_buffer(out.as_mut_ptr(), out.len(), bytes.as_ptr(), bytes.len(), std::ptr::null_mut(), LZFSE) };
    if size == 0 {
        return Err(io::Error::other("the registry could not be compressed"));
    }
    out.truncate(size);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[link(name = "compression")]
    extern "C" {
        fn compression_decode_buffer(to: *mut u8, room: usize, from: *const u8, size: usize, scratch: *mut c_void, algorithm: u32) -> usize;
    }

    #[test]
    fn a_snapshot_opens_again() {
        let noise: Vec<u8> = (0..100_000u64).map(|n| (n.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8).collect();
        for bytes in ["{}".as_bytes(), "строка\n".repeat(20_000).as_bytes(), &noise] {
            let packed = compressed(bytes).unwrap();
            let mut out = vec![0; bytes.len() + 1];
            // SAFETY: both buffers are as long as said.
            let size = unsafe { compression_decode_buffer(out.as_mut_ptr(), out.len(), packed.as_ptr(), packed.len(), std::ptr::null_mut(), 0x801) };
            assert_eq!(&out[..size], bytes);
        }
    }
}
