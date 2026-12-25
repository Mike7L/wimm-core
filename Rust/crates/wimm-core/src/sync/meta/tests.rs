use super::*;
use chrono::{TimeZone, Utc};
use std::io::Write;

fn library() -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    store.ensure_dirs().unwrap();
    (dir, store)
}

fn note(store: &Store, name: &str, sidecar: Option<&str>) -> PathBuf {
    let file = store.recordings_dir().join(name);
    fs::write(&file, name).unwrap();
    if let Some(text) = sidecar {
        write_atomically(&sidecar_path(&file), text.as_bytes(), None).unwrap();
    }
    file
}

/// What a new process starts with.
fn restart(store: &Store) -> IdCache {
    let mut all = cache();
    all.known.retain(|path, _| !path.starts_with(store.base_dir()));
    all.loaded.remove(store.base_dir());
    drop(all);
    IdCache::load(store)
}

fn saved(store: &Store) -> String {
    fs::read_to_string(file(store.base_dir())).unwrap()
}

/// Another id than the sidecar has: whoever answers with it has not read the sidecar.
fn mark_saved(store: &Store, from: &str, to: &str) {
    fs::write(file(store.base_dir()), saved(store).replace(&format!("\t{from}\t"), &format!("\t{to}\t"))).unwrap();
}

fn now() -> Time {
    Utc.with_ymd_and_hms(2026, 12, 25, 1, 2, 3).unwrap() + TimeDelta::microseconds(123_600)
}

#[test]
fn what_a_sidecar_says() {
    let (_dir, store) = library();
    let cases = [
        (r#"{"syncId":"s","recordingId":"r"}"#, Some(("s", true)), false),
        (r#"{"recordingId":"r"}"#, Some(("r", false)), false),
        (r#"{"syncId":42,"recordingId":"r"}"#, Some(("r", false)), false),
        (r#"{"syncId":null,"recordingId":"r"}"#, Some(("r", false)), false),
        (r#"{"syncId":{"a":[1]},"recordingId":"r"}"#, Some(("r", false)), false),
        (r#"{"syncId":"   ","recordingId":"r"}"#, None, false),
        (r#"{"syncId":" padded "}"#, Some((" padded ", true)), false),
        (r#"{"title":"no id","transcription":{"syncId":"inner","splitFrom":1}}"#, None, false),
        (r#"{"syncId":"s","splitFrom":{"note":"x"}}"#, Some(("s", true)), true),
        (r#"{"syncId":"s","sameBaseSplit":null}"#, Some(("s", true)), true),
        (r#"["not","an","object"]"#, None, false),
        ("not json", None, false),
        ("", None, false),
    ];
    for (index, (text, id, is_split)) in cases.into_iter().enumerate() {
        let file = note(&store, &format!("{index}.txt"), Some(text));
        let expected = id.map(|(id, is_explicit)| SyncId { id: id.into(), is_explicit });
        assert_eq!(sync_id(&store, &file), expected, "{text}");
        assert_eq!(id_of(&file), expected.map(|known| known.id), "{text}");
        assert_eq!(is_split_off(&file), is_split, "{text}");
    }
    let bare = note(&store, "bare.txt", None);
    assert!(sync_id(&store, &bare).is_none() && !is_split_off(&bare));
}

#[test]
fn an_answer_does_not_outlive_its_sidecar() {
    let (_dir, store) = library();
    let file = note(&store, "a.m4a", Some(r#"{"syncId":"first"}"#));
    assert_eq!(id_of(&file).as_deref(), Some("first"));
    // As long as before, by a rename and in place.
    note(&store, "a.m4a", Some(r#"{"syncId":"other"}"#));
    assert_eq!(id_of(&file).as_deref(), Some("other"));
    fs::File::options().write(true).open(sidecar_path(&file)).unwrap().write_all(br#"{"syncId":"third"}"#).unwrap();
    assert_eq!(id_of(&file).as_deref(), Some("third"));
    note(&store, "a.m4a", Some(r#"{"note":"no id"}"#));
    assert_eq!(id_of(&file), None);
    fs::remove_file(sidecar_path(&file)).unwrap();
    assert_eq!(id_of(&file), None);
}

#[test]
fn saved_answers_need_no_sidecar() {
    let (_dir, store) = library();
    let synced = note(&store, "a.m4a", Some(r#"{"recordingId":"first"}"#));
    let split = note(&store, "b.txt", Some(r#"{"syncId":"second","splitFrom":{}}"#));
    let without = note(&store, "c.txt", Some(r#"{"title":"none"}"#));
    let cache = IdCache::load(&store);
    for file in [&synced, &split, &without] {
        id_of(file);
    }
    cache.save(true).unwrap();
    let text = saved(&store);
    assert!(text.starts_with("wimm-sync-id-cache 1\n"));
    assert!(text.contains("\t2\tfirst\tRecordings/a.meta.json\n"));
    assert!(text.contains("\t3\tsecond\tRecordings/b.meta.json\n"));
    assert!(text.contains("\t0\t\tRecordings/c.meta.json\n"));
    assert!(!text.contains(store.base_dir().to_str().unwrap()), "a moved library keeps its cache");

    mark_saved(&store, "first", "saved");
    let cache = restart(&store);
    let sidecar = sidecar_path(&synced);
    assert_eq!(cache.id_of(&sidecar, Stamp::of(&sidecar)).as_deref(), Some("saved"));
    assert!(is_split_off(&split) && !is_split_off(&synced));
    assert_eq!(id_of(&without), None);
    // The file does not say whose id it is: this reads the sidecar.
    assert_eq!(sync_id(&store, &synced), Some(SyncId { id: "first".into(), is_explicit: false }));
}

#[test]
fn a_changed_sidecar_and_a_damaged_file_are_read_again() {
    let (_dir, store) = library();
    let file_a = note(&store, "a.m4a", Some(r#"{"syncId":"first"}"#));
    id_of(&file_a);
    IdCache::load(&store).save(true).unwrap();
    let good = saved(&store).replace("first", "saved");
    let line = good.lines().nth(1).unwrap();
    for text in [
        format!("wimm-sync-id-cache 0\n{line}\n"),
        format!("{HEADER}\nnot\ta\tline\n\0\u{1}\n{}\n", line.replacen('\t', "x\t", 1)),
        String::new(),
    ] {
        fs::write(file(store.base_dir()), text).unwrap();
        restart(&store);
        assert_eq!(id_of(&file_a).as_deref(), Some("first"));
    }
    fs::write(file(store.base_dir()), &good).unwrap();
    restart(&store);
    assert_eq!(id_of(&file_a).as_deref(), Some("saved"));
    restart(&store);
    fs::File::options().write(true).open(sidecar_path(&file_a)).unwrap().write_all(br#"{"syncId":"other"}"#).unwrap();
    assert_eq!(id_of(&file_a).as_deref(), Some("other"));
}

#[test]
fn what_this_process_read_is_newer_than_the_file() {
    let (_dir, store) = library();
    let file_a = note(&store, "a.m4a", Some(r#"{"syncId":"first"}"#));
    id_of(&file_a);
    IdCache::load(&store).save(true).unwrap();
    mark_saved(&store, "first", "saved");
    cache().known.retain(|path, _| !path.starts_with(store.base_dir()));
    cache().loaded.remove(store.base_dir());
    assert_eq!(id_of(&file_a).as_deref(), Some("first"));
    IdCache::load(&store);
    assert_eq!(id_of(&file_a).as_deref(), Some("first"));
}

#[test]
fn only_news_are_written_and_only_a_complete_pass_drops() {
    let (_dir, store) = library();
    let kept = note(&store, "a.m4a", Some(r#"{"syncId":"kept"}"#));
    let gone = note(&store, "b.m4a", Some(r#"{"syncId":"gone"}"#));
    let odd = note(&store, "c\td.m4a", Some(r#"{"syncId":"odd"}"#));
    for file in [&kept, &gone, &odd] {
        id_of(file);
    }
    IdCache::load(&store).save(true).unwrap();
    assert!(!saved(&store).contains("odd"));

    let cache = restart(&store);
    let place = file(store.base_dir());
    let text = saved(&store);
    fs::remove_file(&place).unwrap();
    id_of(&kept);
    cache.save(false).unwrap();
    assert!(!place.exists(), "nothing new, nothing written");
    fs::write(&place, text).unwrap();

    let added = note(&store, "e.m4a", Some(r#"{"syncId":"added"}"#));
    id_of(&added);
    cache.save(false).unwrap();
    assert!(["\tgone\t", "\tkept\t", "\tadded\t"].iter().all(|id| saved(&store).contains(id)));
    cache.save(true).unwrap();
    assert!(!saved(&store).contains("\tgone\t"));
    assert!(["\tkept\t", "\tadded\t"].iter().all(|id| saved(&store).contains(id)));
}

#[test]
fn a_cache_that_cannot_be_written_is_tried_again() {
    let (_dir, store) = library();
    id_of(&note(&store, "a.m4a", Some(r#"{"syncId":"first"}"#)));
    let cache = IdCache::load(&store);
    let folder = store.base_dir().join("sync");
    fs::write(&folder, "in the way").unwrap();
    assert!(cache.save(true).unwrap_err().starts_with("[CloudSync] "));
    fs::remove_file(&folder).unwrap();
    cache.save(true).unwrap();
    assert!(saved(&store).contains("\tfirst\t"));
}

#[test]
fn an_id_is_given_once() {
    let (_dir, store) = library();
    let new = note(&store, "a.m4a", None);
    let id = assign(&store, &new, now()).unwrap();
    let meta = sidecar::read(&sidecar_path(&new)).unwrap();
    assert_eq!((&meta["syncId"], &meta["recordingId"]), (&json!(id), &json!(id)));
    assert_eq!(meta["syncUpdatedAt"], "2026-12-25T01:02:03.124Z");
    assert_eq!(id, id.to_uppercase());
    let stamp = Stamp::of(&sidecar_path(&new));
    assert_eq!(assign(&store, &new, now() + TimeDelta::hours(1)).unwrap(), id);
    assert_eq!(Stamp::of(&sidecar_path(&new)), stamp, "nothing is written twice");

    // Its own id becomes the one in iCloud.
    let made = note(&store, "b.m4a", Some(r#"{"recordingId":"r","title":"t"}"#));
    assert_eq!(assign(&store, &made, now()).unwrap(), "r");
    let meta = sidecar::read(&sidecar_path(&made)).unwrap();
    assert_eq!((&meta["syncId"], &meta["recordingId"], &meta["title"]), (&json!("r"), &json!("r"), &json!("t")));
    assert!(sync_id(&store, &made).unwrap().is_explicit);

    // A blank one is replaced: the next question must not give the note yet another id.
    let blank = note(&store, "d.m4a", Some(r#"{"syncId":"  ","recordingId":"r"}"#));
    let id = assign(&store, &blank, now()).unwrap();
    assert_eq!((id_of(&blank), assign(&store, &blank, now()).unwrap()), (Some(id.clone()), id));

    let damaged = note(&store, "c.m4a", Some("damaged"));
    assert_eq!(assign(&store, &damaged, now()), Err(Refusal::Unreadable));
    assert_eq!(assign(&store, &store.recordings_dir().join("gone.m4a"), now()), Err(Refusal::Missing));
}

#[test]
fn an_id_from_icloud_is_set() {
    let (_dir, store) = library();
    let file = note(&store, "a.m4a", Some(r#"{"syncId":"old","recordingId":"mine"}"#));
    set(&file, "new", now()).unwrap();
    assert_eq!(sync_id(&store, &file).unwrap().id, "new");
    assert_eq!(sidecar::read(&sidecar_path(&file)).unwrap()["recordingId"], "mine");
    let stamp = Stamp::of(&sidecar_path(&file));
    set(&file, "new", now()).unwrap();
    assert_eq!(Stamp::of(&sidecar_path(&file)), stamp);
    // Only what Swift takes for a UUID is a note's id too.
    for (id, is_note_id) in [("plain", false), ("7b14dcf0-2345-6789-abcd-ef0123456789", true), ("7b14dcf023456789abcdef0123456789", false)] {
        let file = note(&store, &format!("{id}.txt"), None);
        set(&file, id, now()).unwrap();
        assert_eq!(sidecar::read(&sidecar_path(&file)).unwrap().contains_key("recordingId"), is_note_id, "{id}");
    }
}

#[test]
fn every_note_is_found_by_its_id() {
    let (_dir, store) = library();
    let audio = note(&store, "a.m4a", Some(r#"{"syncId":"one"}"#));
    note(&store, "a.heic", None);
    note(&store, "b.txt", Some(r#"{"syncId":"one"}"#));
    let picture = note(&store, "c.png", Some(r#"{"recordingId":"two"}"#));
    note(&store, "d_micro.m4a", Some(r#"{"syncId":"copy"}"#));
    note(&store, "e.txt", None);
    fs::write(store.recordings_dir().join("f.meta.json"), r#"{"syncId":"no file"}"#).unwrap();
    assert_eq!(ids_on_disk(&store), HashMap::from([("one".into(), audio), ("two".into(), picture)]));
    assert!(ids_on_disk(&Store::at(store.base_dir().join("none"))).is_empty());
}

/// Its screenshot, or no file at all, would make a note that is here look new.
#[test]
fn a_note_that_the_finder_hides_is_found_too() {
    let (_dir, store) = library();
    let audio = note(&store, "a.m4a", Some(r#"{"syncId":"one"}"#));
    note(&store, "a.heic", None);
    let text = note(&store, "b.txt", Some(r#"{"syncId":"two"}"#));
    for file in [&audio, &text] {
        let hidden = std::ffi::CString::new(file.to_str().unwrap()).unwrap();
        // SAFETY: a path that ends in a zero.
        assert_eq!(unsafe { libc::chflags(hidden.as_ptr(), libc::UF_HIDDEN) }, 0);
    }
    assert_eq!(ids_on_disk(&store), HashMap::from([("one".into(), audio), ("two".into(), text)]));
}

#[test]
fn stored_paths() {
    let (_dir, store) = library();
    let base = store.base_dir();
    let at = |path: &str| resolve_stored_path(&store, path);
    assert_eq!(at("Recordings/a b.m4a"), base.join("Recordings/a b.m4a"));
    assert_eq!(at("/x/y.m4a"), Path::new("/x/y.m4a"));
    assert_eq!(at("file:///a%20b/%D0%B9%3F.m4a"), Path::new("/a b/й?.m4a"));
    assert_eq!(at("file:///a b/й.m4a"), Path::new("/a b/й.m4a"));
    assert_eq!(at("file://localhost/a/b"), Path::new("/a/b"));
    assert_eq!(at("file:///a%zz/b"), Path::new("/a%zz/b"));

    let old = "Recordings/recording_2026-07-22T22:19:11Z_2.m4a";
    assert_eq!(at(old), base.join(old), "neither is there");
    let renamed = note(&store, "recording_2026-07-22T22-19-11Z_2.m4a", None);
    assert_eq!(at(old), renamed);
    for other in ["recording_2026-07-22T22:19:11Zx.m4a", "recording_2026-07-22T22:19.m4a", "Recording_2026-07-22T22:19:11Z.m4a", "recording_й"] {
        note(&store, &other.replace(':', "-"), None);
        assert_eq!(at(&format!("Recordings/{other}")), base.join("Recordings").join(other));
    }
    note(&store, "recording_2026-07-22T22:19:11Z_2.m4a", None);
    assert_eq!(at(old), base.join(old), "a file that is there is meant");
}

#[test]
fn a_device_has_one_id() {
    let (_dir, store) = library();
    let ids: Vec<String> = std::thread::scope(|scope| {
        let all: Vec<_> = (0..8).map(|_| scope.spawn(|| device_id(&store))).collect();
        all.into_iter().map(|one| one.join().unwrap()).collect()
    });
    assert!(ids.iter().all(|id| *id == ids[0]) && ids[0].len() == 36);
    let folder = store.base_dir().join("sync");
    assert_eq!(fs::read_to_string(folder.join("device_id.txt")).unwrap(), ids[0]);
    assert_eq!(fs::read_dir(&folder).unwrap().count(), 1, "nothing is left over");

    fs::write(folder.join("device_id.txt"), " mine\n").unwrap();
    assert_eq!(device_id(&store), "mine");
    fs::write(folder.join("device_id.txt"), "\n").unwrap();
    let new = device_id(&store);
    assert_eq!((new.len(), device_id(&store)), (36, new));
}
