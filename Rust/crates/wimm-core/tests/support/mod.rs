//! What the comparisons with recorded Swift answers share.
#![allow(dead_code)]
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

/// Compares each outcome's two sides. What differs on purpose is in the file `known`: why, and Rust's value of each field.
pub fn check(known: &str, outcomes: impl IntoIterator<Item = (String, Value, Value)>) {
    let mut expected: BTreeMap<String, Value> = BTreeMap::new();
    for row in file(known).as_array().unwrap() {
        for (place, value) in row["rust"].as_object().unwrap() {
            assert!(expected.insert(place.clone(), value.clone()).is_none(), "{place} twice");
        }
    }
    let mut found = Vec::new();
    for (place, ours, swift) in outcomes {
        differences(&place, &ours, &swift, &mut found);
    }
    let mut lines = Vec::new();
    for (place, ours, swift) in found {
        if expected.remove(&place).as_ref() != Some(&ours) {
            lines.push(format!("{}\n    rust  {}\n    swift {}", place, short(&ours), short(&swift)));
        }
    }
    assert!(lines.is_empty(), "{} differences\n{}", lines.len(), lines.join("\n"));
    assert!(expected.is_empty(), "no such place, or the same as in Swift: {:?}", expected.keys());
}

/// Every file under `root` that `is_kept`, by its path.
pub fn files(root: &Path, is_kept: impl Fn(&str) -> bool) -> BTreeMap<String, Vec<u8>> {
    let (mut files, mut folders) = (BTreeMap::new(), vec![root.to_path_buf()]);
    while let Some(folder) = folders.pop() {
        for entry in fs::read_dir(folder).unwrap() {
            let path = entry.unwrap().path();
            let name = path.strip_prefix(root).unwrap().to_str().unwrap().to_string();
            if path.is_dir() {
                folders.push(path);
            } else if is_kept(&name) {
                files.insert(name, fs::read(&path).unwrap());
            }
        }
    }
    files
}

fn short(value: &Value) -> String {
    let text = value.to_string();
    if text.chars().count() > 700 { format!("{}…", text.chars().take(700).collect::<String>()) } else { text }
}

/// Where the two differ, down to the field; of two long texts the first place.
fn differences(place: &str, ours: &Value, swift: &Value, found: &mut Vec<(String, Value, Value)>) {
    if ours == swift {
        return;
    }
    let none = Value::Null;
    match (ours, swift) {
        (Value::Object(a), Value::Object(b)) => {
            let names: std::collections::BTreeSet<&String> = a.keys().chain(b.keys()).collect();
            for name in names {
                differences(&format!("{place} / {name}"), a.get(name).unwrap_or(&none), b.get(name).unwrap_or(&none), found);
            }
        }
        (Value::String(a), Value::String(b)) if a.len() + b.len() > 600 => {
            let same = a.chars().zip(b.chars()).take_while(|(a, b)| a == b).count();
            let from = |text: &str| json!(text.chars().skip(same.saturating_sub(40)).take(160).collect::<String>());
            found.push((place.into(), from(a), from(b)));
        }
        _ => found.push((place.into(), ours.clone(), swift.clone())),
    }
}

pub fn side_by_side<'a, T: Sync, R: Send>(items: &'a [T], made: impl Fn(&'a T) -> R + Sync) -> Vec<R> {
    std::thread::scope(|scope| {
        let parts: Vec<_> = items.chunks(items.len().div_ceil(4)).map(|part| scope.spawn(|| part.iter().map(&made).collect::<Vec<_>>())).collect();
        parts.into_iter().flat_map(|part| part.join().unwrap()).collect()
    })
}

/// `d` a digit, `h` and `H` a hexadecimal one; every other letter stands for itself.
pub fn replaced(text: &str, pattern: &str, mask: &str) -> String {
    let fits = |at: usize| {
        let Some(part) = text.as_bytes().get(at..at + pattern.len()) else { return false };
        part.iter().zip(pattern.bytes()).all(|(byte, sign)| match sign {
            b'd' => byte.is_ascii_digit(),
            b'h' => byte.is_ascii_digit() || (b'a'..=b'f').contains(byte),
            b'H' => byte.is_ascii_digit() || (b'A'..=b'F').contains(byte),
            sign => *byte == sign,
        })
    };
    let (mut out, mut done) = (String::new(), 0);
    let mut at = 0;
    while at < text.len() {
        if fits(at) {
            out += &text[done..at];
            out += mask;
            at += pattern.len();
            done = at;
        } else {
            at += 1;
        }
    }
    out + &text[done..]
}

pub fn masked_in(value: Value, mask: &impl Fn(&str) -> String) -> Value {
    match value {
        Value::String(text) => json!(mask(&text)),
        Value::Array(items) => items.into_iter().map(|item| masked_in(item, mask)).collect(),
        Value::Object(fields) => fields.into_iter().map(|(name, value)| (mask(&name), masked_in(value, mask))).collect::<Map<_, _>>().into(),
        other => other,
    }
}

pub fn file(name: &str) -> Value {
    serde_json::from_slice(&fs::read(format!("{}/tests/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap()
}

pub fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_else(|| panic!("no text: {value}"))
}

pub fn texts(recorded: &Value, index: &Value) -> Value {
    recorded["texts"][index.as_u64().unwrap() as usize].clone()
}
