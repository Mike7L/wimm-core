//! Versioned in-process ABI. Studio checks the exchange lease and private mode
//! before calling and before publishing the response. No user defaults subprocess.
use crate::{library::StudioLibrary, recall, recall::SearchSnapshot as Snapshot, Store};
use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::panic::catch_unwind;
use std::path::Path;
use std::ptr;

#[derive(Deserialize)]
struct Request {
    query: String,
    since: Option<i64>,
    until: i64,
    offset: usize,
    limit: usize,
}

fn date(ms: i64) -> Option<DateTime<Local>> {
    DateTime::from_timestamp_millis(ms).map(|d| d.with_timezone(&Local))
}

// The Studio actor exclusively owns a cache for one absolute root. Snapshots
// are independent handles and stay valid across refreshes and cache eviction.
#[no_mangle]
unsafe extern "C" fn wimm_studio_cache_v1(base: *const c_char) -> *mut StudioLibrary {
    catch_unwind(|| {
        if base.is_null() {
            return None;
        }
        let root = Path::new(CStr::from_ptr(base).to_str().ok()?);
        if !root.is_absolute() {
            return None;
        }
        Some(Box::into_raw(Box::new(StudioLibrary::new(Store::at(root)))))
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
unsafe extern "C" fn wimm_studio_snapshot_v1(
    cache: *mut StudioLibrary,
    exclude: *const c_char,
) -> *mut Snapshot {
    catch_unwind(|| {
        if exclude.is_null() {
            return None;
        }
        let excluded = CStr::from_ptr(exclude).to_str().ok()?;
        let snapshot = cache.as_mut()?.snapshot(excluded).ok()?;
        Some(Box::into_raw(Box::new(snapshot)))
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
unsafe extern "C" fn wimm_studio_release_v1(cache: *mut StudioLibrary) {
    if !cache.is_null() {
        drop(Box::from_raw(cache));
    }
}

// A null pointer signals an invalid request or failure. A successful lookup
// that found no unique prior note returns the JSON value null.
unsafe fn respond<T: serde::de::DeserializeOwned>(
    snapshot: *const Snapshot,
    request: *const c_char,
    run: impl FnOnce(&Snapshot, T) -> Option<Value> + std::panic::UnwindSafe,
) -> *mut c_char {
    catch_unwind(|| {
        let notes = snapshot.as_ref()?;
        if request.is_null() {
            return None;
        }
        let q = serde_json::from_slice(CStr::from_ptr(request).to_bytes()).ok()?;
        let data = serde_json::to_vec(&run(notes, q)?).ok()?;
        Some(CString::new(data).ok()?.into_raw())
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

fn listing(n: &crate::Note, text: &str) -> Value {
    json!({"id":n.id, "date":n.date.timestamp_millis(), "kind":n.kind.as_str(),
           "speech":n.speech, "preview":text.chars().take(240).collect::<String>()})
}

fn window(since: Option<i64>, until: i64) -> Option<recall::Window> {
    Some(recall::Window {
        since: match since {
            Some(ms) => Some(date(ms)?),
            None => None,
        },
        until: Some(date(until)?),
        updated_since: None,
    })
}

#[no_mangle]
unsafe extern "C" fn wimm_studio_search_v1(
    snapshot: *const Snapshot,
    request: *const c_char,
) -> *mut c_char {
    respond(snapshot, request, |notes, q: Request| {
        if q.limit > 50 {
            return None;
        }
        let window = window(q.since, q.until)?;
        let (items, total): (Vec<Value>, _) = if q.query.is_empty() {
            let page = notes.recent(&window, true, q.offset, q.limit);
            (
                page.items.iter().map(|n| listing(n, &n.text)).collect(),
                page.total,
            )
        } else {
            let page = notes.search(&q.query, &window, q.offset, q.limit);
            (
                page.items
                    .iter()
                    .map(|hit| listing(&hit.note, &hit.snippet))
                    .collect(),
                page.total,
            )
        };
        Some(json!({"items":items, "total":total}))
    })
}

#[derive(Deserialize)]
struct Read {
    id: Option<String>,
    until: i64,
}

// Return exactly one cached note. Swift renders its labeled evidence with
// the same MCP formatter used by the secretary, without a second library.
#[no_mangle]
unsafe extern "C" fn wimm_studio_read_v1(
    snapshot: *const Snapshot,
    request: *const c_char,
) -> *mut c_char {
    respond(snapshot, request, |notes, q: Read| {
        let Some(n) = notes.read(q.id.as_deref(), date(q.until)?) else {
            return Some(Value::Null);
        };
        Some(
            json!({"id":n.id, "date":n.date.timestamp_millis(), "kind":n.kind.as_str(),
            "text":n.text, "filePath":n.path.to_str()?, "duration":n.duration,
            "speech":n.speech, "device":n.device, "updated":n.updated.timestamp_millis()}),
        )
    })
}

#[derive(Deserialize)]
struct Session {
    since: i64,
    until: i64,
    bytes: usize,
}

// Keep the first whole note even if oversized. The caller budgets the
// time and ID prefixes, so this body-only upper bound cannot omit a fit.
#[no_mangle]
unsafe extern "C" fn wimm_studio_session_v1(
    snapshot: *const Snapshot,
    request: *const c_char,
) -> *mut c_char {
    respond(snapshot, request, |notes, q: Session| {
        let page = notes.recent(&window(Some(q.since), q.until)?, false, 0, 500);
        let mut bytes = 0usize;
        let mut items = Vec::new();
        for n in &page.items {
            bytes = bytes.saturating_add(n.text.trim().len());
            if !items.is_empty() && bytes > q.bytes {
                break;
            }
            items.push(json!({"id":n.id, "date":n.date.timestamp_millis(), "text":n.text}));
        }
        Some(json!({"items":items, "total":page.items.len()}))
    })
}

#[no_mangle]
unsafe extern "C" fn wimm_studio_free_v1(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

#[no_mangle]
unsafe extern "C" fn wimm_studio_close_v1(s: *mut Snapshot) {
    if !s.is_null() {
        drop(Box::from_raw(s));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn studio_excludes_source_and_virtual_mirror_entries() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        fs::write(folder.join("current.md"), "маяк").unwrap();
        fs::write(folder.join("prior.md"), "маяк").unwrap();
        crate::sidecar::mutate(&folder.join("mirror.meta.json"), |meta| {
            meta.insert("fileExtension".into(), json!("aac"));
            meta.insert("transcription".into(), json!("маяк"));
            true
        })
        .unwrap();
        let mut cache = StudioLibrary::new(store);
        let notes = cache.snapshot("current.md").unwrap();
        let hits = notes.search("маяк", &Default::default(), 0, 10);
        assert_eq!(hits.total, 1);
        assert_eq!(hits.items[0].note.file_name, "prior.md");
    }

    #[test]
    fn refresh_shares_unchanged_notes_and_preserves_old_pages() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        let file = folder.join("prior.md");
        let meta = folder.join("audio.meta.json");
        fs::write(&file, "alpha").unwrap();
        fs::write(folder.join("audio.aac"), "").unwrap();
        let transcript = |text: &str| {
            crate::sidecar::mutate(&meta, |m| {
                m.insert("transcription".into(), json!({"transcript":text}));
                true
            })
            .unwrap()
        };
        transcript("orange");
        let mut cache = StudioLibrary::new(store);
        let search = |s: &Snapshot, q: &str| s.search(q, &Default::default(), 0, 10);
        let a = cache.snapshot("").unwrap();
        let first = search(&a, "alpha");
        assert_eq!(search(&a, "orange").total, 1);
        transcript("violet");
        let b = cache.snapshot("").unwrap();
        assert!(std::sync::Arc::ptr_eq(
            &first.items[0].note,
            &search(&b, "alpha").items[0].note
        ));
        assert_eq!(search(&b, "violet").total, 1);
        assert_eq!(search(&b, "orange").total, 0);
        let stamp = fs::metadata(&file).unwrap().modified().unwrap();
        fs::write(folder.join(".new"), "bravo").unwrap();
        fs::File::options()
            .write(true)
            .open(folder.join(".new"))
            .unwrap()
            .set_modified(stamp)
            .unwrap();
        fs::rename(folder.join(".new"), &file).unwrap();
        let c = cache.snapshot("audio.aac").unwrap();
        assert_eq!(search(&c, "bravo").total, 1);
        assert_eq!(search(&c, "alpha").total, 0);
        assert_eq!(search(&c, "violet").total, 0);
        fs::remove_file(file).unwrap();
        let d = cache.snapshot("").unwrap();
        assert_eq!(search(&d, "bravo").total, 0);
        assert_eq!(search(&d, "violet").total, 1);
        drop(cache);
        assert_eq!(search(&a, "alpha").total, 1);
        assert_eq!(search(&a, "orange").total, 1);
    }

    #[test]
    fn listing_and_read_use_the_same_prior_notes() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        for (sec, suffix) in [(0, "A"), (1, "B"), (1, "C"), (2, "D")] {
            fs::write(
                folder.join(format!("Wimm_2026-01-02_00-00-0{sec}_{suffix}.md")),
                "маяк",
            )
            .unwrap();
        }
        let snapshot = StudioLibrary::new(store).snapshot("").unwrap();
        let all = snapshot.recent(&Default::default(), true, 0, 10);
        let until = all.items[0].date;
        let since = all.items[1].date;
        let w = recall::Window {
            since: Some(since),
            until: Some(until),
            ..Default::default()
        };
        let page = snapshot.recent(&w, true, 1, 1);
        assert_eq!(page.total, 2);
        assert_eq!(page.items[0].id, all.items[2].id);
        assert!(all.items[1].id < all.items[2].id);
        assert!(snapshot.read(Some(&all.items[0].id), until).is_none());
        assert_eq!(snapshot.read(None, until).unwrap().id, all.items[1].id);
        assert_eq!(
            snapshot
                .read(Some(&all.items[1].id[..12]), until)
                .unwrap()
                .text,
            "маяк"
        );
        assert!(snapshot.read(Some(""), until).is_none());
    }
}
