use super::*;
use chrono::Utc;
use std::os::unix::fs::symlink;

const A: &str = "Wimm_2026-11-11_10-00-00_AAAAAAAA";
const B: &str = "Wimm_2026-11-11_10-00-01_BBBBBBBB";
const C: &str = "Wimm_2026-11-11_10-00-02_CCCCCCCC";

/// When the invented notes were the same as their records.
fn synced(seconds: i64) -> Time {
    Time::from_timestamp(1_800_000_000 + seconds, 0).unwrap()
}

struct Library {
    _dir: tempfile::TempDir,
    store: Store,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(store.base_dir().join("sync")).unwrap();
        Library { store, _dir: dir }
    }

    fn write(&self, path: &str, text: &str, seconds: i64) -> PathBuf {
        let file = self.store.base_dir().join(path);
        fs::write(&file, text).unwrap();
        File::open(&file).unwrap().set_modified(synced(seconds).into()).unwrap();
        file
    }

    /// A note whose file and sidecar were written `seconds` after the last sync.
    fn note(&self, name: &str, id: &str, seconds: i64) -> PathBuf {
        self.write(&format!("Recordings/{}.meta.json", file_base(Path::new(name))), &json!({"syncId": id}).to_string(), seconds);
        self.write(&format!("Recordings/{name}"), name, seconds)
    }

    fn check(&self, entries: &[Entry]) -> Vec<Edit> {
        let mut scan = Scan::new(&self.store);
        entries.iter().map(|entry| scan.check(entry)).collect()
    }

    fn seed(&self, entries: &[Entry]) {
        let entries: serde_json::Map<_, _> = entries.iter().map(|entry| (entry.sync_id.clone(), json!(entry))).collect();
        fs::write(self.store.base_dir().join("sync/state.json"), json!({"entries": entries}).to_string()).unwrap();
    }

    fn queue(&self, untracked: bool, edits: bool, capturing: &[&str]) -> Vec<String> {
        let capturing = capturing.iter().map(|name| name.to_string()).collect();
        let said = queue(&self.store, &Queue { untracked, edits, capturing }, Utc::now()).unwrap();
        serde_json::from_value(said["log"].clone()).unwrap()
    }

    fn entries(&self) -> Vec<Entry> {
        Ledger::with(&self.store, |ledger| Ok(ledger.entries().cloned().collect())).unwrap()
    }

    fn waiting(&self) -> Vec<String> {
        self.entries().into_iter().filter(|entry| entry.status == Status::PendingUpload).map(|entry| entry.sync_id).collect()
    }
}

/// Uploaded at `synced(0)`, with the files of then.
fn entry(id: &str, path: &str) -> Entry {
    Entry {
        cloud_change_tag: Some("tag".into()),
        local_modified_at: Some(synced(0)),
        ..Entry::new(id, path, Status::Uploaded, synced(0))
    }
}

fn recorded(id: &str, name: &str) -> Entry {
    entry(id, &format!("Recordings/{name}"))
}

// MARK: - Edits

#[test]
fn an_edit_by_another_program_is_seen() {
    let library = Library::new();
    library.note(&format!("{A}.m4a"), "quiet", 0);
    let edited = library.note(&format!("{B}.m4a"), "edited", 0);
    let entries = [recorded("quiet", &format!("{A}.m4a")), recorded("edited", &format!("{B}.m4a"))];
    assert_eq!(library.check(&entries), [Edit::None, Edit::None]);
    // In place: the folder does not change, only the sidecar's time.
    library.write(&format!("Recordings/{B}.meta.json"), r#"{"syncId":"edited"} "#, 60);
    assert_eq!(library.check(&entries), [Edit::None, Edit::Upload(edited)]);
}

#[test]
fn whole_seconds_count() {
    let library = Library::new();
    let file = library.note(&format!("{A}.txt"), "a", 0);
    File::open(&file).unwrap().set_modified((synced(0) + TimeDelta::milliseconds(900)).into()).unwrap();
    assert_eq!(library.check(&[recorded("a", &format!("{A}.txt"))]), [Edit::None]);
}

#[test]
fn an_entry_of_an_old_build_goes_up_or_gets_its_version() {
    let library = Library::new();
    let file = library.note(&format!("{A}.m4a"), "a", 600);
    let old = Entry { local_modified_at: None, ..recorded("a", &format!("{A}.m4a")) };
    let downloaded = Entry { status: Status::Downloaded, ..old.clone() };
    let just_sent = Entry { updated_at: synced(596), ..old.clone() };
    assert_eq!(library.check(&[old, downloaded, just_sent]), [Edit::Upload(file), Edit::Baseline(synced(600)), Edit::Baseline(synced(600))]);
}

#[test]
fn an_entry_on_a_screenshot_or_an_old_name_goes_to_the_note() {
    let library = Library::new();
    let sound = library.note(&format!("{A}.m4a"), "shot", 0);
    library.write(&format!("Recordings/{A}.heic"), "picture", 0);
    let renamed = library.note(&format!("{B}.m4a"), "renamed", 0);
    let entries = [
        recorded("shot", &format!("{A}.heic")),
        recorded("shot", &format!("{A}_screen3.heic")),
        recorded("renamed", &format!("{B}.wav")),
        recorded("gone", &format!("{C}.m4a")),
        // Under this id is another note.
        recorded("other", &format!("{B}.wav")),
    ];
    let moved = |file: &PathBuf| Edit::Upload(file.clone());
    assert_eq!(library.check(&entries), [moved(&sound), moved(&sound), moved(&renamed), Edit::None, Edit::None]);
}

/// The quick way through the open folder says what the long way says.
#[test]
fn both_ways_agree() {
    let library = Library::new();
    library.note(&format!("{A}.m4a"), "same", 0);
    let newer = library.note(&format!("{B}.m4a"), "newer", 60);
    library.note(&format!("{C}.m4a"), "someone-else", 60);
    library.write("Recordings/bare.m4a", "no sidecar", 60);
    library.write("Recordings/legacy.m4a", "old sidecar", 0);
    library.write("Recordings/legacy.metadata.json", r#"{"syncId":"legacy"}"#, 60);
    library.write("Recordings/owned.m4a", "old sidecar", 60);
    library.write("Recordings/owned.metadata.json", r#"{"syncId":"someone"}"#, 60);
    library.write("Recordings/damaged.m4a", "damaged sidecar", 60);
    library.write("Recordings/damaged.meta.json", "{", 0);
    library.write("Recordings/lone.heic", "picture", 60);
    library.write("Recordings/orphan.meta.json", r#"{"syncId":"orphan"}"#, 60);
    library.write("Trash/deleted.m4a", "deleted", 60);
    let upload = |name: &str| Edit::Upload(library.store.recordings_dir().join(name));
    let cases = [
        (recorded("same", &format!("{A}.m4a")), Edit::None),
        (recorded("newer", &format!("{B}.m4a")), Edit::Upload(newer.clone())),
        (entry("newer", newer.to_str().unwrap()), Edit::Upload(newer.clone())),
        (recorded("mine", &format!("{C}.m4a")), Edit::None),
        (recorded("bare", "bare.m4a"), upload("bare.m4a")),
        (recorded("legacy", "legacy.m4a"), upload("legacy.m4a")),
        (recorded("mine", "owned.m4a"), Edit::None),
        (recorded("damaged", "damaged.m4a"), upload("damaged.m4a")),
        (recorded("lone", "lone.heic"), upload("lone.heic")),
        (recorded("orphan", "orphan.m4a"), Edit::None),
        (recorded("gone", "gone.m4a"), Edit::None),
        (entry("deleted", "Trash/deleted.m4a"), Edit::None),
    ];
    let mut scan = Scan::new(&library.store);
    for (entry, expected) in cases {
        assert_eq!(scan.check_in_folder(&entry).as_ref(), Some(&expected), "{}", entry.sync_id);
        assert_eq!(check_by_path(&library.store, &entry), expected, "{}", entry.sync_id);
    }
}

/// It was queued, found to be gone and settled again by every pass.
#[test]
fn a_sidecar_without_its_note_is_not_queued() {
    let library = Library::new();
    library.write("Recordings/sent.meta.json", r#"{"syncId":"sent"}"#, 60);
    library.write("Recordings/old.meta.json", r#"{"syncId":"old"}"#, 60);
    let entries = [recorded("sent", "sent.m4a"), Entry { local_modified_at: None, ..recorded("old", "old.m4a") }];
    library.seed(&entries);
    assert!(library.queue(false, true, &[]).is_empty());
    let mut kept = library.entries();
    kept.sort_by_key(|entry| std::cmp::Reverse(entry.sync_id.clone()));
    assert_eq!(kept, entries);
    // The file is back.
    library.write("Recordings/sent.m4a", "sound", 0);
    assert_eq!(library.queue(false, true, &[]).len(), 1);
    assert_eq!(library.waiting(), ["sent"]);
}

#[test]
fn a_link_counts_as_its_target() {
    let library = Library::new();
    let target = library.write("elsewhere.txt", "text", 60);
    let link = library.store.recordings_dir().join("link.txt");
    symlink(&target, &link).unwrap();
    let entry = recorded("link", "link.txt");
    let mut scan = Scan::new(&library.store);
    assert_eq!(scan.check_in_folder(&entry), None);
    assert_eq!(scan.check(&entry), Edit::Upload(link));
    // A folder that cannot be opened.
    assert_eq!(scan.check(&self::entry("a", "Nowhere/a.txt")), Edit::None);
    // A library under another name has the same Trash.
    let other = library.store.base_dir().join("other");
    symlink(library.store.trash_dir(), &other).unwrap();
    library.write("Trash/deleted.txt", "deleted", 60);
    assert_eq!(scan.check_in_folder(&self::entry("a", "other/deleted.txt")), Some(Edit::None));
}

#[test]
fn a_path_is_a_folder_and_a_name() {
    for path in ["Recordings/../x.m4a", "Recordings//x.m4a", "Recordings/", "", "..", "/x.m4a", "./x.m4a", "file:///library/x.m4a", "a\0b"] {
        assert_eq!(place(path), None, "{path}");
    }
    assert_eq!(place("Recordings/x.m4a"), Some(("Recordings", "x.m4a")));
    assert_eq!(place("x.m4a"), Some(("", "x.m4a")));
    assert_eq!(place("/else/where/x.m4a"), Some(("/else/where", "x.m4a")));
}

#[test]
fn two_hundred_edits_and_a_version_are_one_change() {
    let library = Library::new();
    let mut entries: Vec<Entry> = (0..=201).map(|number| {
        library.write(&format!("Recordings/note-{number}.txt"), "text", 10);
        Entry { updated_at: synced(number), ..recorded(&format!("{number:03}"), &format!("note-{number}.txt")) }
    }).collect();
    (entries[0].status, entries[0].local_modified_at) = (Status::Downloaded, None);
    library.seed(&entries);
    let revision = || Ledger::with(&library.store, |ledger| Ok(ledger.revision())).unwrap();
    let before = revision();
    assert_eq!(library.queue(false, true, &[]), ["[CloudSync] queued 200 locally changed notes"]);
    assert_eq!(revision(), before + 1);
    let queued = library.entries();
    assert_eq!(queued.iter().filter(|entry| entry.status == Status::PendingUpload).count(), 200);
    assert_eq!((queued[0].status, queued[0].local_modified_at), (Status::Downloaded, Some(synced(10))));
    // What iCloud has does not change by queueing.
    assert_eq!((queued[1].updated_at, queued[1].cloud_change_tag.as_deref()), (synced(1), Some("tag")));
    // The newest had to wait.
    assert_eq!(queued[201].status, Status::Uploaded);
    assert_eq!(library.queue(false, true, &[]), ["[CloudSync] queued 1 locally changed notes"]);
    assert!(library.queue(false, true, &[]).is_empty());
    assert_eq!(revision(), before + 2);
}

#[test]
fn a_note_deleted_during_the_scan_stays_deleted() {
    let library = Library::new();
    library.note(&format!("{A}.txt"), "a", 60);
    library.note(&format!("{B}.txt"), "b", 60);
    library.seed(&[recorded("a", &format!("{A}.txt")), recorded("b", &format!("{B}.txt"))]);
    let entries = library.entries();
    let changed = Changed::among(&library.store, &entries, &Capturing(&[]));
    assert_eq!(changed.uploads.len(), 2);
    Ledger::with(&library.store, |ledger| ledger.delete(&[("a".into(), format!("Recordings/{A}.txt"))], synced(70))).unwrap();
    assert_eq!(changed.enqueue(&library.store, synced(80)).unwrap(), 1);
    assert_eq!(library.entries().iter().map(|entry| entry.status).collect::<Vec<_>>(), [Status::PendingDelete, Status::PendingUpload]);
}

#[test]
fn nothing_goes_on_over_a_ledger_that_cannot_be_written() {
    let library = Library::new();
    library.note(&format!("{A}.txt"), "a", 60);
    library.seed(&[recorded("a", &format!("{A}.txt"))]);
    fs::create_dir(library.store.base_dir().join("sync/state.json.journal.jsonl")).unwrap();
    let asked = Queue { untracked: false, edits: true, capturing: vec![] };
    assert!(queue(&library.store, &asked, Utc::now()).is_err());
}

// MARK: - Notes that the ledger lacks

#[test]
fn what_the_ledger_lacks_is_queued() {
    let library = Library::new();
    let id = "6A03CBEF-1234-5678-9ABC-DEF012345678";
    // As a program leaves it that queues nothing.
    library.write(&format!("Recordings/{A}.md"), "saved by an agent", 5);
    library.write(&format!("Recordings/{A}.meta.json"), &json!({"recordingId": id}).to_string(), 0);
    library.note(&format!("{B}.m4a"), "known", 0);
    for (name, key) in [("split.png", "splitFrom"), ("same-base.png", "sameBaseSplit")] {
        library.write(&format!("Recordings/{name}"), "picture", 0);
        let sidecar = json!({"recordingId": name, key: {"sidecar": "parent.meta.json"}});
        library.write(&format!("Recordings/{}.meta.json", file_base(Path::new(name))), &sidecar.to_string(), 0);
    }
    library.seed(&[recorded("known", &format!("{B}.m4a"))]);
    assert_eq!(library.queue(true, false, &[]), ["[CloudSync] queued 1 notes that were never synced"]);
    let queued = library.entries().into_iter().find(|entry| entry.sync_id == id).unwrap();
    assert_eq!((queued.status, queued.local_relative_path), (Status::PendingUpload, format!("Recordings/{A}.md")));
    assert_eq!(library.entries().len(), 2);
    assert!(library.queue(true, false, &[]).is_empty());
    let saved = fs::read_to_string(library.store.base_dir().join("sync/sync_id_cache.tsv")).unwrap();
    assert_eq!(saved.lines().count(), 5, "every note was asked");
}

#[test]
fn only_what_the_library_lists_is_a_note() {
    let library = Library::new();
    for name in ["scan.pdf", "scan.heic", "sound.m4a", "sound_screen1.heic", "sound_mini.m4a", "sound.wav", "thing.zip", ".hidden.txt", "hidden.txt"] {
        library.write(&format!("Recordings/{name}"), name, 0);
    }
    fs::create_dir(library.store.recordings_dir().join("folder.txt")).unwrap();
    let hidden = CString::new(library.store.recordings_dir().join("hidden.txt").to_str().unwrap()).unwrap();
    // SAFETY: a path that ends in a zero.
    assert_eq!(unsafe { libc::chflags(hidden.as_ptr(), libc::UF_HIDDEN) }, 0);
    library.queue(true, false, &[]);
    let mut paths: Vec<String> = library.entries().into_iter().map(|entry| entry.local_relative_path).collect();
    paths.sort();
    assert_eq!(paths, ["Recordings/scan.pdf", "Recordings/sound.m4a"]);
}

#[test]
fn the_oldest_two_hundred_go_first() {
    let library = Library::new();
    for number in 0..203 {
        library.write(&format!("Recordings/note-{number}.txt"), "text", -number);
    }
    assert_eq!(library.queue(true, false, &[]), ["[CloudSync] queued 200 notes that were never synced"]);
    let paths: HashSet<String> = library.entries().into_iter().map(|entry| entry.local_relative_path).collect();
    assert!((0..3).all(|number| !paths.contains(&format!("Recordings/note-{number}.txt"))));
    assert_eq!(library.queue(true, false, &[]), ["[CloudSync] queued 3 notes that were never synced"]);
}

#[test]
fn a_recording_that_grows_is_not_queued() {
    let library = Library::new();
    library.note(&format!("{A}.m4a"), "new", 60);
    library.note(&format!("{B}.m4a"), "edited", 60);
    library.seed(&[recorded("edited", &format!("{B}.m4a"))]);
    assert!(library.queue(true, true, &[&format!("{A}.m4a"), &format!("{B}.m4a")]).is_empty());
    assert!(library.waiting().is_empty());
    assert_eq!(library.queue(true, true, &["Other.m4a"]).len(), 2);
    assert_eq!(library.waiting(), ["edited", "new"]);
}

#[test]
fn a_new_note_is_queued_with_an_id() {
    let library = Library::new();
    let file = library.write(&format!("Recordings/{A}.txt"), "text", 0);
    let said = add(&library.store, &file, Utc::now()).unwrap();
    assert_eq!(said["id"].as_str(), meta::id_of(&file).as_deref());
    assert_eq!(library.waiting(), [said["id"].as_str().unwrap()]);
    let refused = add(&library.store, &file.with_file_name("gone.txt"), Utc::now()).unwrap_err();
    assert!(!refused.contains("gone"), "{refused}");
    assert_eq!(library.entries().len(), 1);
}

// MARK: - A note on the disk

#[test]
fn where_the_note_of_an_entry_is() {
    let library = Library::new();
    let recordings = library.store.recordings_dir();
    let sound = library.note(&format!("{A}.m4a"), "a", 0);
    library.write(&format!("Recordings/{A}.jpeg"), "picture", 0);
    for name in ["Offer.docx", "Offer.pdf", "lone.heic"] {
        library.write(&format!("Recordings/{name}"), name, 0);
    }
    let on = |id: &str, name: &str| standing(&library.store, &recorded(id, name), &recordings.join(name));
    assert_eq!(on("a", &format!("{A}.m4a")), Standing::Present);
    assert_eq!(on("a", &format!("{A}.jpeg")), Standing::Moved(sound.clone()));
    assert_eq!(on("a", &format!("{A}.aac")), Standing::Moved(sound));
    assert_eq!(on("b", &format!("{A}.aac")), Standing::Settled);
    assert_eq!(on("offer", "Offer.pdf"), Standing::Present);
    assert_eq!(on("lone", "lone.heic"), Standing::Present);
    let never_sent = Entry { cloud_change_tag: None, ..recorded("c", "gone.m4a") };
    assert_eq!(standing(&library.store, &never_sent, &recordings.join("gone.m4a")), Standing::Lost);
    assert!(is_owned_by_another(&library.store, &recordings.join(format!("{A}.m4a")), "b"));
    assert!(!is_owned_by_another(&library.store, &recordings.join(format!("{A}.m4a")), "a"));
    assert!(!is_owned_by_another(&library.store, &recordings.join("Offer.pdf"), "b"));
}

#[test]
fn a_folder_is_read_again_only_after_it_changed() {
    let library = Library::new();
    let recordings = library.store.recordings_dir();
    library.note(&format!("{A}.m4a"), "a", 0);
    let first = notes_in(&recordings);
    library.write(&format!("Recordings/{A}.m4a"), "written in place", 5);
    assert!(Arc::ptr_eq(&first, &notes_in(&recordings)));
    let arrived = library.note(&format!("{B}.wav"), "b", 0);
    assert!(!Arc::ptr_eq(&first, &notes_in(&recordings)));
    assert_eq!(library.check(&[recorded("b", &format!("{B}.m4a"))]), [Edit::Upload(arrived)]);
}

#[test]
fn accents_may_be_spelled_in_two_ways() {
    let notes = notes_among(vec!["Йога.m4a".into(), "И\u{306}ога.heic".into()]);
    assert_eq!(notes.len(), 1);
    assert_eq!(notes["Йога"], "Йога.m4a");
}

#[test]
fn edited_here() {
    let library = Library::new();
    let file = library.note(&format!("{A}.txt"), "a", 60);
    let entry = recorded("a", &format!("{A}.txt"));
    let edited = |entry: &Entry| is_edited(&library.store, Some(entry), &file);
    assert!(edited(&entry));
    assert!(!edited(&Entry { local_modified_at: Some(synced(60)), ..entry.clone() }));
    assert!(edited(&Entry { local_modified_at: Some(synced(60)), status: Status::Failed, ..entry.clone() }));
    assert!(!edited(&Entry { local_modified_at: None, status: Status::Downloaded, ..entry }));
    assert!(!is_edited(&library.store, None, &file));
}

#[test]
fn a_file_that_left_the_trash_was_in_it() {
    let library = Library::new();
    let gone = library.store.trash_dir().join("gone.txt");
    assert!(is_in_trash(&library.store, &gone));
    assert!(!is_in_trash(&library.store, &library.store.recordings_dir().join("gone.txt")));
    assert!(is_in_trash(&library.store, &library.store.recordings_dir().join("../Trash/gone.txt")));
    assert!(!is_in_trash(&library.store, &library.store.base_dir().join("Trash-old/gone.txt")));
}
