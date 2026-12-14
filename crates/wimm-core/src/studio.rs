//! Versioned in-process ABI. Studio checks the exchange lease and private mode
//! before calling and before publishing the response. No user defaults subprocess.
use crate::{library::StudioLibrary, recall, recall::SearchSnapshot as Snapshot, Store};
use chrono::{DateTime, Local};
use serde::Deserialize;
use serde_json::json;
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

#[no_mangle]
unsafe extern "C" fn wimm_studio_search_v1(
    snapshot: *const Snapshot,
    request: *const c_char,
) -> *mut c_char {
    catch_unwind(|| {
        let notes = snapshot.as_ref()?;
        if request.is_null() {
            return None;
        }
        let q: Request = serde_json::from_slice(CStr::from_ptr(request).to_bytes()).ok()?;
        if q.limit > 50 || q.query.trim().is_empty() {
            return None;
        }
        let window = recall::Window {
            since: match q.since {
                Some(ms) => Some(date(ms)?),
                None => None,
            },
            until: Some(date(q.until)?),
            updated_since: None,
        };
        let page = notes.search(&q.query, &window, q.offset, q.limit);
        let items: Vec<_> = page
            .items
            .iter()
            .map(|hit| {
                let n = &hit.note;
                json!({"id":n.id, "date":n.date.timestamp_millis(), "kind":n.kind.as_str(),
                   "speech":n.speech, "preview":hit.snippet.chars().take(240).collect::<String>()})
            })
            .collect();
        let data = serde_json::to_vec(&json!({"items":items, "total":page.total})).ok()?;
        Some(CString::new(data).ok()?.into_raw())
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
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
}
