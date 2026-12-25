//! Named files in one compressed blob: the secretary's workspace on its way between the Mac and the iPhone. The same
//! files always give the same bytes, so the hash of a blob tells whether anything changed.
//!
//! `WSA1`, four bytes with the length of the list, the list as JSON, the files one after another; all of it deflated.
use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::archive::{deflated, inflated};

const MAGIC: &[u8] = b"WSA1";
/// More than any workspace holds.
const MOST: usize = 512_000_000;
const DAMAGED: &str = "Secretary workspace archive is damaged.";

/// By name, with `/` between folders.
pub(crate) type Files = BTreeMap<String, Vec<u8>>;

pub(crate) fn pack(files: &Files) -> Result<Vec<u8>, String> {
    files.keys().try_for_each(|path| check(path))?;
    let entry = |(path, bytes): (&String, &Vec<u8>)| format!("{{\"path\":{},\"size\":{}}}", json!(path).to_string().replace('/', "\\/"), bytes.len());
    let list = format!("[{}]", files.iter().map(entry).collect::<Vec<_>>().join(","));
    let size = u32::try_from(list.len()).map_err(|error| error.to_string())?;
    let mut raw = Vec::with_capacity(8 + list.len() + files.values().map(Vec::len).sum::<usize>());
    for part in [MAGIC, &size.to_be_bytes(), list.as_bytes()].into_iter().chain(files.values().map(Vec::as_slice)) {
        raw.extend_from_slice(part);
    }
    deflated(&raw)
}

pub(crate) fn unpack(bytes: &[u8]) -> Result<Files, String> {
    let raw = inflated(bytes, MOST);
    let rest = raw.as_deref().and_then(|raw| raw.strip_prefix(MAGIC)).and_then(|rest| rest.split_first_chunk::<4>());
    let (size, rest) = rest.ok_or("Not a secretary workspace archive.")?;
    let parts = rest.split_at_checked(u32::from_be_bytes(*size) as usize);
    let parts = parts.and_then(|(list, bodies)| Some((serde_json::from_slice::<Vec<Value>>(list).ok()?, bodies)));
    let (list, mut bodies) = parts.filter(|(list, _)| list.iter().all(Value::is_object)).ok_or("Secretary workspace archive has no file list.")?;
    let mut files = Files::new();
    for entry in list {
        let size = entry["size"].as_u64().and_then(|size| usize::try_from(size).ok());
        let (path, (body, rest)) = entry["path"].as_str().zip(size.and_then(|size| bodies.split_at_checked(size))).ok_or(DAMAGED)?;
        if files.contains_key(path) {
            return Err(DAMAGED.into());
        }
        check(path)?;
        files.insert(path.into(), body.to_vec());
        bodies = rest;
    }
    if bodies.is_empty() { Ok(files) } else { Err(DAMAGED.into()) }
}

/// Plain relative names only: an archive never names a place outside its folder.
fn check(path: &str) -> Result<(), String> {
    let is_plain = |part: &str| !["", ".", ".."].contains(&part) && !part.contains(['\\', '\0']);
    let is_fine = path.len() <= 300 && path.split('/').all(is_plain);
    if is_fine { Ok(()) } else { Err("Secretary workspace archive names an invalid path.".into()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw(list: &str, bodies: &str) -> Vec<u8> {
        let size = (list.len() as u32).to_be_bytes();
        deflated(&[MAGIC, &size, list.as_bytes(), bodies.as_bytes()].concat()).unwrap()
    }

    #[test]
    fn files_come_back_and_nothing_else_opens() {
        let files: Files = [("a/b.md", "текст".as_bytes().to_vec()), ("empty", Vec::new()), ("z", vec![7; 300_000])].map(|(name, bytes)| (name.into(), bytes)).into();
        let packed = pack(&files).unwrap();
        assert_eq!(unpack(&packed).unwrap(), files);
        assert!(unpack(&pack(&Files::new()).unwrap()).unwrap().is_empty());
        assert_eq!(unpack(&raw(r#"[{"path":"a","size":1},{"path":"b","size":2}]"#, "123")).unwrap()["b"], b"23");

        for (bytes, reason) in [
            (Vec::new(), "Not a"), (b"not an archive".to_vec(), "Not a"), (packed[..packed.len() / 2].to_vec(), "Not a"), (deflated(b"WSA2\0\0\0\x02[]").unwrap(), "Not a"),
            (raw("{}", ""), "no file list"), (raw("[1]", ""), "no file list"), (deflated(b"WSA1\0\0\0\x09[]").unwrap(), "no file list"),
            (raw(r#"[{"path":"a","size":1}]"#, "12"), "damaged"), (raw(r#"[{"path":"a","size":3}]"#, "12"), "damaged"), (raw(r#"[{"path":"a","size":-1}]"#, ""), "damaged"),
            (raw(r#"[{"path":"a","size":1},{"path":"a","size":1}]"#, "12"), "damaged"), (raw(r#"[{"size":1}]"#, "1"), "damaged"),
        ] {
            assert!(unpack(&bytes).unwrap_err().contains(reason), "{reason}");
        }
        let long = "a".repeat(301);
        for path in ["", "/a", "a//b", "a/", "../a", "a/./b", "a\\b", "a\0b", &long] {
            assert!(pack(&[(path.to_string(), Vec::new())].into()).unwrap_err().contains("invalid path"), "{path}");
            assert!(unpack(&raw(&json!([{"path":path, "size":0}]).to_string(), "")).unwrap_err().contains("invalid path"), "{path}");
        }
        assert!(inflated(&packed, 1000).is_none());
    }
}
