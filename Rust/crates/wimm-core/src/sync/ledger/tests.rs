use std::os::unix::fs::PermissionsExt;

use super::*;
use crate::sync::from_millis;

/// 2027-01-15T08:00:00Z
const START: i64 = 1_800_000_000;

fn at(seconds: i64) -> Time {
    Time::from_timestamp(START + seconds, 0).unwrap()
}

struct Library {
    dir: tempfile::TempDir,
    store: Store,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::create_dir(dir.path().join("sync")).unwrap();
        Library { store, dir }
    }

    /// The ledger as another program, or this one after a restart, finds it.
    fn open(&self) -> Ledger {
        let mut ledger = Ledger::at(self.store.base_dir());
        let _ = ledger.usable();
        ledger
    }

    fn snapshot(&self) -> PathBuf {
        self.dir.path().join("sync/state.json")
    }

    fn journal(&self) -> PathBuf {
        self.dir.path().join("sync/state.json.journal.jsonl")
    }

    fn lines(&self) -> usize {
        fs::read(self.journal()).unwrap_or_default().iter().filter(|byte| **byte == b'\n').count()
    }

    /// What a killed program leaves: the files, and no lock.
    fn copy(&self) -> Library {
        let other = Library::new();
        for (from, to) in [(self.snapshot(), other.snapshot()), (self.journal(), other.journal())] {
            if from.exists() {
                fs::copy(from, to).unwrap();
            }
        }
        other
    }

    fn append(&self, tail: &[u8]) {
        let mut bytes = fs::read(self.journal()).unwrap_or_default();
        bytes.extend(tail);
        fs::write(self.journal(), bytes).unwrap();
    }

    fn allow_new_files(&self, allowed: bool) {
        let mode = if allowed { 0o755 } else { 0o555 };
        fs::set_permissions(self.dir.path().join("sync"), fs::Permissions::from_mode(mode)).unwrap();
    }
}

impl Ledger {
    fn upload(&mut self, id: &str) -> Result<(), Fault> {
        self.enqueue(&[(id.into(), format!("Recordings/{id}.m4a"), at(0))], &[])
    }

    fn holds(&self) -> (Vec<Entry>, Option<Time>, Option<u64>) {
        (self.entries().cloned().collect(), self.last_sync_at(), self.state.journal_sequence)
    }

    fn ids(&self) -> Vec<&str> {
        self.entries().map(|entry| entry.sync_id.as_str()).collect()
    }

    fn status(&self, id: &str) -> Option<Status> {
        self.entry(id).map(|entry| entry.status)
    }
}

fn is_unreadable<T>(answer: Result<T, Fault>) -> bool {
    matches!(answer, Err(Fault::Unreadable(_)))
}

fn synced<'a>(file: &'a Path, version: Option<Time>) -> Synced<'a> {
    Synced {
        file,
        relative: "Recordings/a.txt".into(),
        status: Status::Uploaded,
        tag: Some("new".into()),
        updated_at: at(10),
        version,
        over_delete: false,
    }
}

// MARK: - Bytes

/// Made by Swift's `JSONEncoder` with `.prettyPrinted`, `.sortedKeys` and `.iso8601`.
const SWIFT: &str = r#"{
  "entries" : {
    "10" : {
      "localRelativePath" : "Recordings\/a.m4a",
      "retryCount" : 0,
      "status" : "pendingUpload",
      "syncId" : "10",
      "updatedAt" : "2027-01-15T08:00:00Z"
    },
    "9" : {
      "cloudChangeTag" : "t",
      "lastError" : "q\"\\\/\b\f\n\r\t\u0001\u001fé😀 a:\/\/\/b",
      "localModifiedAt" : "1969-12-31T23:59:59Z",
      "localRelativePath" : "",
      "retryCount" : 2,
      "status" : "failed",
      "syncId" : "9",
      "updatedAt" : "2027-01-15T08:00:00Z"
    }
  },
  "journalSequence" : 7,
  "lastSyncAt" : "2027-01-15T08:00:00Z"
}"#;

#[test]
fn the_ledger_has_the_bytes_that_swift_gave_it() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.writable().unwrap();
    ledger.checkpoint().unwrap();
    assert_eq!(fs::read_to_string(library.snapshot()).unwrap(), "{\n  \"entries\" : {\n\n  }\n}");

    let fraction = from_millis(START * 1000 + 999);
    ledger.state = State {
        entries: [
            ("9".into(), Entry {
                last_error: Some("q\"\\/\u{8}\u{c}\n\r\t\u{1}\u{1f}é😀 a:///b".into()),
                retry_count: 2,
                cloud_change_tag: Some("t".into()),
                local_modified_at: Some(from_millis(-500)),
                ..Entry::new("9", "", Status::Failed, fraction)
            }),
            ("10".into(), Entry::new("10", "Recordings/a.m4a", Status::PendingUpload, fraction)),
        ]
        .into(),
        last_sync_at: Some(fraction),
        journal_sequence: Some(7),
    };
    ledger.checkpoint().unwrap();
    assert_eq!(fs::read_to_string(library.snapshot()).unwrap(), SWIFT);
    let read = library.open();
    assert_eq!(read.entry("10").unwrap().updated_at, at(0));
    assert_eq!(read.entry("9").unwrap().last_error, ledger.entry("9").unwrap().last_error);
}

#[test]
fn a_journal_line_is_what_swift_reads() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    ledger.note_sync(at(1)).unwrap();
    let text = fs::read_to_string(library.journal()).unwrap();
    let lines: Vec<Value> = text.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    let entry = json!({"syncId": "a", "localRelativePath": "Recordings/a.m4a", "status": "pendingUpload",
                       "updatedAt": "2027-01-15T08:00:00Z", "retryCount": 0});
    assert_eq!(lines, [json!({"sequence": 1, "entries": [entry]}), json!({"sequence": 2, "entries": [], "lastSyncAt": "2027-01-15T08:00:01Z"})]);
    assert!(!library.snapshot().exists());
}

#[test]
fn keys_that_are_unknown_or_null_do_no_harm_and_an_unknown_status_does() {
    let library = Library::new();
    let ledger = |status: &str| {
        let entry = json!({"syncId": "a", "localRelativePath": "x", "status": status, "updatedAt": "2027-01-15T08:00:00Z",
                           "retryCount": 1, "lastError": null, "localModifiedAt": null, "colour": "red"});
        fs::write(library.snapshot(), json!({"entries": {"a": entry}, "lastSyncAt": null, "more": [1]}).to_string()).unwrap();
        library.open()
    };
    assert_eq!(ledger("downloaded").entry("a").unwrap(), &Entry { retry_count: 1, ..Entry::new("a", "x", Status::Downloaded, at(0)) });
    assert!(is_unreadable(ledger("archived").usable()));
}

// MARK: - Stops

/// Killed while a line was being written: at every length of it, and with the length on disk but not the bytes.
#[test]
fn a_commit_cut_short_anywhere_is_as_if_it_had_not_begun() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    let first = fs::read(library.journal()).unwrap().len();
    let before = ledger.holds();
    ledger.upload("b").unwrap();
    let whole = fs::read(library.journal()).unwrap();
    let mut tails: Vec<Vec<u8>> = (first..whole.len()).map(|end| whole[..end].to_vec()).collect();
    tails.push([&whole[..first], &[0; 300]].concat());
    for tail in tails {
        let killed = library.copy();
        fs::write(killed.journal(), &tail).unwrap();
        let mut found = killed.open();
        assert_eq!(found.holds(), before);
        // A shorter line than the rest of the old one must not leave any of it behind.
        found.note_sync(at(1)).unwrap();
        found.upload("c").unwrap();
        assert_eq!(killed.lines(), 3);
        assert_eq!(killed.open().holds(), found.holds());
        assert_eq!(killed.open().ids(), ["a", "c"]);
    }
    assert_eq!(library.copy().open().ids(), ["a", "b"]);
}

/// Killed while the ledger was written anew: before the new file has its name, before the journal is cut, after it.
#[test]
fn a_checkpoint_cut_short_anywhere_loses_nothing() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    ledger.checkpoint().unwrap();
    ledger.upload("b").unwrap();
    ledger.failed("b", "offline").unwrap();
    let holds = ledger.holds();
    let begun = library.copy();
    fs::write(begun.dir.path().join("sync/.state.json.tmp-1-1"), "{\n  \"ent").unwrap();
    let lines = fs::read(library.journal()).unwrap();
    ledger.checkpoint().unwrap();
    let done = library.copy();
    let renamed = library.copy();
    fs::write(renamed.journal(), &lines).unwrap();
    for (killed, left) in [(begun, 2), (renamed, 2), (done, 0)] {
        assert_eq!(killed.lines(), left);
        let mut found = killed.open();
        assert_eq!(found.holds(), holds);
        found.failed("b", "offline").unwrap();
        assert_eq!(killed.lines(), left + 1);
        let again = killed.open();
        assert_eq!(again.entry("b").unwrap().retry_count, 2);
        assert_eq!(again.holds(), found.holds());
    }
}

#[test]
fn removed_entries_stay_gone_also_when_the_journal_was_not_cut() {
    let library = Library::new();
    let mut ledger = library.open();
    for id in ["a", "b", "c"] {
        ledger.upload(id).unwrap();
    }
    let lines = fs::read(library.journal()).unwrap();
    let revision = ledger.revision();
    assert_eq!(ledger.remove(&["a".into(), "nobody".into(), "a".into()]).unwrap(), 1);
    assert_eq!(ledger.revision(), revision + 1);
    assert_eq!(library.lines(), 0);
    let killed = library.copy();
    fs::write(killed.journal(), &lines).unwrap();
    for library in [library.copy(), killed] {
        let mut found = library.open();
        assert_eq!(found.ids(), ["b", "c"]);
        found.settled("b").unwrap();
        assert_eq!(library.open().ids(), ["b", "c"]);
        assert_eq!(library.open().status("b"), Some(Status::Uploaded));
    }
    let bytes = fs::read(library.snapshot()).unwrap();
    assert_eq!(ledger.remove(&["nobody".into()]).unwrap(), 0);
    assert_eq!(fs::read(library.snapshot()).unwrap(), bytes);
}

// MARK: - Damage

#[test]
fn a_damaged_ledger_refuses_everything_and_is_left_as_it_is() {
    let line = |sequence: u64| format!("{{\"sequence\":{sequence},\"entries\":[]}}\n");
    let tails = ["not json\n".into(), "\n".into(), "\0\0\0\n".into(), line(4), line(2), line(1) + &line(4), line(u64::MAX)];
    for tail in tails {
        let library = Library::new();
        let mut ledger = library.open();
        ledger.upload("a").unwrap();
        ledger.checkpoint().unwrap();
        ledger.upload("b").unwrap();
        drop(ledger);
        library.append(tail.as_bytes());
        // An old number is no gap: only the wrong ones after it are.
        let (snapshot, journal) = (fs::read(library.snapshot()).unwrap(), fs::read(library.journal()).unwrap());
        let mut found = library.open();
        assert!(is_unreadable(found.upload("c")), "{tail:?}");
        assert!(is_unreadable(found.note_sync(at(0))));
        assert!(is_unreadable(found.remove(&["a".into()])));
        assert!(is_unreadable(check(&library.store)));
        assert_eq!((fs::read(library.snapshot()).unwrap(), fs::read(library.journal()).unwrap()), (snapshot, journal));
    }
}

#[test]
fn a_damaged_snapshot_is_no_empty_ledger() {
    let whole = SWIFT.as_bytes();
    for bytes in [&b"{ not a ledger"[..], b"", b"{}", &whole[..whole.len() - 1]] {
        let library = Library::new();
        fs::write(library.snapshot(), bytes).unwrap();
        assert!(is_unreadable(Ledger::with(&library.store, |ledger| ledger.upload("a"))));
        // Repaired by hand, it still takes a new start.
        fs::write(library.snapshot(), whole).unwrap();
        assert!(is_unreadable(check(&library.store)));
        assert!(!library.journal().exists());
        assert_eq!(library.open().ids(), ["10", "9"]);
    }
    // Lines that begin after a snapshot which is gone.
    let library = Library::new();
    library.append(b"{\"sequence\":8,\"entries\":[]}\n");
    assert!(is_unreadable(check(&library.store)));
    // The reason names no path of a note.
    let library = Library::new();
    fs::write(library.snapshot(), SWIFT.replace(": 2,", ": \"Recordings/secret.m4a\",")).unwrap();
    let Err(fault) = check(&library.store) else { panic!() };
    let text = String::from(fault);
    assert!(text.contains("state.json is damaged at ") && !text.contains("secret"), "{text}");
}

#[test]
fn a_date_that_would_not_read_again_is_not_written() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    let far = from_millis(300_000_000_000_000);
    assert!(is_unreadable(ledger.enqueue(&[], &[("a".into(), far)])));
    ledger.upload("b").unwrap();
    assert_eq!(library.open().ids(), ["a", "b"]);
}

/// An app that iOS starts before the iPhone is unlocked goes on running afterwards.
#[test]
fn a_ledger_that_cannot_be_opened_yet_is_read_by_a_later_call() {
    for is_journal in [false, true] {
        let library = Library::new();
        let mut ledger = library.open();
        ledger.upload("a").unwrap();
        ledger.checkpoint().unwrap();
        ledger.upload("b").unwrap();
        drop(ledger);
        let file = if is_journal { library.journal() } else { library.snapshot() };
        let mode = |mode| fs::set_permissions(&file, fs::Permissions::from_mode(mode)).unwrap();
        mode(0o000);
        assert!(is_unreadable(check(&library.store)));
        assert!(is_unreadable(Ledger::with(&library.store, |ledger| ledger.upload("c"))));
        mode(0o644);
        Ledger::with(&library.store, |ledger| ledger.upload("c")).unwrap();
        assert_eq!(library.open().ids(), ["a", "b", "c"]);
    }
}

// MARK: - Writes that fail

#[test]
fn a_journal_that_cannot_be_opened_changes_nothing_and_is_tried_again() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    let mode = |mode| fs::set_permissions(library.journal(), fs::Permissions::from_mode(mode)).unwrap();
    mode(0o444);
    assert!(is_unreadable(ledger.upload("b")));
    assert_eq!(ledger.ids(), ["a"]);
    mode(0o644);
    ledger.upload("b").unwrap();
    assert_eq!(library.open().ids(), ["a", "b"]);
}

/// After a failed write any part of the line may be there.
#[test]
fn a_write_that_fails_midway_shuts_the_ledger_until_the_next_start() {
    let library = Library::new();
    // It opens, reads as empty and cannot be cut to a length.
    std::os::unix::fs::symlink("/dev/null", library.journal()).unwrap();
    let mut ledger = library.open();
    assert!(is_unreadable(ledger.upload("a")));
    assert!(ledger.ids().is_empty());
    fs::remove_file(library.journal()).unwrap();
    assert!(is_unreadable(ledger.upload("a")));
    assert!(is_unreadable(ledger.usable()));
    assert!(!library.journal().exists());
    drop(ledger);
    library.open().upload("a").unwrap();
    assert_eq!(library.open().ids(), ["a"]);
}

#[test]
fn a_failed_checkpoint_keeps_the_journal_and_stops_its_growth() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("first").unwrap();
    library.allow_new_files(false);
    for index in 1..FULL_RECORDS {
        ledger.upload(&format!("{index:03}")).unwrap();
    }
    let journal = fs::read(library.journal()).unwrap();
    assert_eq!(library.lines(), FULL_RECORDS);
    assert!(is_unreadable(ledger.note_sync(at(0))));
    assert_eq!(fs::read(library.journal()).unwrap(), journal);
    assert_eq!(library.open().holds(), ledger.holds());
    library.allow_new_files(true);
    // No new start is needed: nothing was written in part.
    ledger.settled("first").unwrap();
    assert_eq!(library.lines(), 1);
    let found = library.open();
    assert_eq!(found.entries().count(), FULL_RECORDS);
    assert_eq!(found.holds(), ledger.holds());
}

#[test]
fn a_removal_that_fails_keeps_the_entries() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    let holds = ledger.holds();
    library.allow_new_files(false);
    assert!(is_unreadable(ledger.remove(&["a".into()])));
    library.allow_new_files(true);
    assert_eq!(ledger.holds(), holds);
    assert!(is_unreadable(ledger.upload("b")));
    assert_eq!(library.open().holds(), holds);
}

// MARK: - When it is written anew

#[test]
fn the_journal_is_folded_in_after_so_many_lines_or_bytes() {
    let library = Library::new();
    let mut ledger = library.open();
    let uploads: Vec<_> = (0..200).map(|index| (format!("{index:03}"), format!("Recordings/{index}.m4a"), at(index))).collect();
    ledger.enqueue(&uploads, &[]).unwrap();
    ledger.enqueue(&[], &[("000".into(), at(0))]).unwrap();
    assert_eq!(library.lines(), 2);
    for (id, ..) in &uploads {
        ledger.settled(id).unwrap();
    }
    while library.lines() < FULL_RECORDS - 1 {
        ledger.failed("000", "offline").unwrap();
    }
    assert!(!library.snapshot().exists());
    ledger.settled("000").unwrap();
    assert_eq!(fs::read(library.journal()).unwrap(), b"");
    let found = library.open();
    assert_eq!(found.holds(), ledger.holds());
    assert!(found.entries().count() == 200 && found.entries().all(|entry| entry.status == Status::Uploaded));
    assert_eq!(found.entry("000").unwrap().local_modified_at, Some(at(0)));
    // Nothing was read again on the way: every change moved the revision by one.
    assert_eq!(ledger.revision(), 1 + ledger.state.journal_sequence.unwrap());

    ledger.failed("001", &"x".repeat(FULL_BYTES as usize)).unwrap();
    assert_eq!(library.lines(), 0);
    assert_eq!(library.open().entry("001").unwrap().retry_count, 1);
}

#[test]
fn the_end_of_a_quiet_pass_waits_for_the_next_change() {
    let library = Library::new();
    let mut ledger = library.open();
    let revision = ledger.revision();
    ledger.note_sync(at(0)).unwrap();
    for step in 1..=10 {
        ledger.note_sync(at(step * 15)).unwrap();
    }
    assert_eq!((library.lines(), ledger.last_sync_at(), ledger.revision()), (1, Some(at(150)), revision));
    assert_eq!(library.open().last_sync_at(), Some(at(0)));
    ledger.upload("a").unwrap();
    assert_eq!((library.lines(), library.open().last_sync_at()), (2, Some(at(150))));
    ledger.note_sync(at(165)).unwrap();
    // A removal writes no line, and takes it along too.
    ledger.remove(&["a".into()]).unwrap();
    assert_eq!((library.lines(), library.open().last_sync_at()), (0, Some(at(165))));
    ledger.note_sync(at(464)).unwrap();
    assert_eq!(library.lines(), 0);
    ledger.note_sync(at(465)).unwrap();
    assert_eq!((library.lines(), library.open().last_sync_at()), (1, Some(at(465))));
    // The clock was set back.
    ledger.note_sync(at(5)).unwrap();
    assert_eq!(library.open().last_sync_at(), Some(at(5)));
}

// MARK: - Two programs

#[test]
fn a_second_program_reads_but_does_not_write() {
    let library = Library::new();
    let (mut one, mut two) = (library.open(), library.open());
    one.upload("a").unwrap();
    let files = (fs::read(library.journal()).unwrap(), library.snapshot().exists());
    let id = ["a".to_string()];
    assert_eq!(two.upload("b"), Err(Fault::Busy));
    assert_eq!(two.failed("a", "x"), Err(Fault::Busy));
    assert_eq!(two.note_sync(at(0)), Err(Fault::Busy));
    assert_eq!(two.remove(&id), Err(Fault::Busy));
    assert_eq!((fs::read(library.journal()).unwrap(), library.snapshot().exists()), files);
    assert_eq!(library.open().ids(), ["a"]);
    // The first goes on, folds its journal in and ends: the second starts from what it left.
    one.upload("c").unwrap();
    one.checkpoint().unwrap();
    one.settled("a").unwrap();
    drop(one);
    two.upload("b").unwrap();
    assert_eq!(two.ids(), ["a", "b", "c"]);
    assert_eq!(two.status("a"), Some(Status::Uploaded));
    assert_eq!(library.open().holds(), two.holds());
    assert_eq!(library.open().upload("d"), Err(Fault::Busy));
}

/// Two changes worked out from one state by programs that take turns.
#[test]
fn a_change_starts_from_what_the_other_program_wrote() {
    let library = Library::new();
    let mut one = library.open();
    one.upload("a").unwrap();
    let mut two = library.open();
    one.failed("a", "x").unwrap();
    drop(one);
    two.failed("a", "y").unwrap();
    assert_eq!(library.open().entry("a").unwrap().retry_count, 2);
}

/// An older build knows no lock, and a folder can be put back from a copy.
#[test]
fn files_changed_under_the_lock_are_read_again() {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.upload("a").unwrap();
    let old = library.copy();
    ledger.upload("b").unwrap();
    library.append(b"{\"sequence\":3,\"entries\":[],\"lastSyncAt\":\"2027-01-15T08:00:09Z\"}\n");
    ledger.upload("c").unwrap();
    assert_eq!((library.lines(), library.open().holds()), (4, ledger.holds()));
    assert_eq!(ledger.last_sync_at(), Some(at(9)));

    fs::remove_dir_all(library.dir.path().join("sync")).unwrap();
    fs::rename(old.dir.path().join("sync"), library.dir.path().join("sync")).unwrap();
    ledger.upload("d").unwrap();
    assert_eq!(ledger.ids(), ["a", "d"]);
    assert_eq!(library.open().holds(), ledger.holds());
    assert_eq!(library.open().upload("e"), Err(Fault::Busy));
}

#[test]
fn every_store_of_a_folder_shares_one_ledger() {
    let library = Library::new();
    let link = library.dir.path().join("link");
    std::os::unix::fs::symlink(library.dir.path(), &link).unwrap();
    Ledger::with(&library.store, |ledger| ledger.upload("a")).unwrap();
    // A second one would find the lock taken.
    Ledger::with(&Store::at(&link), |ledger| ledger.upload("b")).unwrap();
    let ids = Ledger::with(&library.store, |ledger| Ok(ledger.ids().join(" "))).unwrap();
    assert_eq!(ids, "a b");
    assert_eq!(library.open().upload("c"), Err(Fault::Busy));
    check(&library.store).unwrap();
}

/// A program that has only read so far decides by the ledger of now: here another one deleted the note and ended.
#[test]
fn a_reader_sees_what_another_program_wrote() {
    let library = Library::new();
    let mut other = library.open();
    other.upload("a").unwrap();
    drop(other);
    let status = || Ledger::with(&library.store, |ledger| Ok(ledger.status("a"))).unwrap();
    assert_eq!(status(), Some(Status::PendingUpload));
    let mut other = library.open();
    other.delete(&[("a".into(), "Recordings/a.m4a".into())], at(5)).unwrap();
    drop(other);
    Ledger::with(&library.store, |ledger| match ledger.status("a") {
        Some(Status::PendingUpload) => ledger.upload("a"),
        _ => Ok(()),
    })
    .unwrap();
    assert_eq!((status(), library.open().status("a")), (Some(Status::PendingDelete), Some(Status::PendingDelete)));
}

// MARK: - What each change means

fn with_entry(entry: Entry) -> (Library, Ledger) {
    let library = Library::new();
    let mut ledger = library.open();
    ledger.downloaded(entry).unwrap();
    (library, ledger)
}

fn known(status: Status) -> Entry {
    Entry {
        last_error: Some("old".into()),
        retry_count: 2,
        cloud_change_tag: Some("tag".into()),
        local_modified_at: Some(at(1)),
        ..Entry::new("a", "Recordings/a.txt", status, at(0))
    }
}

#[test]
fn queueing_keeps_what_is_known_of_the_record() {
    let (library, mut ledger) = with_entry(known(Status::Failed));
    let uploads = [("a".into(), "Recordings/b.txt".into(), at(50)), ("n".into(), "Recordings/n.txt".into(), at(50))];
    ledger.enqueue(&uploads, &[("a".into(), at(7)), ("nobody".into(), at(7))]).unwrap();
    assert_eq!(library.lines(), 2);
    let queued = Entry {
        local_relative_path: "Recordings/b.txt".into(),
        status: Status::PendingUpload,
        last_error: None,
        local_modified_at: Some(at(7)),
        ..known(Status::Failed)
    };
    assert_eq!(ledger.entry("a"), Some(&queued));
    assert_eq!(ledger.entry("n"), Some(&Entry::new("n", "Recordings/n.txt", Status::PendingUpload, at(50))));
    let revision = ledger.revision();
    ledger.enqueue(&[], &[("nobody".into(), at(7))]).unwrap();
    ledger.enqueue(&[], &[]).unwrap();
    ledger.delete(&[], at(0)).unwrap();
    assert_eq!((library.lines(), ledger.revision()), (2, revision));
}

#[test]
fn a_synced_note_waits_again_when_its_files_have_moved_on() {
    let (library, mut ledger) = with_entry(known(Status::PendingUpload));
    let file = library.store.recordings_dir().join("a.txt");
    fs::write(&file, "text").unwrap();
    let version = local_version(&file);
    ledger.synced("a", synced(&file, version)).unwrap();
    let done = Entry {
        cloud_change_tag: Some("new".into()),
        local_modified_at: version,
        ..Entry::new("a", "Recordings/a.txt", Status::Uploaded, at(10))
    };
    assert_eq!(ledger.entry("a"), Some(&done));
    // By less than a second.
    let earlier = version.map(|version| version - TimeDelta::microseconds(1));
    ledger.synced("a", synced(&file, earlier)).unwrap();
    assert_eq!(ledger.entry("a"), Some(&Entry { status: Status::PendingUpload, local_modified_at: earlier, ..done.clone() }));
    // Of one that is new here, and with no file at all.
    ledger.synced("b", synced(Path::new("/nowhere/b.txt"), None)).unwrap();
    assert_eq!(ledger.status("b"), Some(Status::Uploaded));
}

#[test]
fn a_waiting_delete_is_not_lost_to_an_answer() {
    let (_library, mut ledger) = with_entry(Entry { updated_at: at(5), ..known(Status::PendingDelete) });
    let file = Path::new("/nowhere/a.txt");
    ledger.synced("a", synced(file, None)).unwrap();
    // Later than the version that it is to delete.
    let waiting = Entry { updated_at: at(11), cloud_change_tag: Some("new".into()), ..known(Status::PendingDelete) };
    assert_eq!(ledger.entry("a"), Some(&waiting));
    ledger.synced("a", Synced { updated_at: at(3), ..synced(file, None) }).unwrap();
    ledger.failed("a", "x").unwrap();
    ledger.settled("a").unwrap();
    assert_eq!(ledger.entry("a"), Some(&waiting));
    ledger.delete_failed("a", "offline").unwrap();
    assert_eq!(ledger.entry("a"), Some(&Entry { last_error: Some("offline".into()), retry_count: 3, ..waiting }));
    ledger.synced("a", Synced { over_delete: true, status: Status::Downloaded, ..synced(file, None) }).unwrap();
    assert_eq!(ledger.status("a"), Some(Status::Downloaded));
}

#[test]
fn failures_are_counted_and_settled() {
    let (_library, mut ledger) = with_entry(known(Status::Uploaded));
    ledger.failed("a", "missingPrimaryFile(file:///a)").unwrap();
    let entry = ledger.entry("a").unwrap();
    assert_eq!((entry.status, entry.retry_count, entry.updated_at), (Status::Failed, 3, at(0)));
    assert!(entry.waits() && entry.is_missing_file());
    ledger.delete_failed("a", "x").unwrap();
    assert_eq!(ledger.entry("a").unwrap().retry_count, 3);
    ledger.settled("a").unwrap();
    assert_eq!(ledger.entry("a"), Some(&Entry { last_error: None, retry_count: 0, ..known(Status::Uploaded) }));
    assert!(!ledger.entry("a").unwrap().waits());
    ledger.failed("nobody", "x").unwrap();
    ledger.settled("nobody").unwrap();
    ledger.delete_sent("nobody", at(0)).unwrap();
    assert_eq!(ledger.ids(), ["a"]);
}

#[test]
fn a_delete_is_later_than_every_version_seen_here() {
    let (_library, mut ledger) = with_entry(Entry { updated_at: at(100), ..known(Status::Uploaded) });
    let gone = |id: &str| (id.to_string(), format!("Recordings/{id}.txt"));
    ledger.delete(&[gone("a"), gone("n")], at(50)).unwrap();
    let deleted = Entry { updated_at: at(101), last_error: None, retry_count: 0, ..known(Status::PendingDelete) };
    assert_eq!(ledger.entry("a"), Some(&deleted));
    assert_eq!(ledger.entry("n").unwrap().updated_at, at(51));
    // The answer to an older one.
    ledger.delete_sent("a", at(100)).unwrap();
    assert_eq!(ledger.entry("a"), Some(&deleted));
    ledger.delete_sent("a", at(101)).unwrap();
    assert_eq!(ledger.entry("a"), Some(&Entry { status: Status::Uploaded, cloud_change_tag: None, ..deleted }));
}

#[test]
fn a_restored_note_goes_up_over_its_deletion() {
    let (library, mut ledger) = with_entry(Entry { updated_at: at(100), ..known(Status::PendingDelete) });
    let lines = library.lines();
    ledger.restored("a", "Recordings/a.txt", at(50)).unwrap();
    ledger.restored("n", "Recordings/n.txt", at(50)).unwrap();
    assert_eq!(library.lines(), lines + 2);
    assert_eq!((ledger.status("a"), ledger.entry("a").unwrap().updated_at), (Some(Status::PendingUpload), at(101)));
    assert_eq!(ledger.entry("n").unwrap().updated_at, at(51));
    // The deletion lands meanwhile: the note still waits, over it.
    ledger.delete_sent("a", at(101)).unwrap();
    let entry = ledger.entry("a").unwrap();
    assert_eq!((entry.status, &entry.cloud_change_tag), (Status::PendingUpload, &None));
}

// MARK: - For Swift

#[test]
fn the_states_of_the_note_lists() {
    let library = Library::new();
    let entry = |id: &str, path: &str, status, tag: Option<&str>, error: Option<&str>| Entry {
        cloud_change_tag: tag.map(Into::into),
        last_error: error.map(Into::into),
        ..Entry::new(id, path, status, at(0))
    };
    let entries = [
        entry("1", "Recordings/up.m4a", Status::Uploaded, Some("t"), None),
        entry("2", "Recordings/down.m4a", Status::Downloaded, None, None),
        entry("3", "/Users/someone/Recordings/new.m4a", Status::PendingUpload, None, None),
        entry("4", "Recordings/edited.m4a", Status::PendingUpload, Some("t"), None),
        entry("5", "Recordings/bad.m4a", Status::Failed, None, Some("quota")),
        entry("6", "Recordings/bad_edit.m4a", Status::Failed, Some("t"), Some("quota")),
        entry("7", "Recordings/gone.m4a", Status::PendingDelete, None, None),
        entry("8", "Recordings/grab_screen2.heic", Status::Uploaded, Some("t"), None),
        entry("9", "Recordings/nested/", Status::Failed, None, None),
        entry("A", "", Status::Failed, None, None),
        entry("B", "/", Status::Failed, None, None),
        // Two entries for one file.
        entry("C", "Recordings/twice.m4a", Status::Failed, None, Some("quota")),
        entry("D", "old/twice.m4a", Status::Uploaded, None, None),
    ];
    Ledger::with(&library.store, |ledger| entries.into_iter().try_for_each(|entry| ledger.downloaded(entry))).unwrap();
    let mut found = states(&library.store, None).unwrap();
    let revision = found["revision"].take().as_u64().unwrap();
    assert_eq!(found, json!({
        "revision": null,
        "states": {
            "up.m4a": "inCloud", "down.m4a": "inCloud", "new.m4a": "waiting", "edited.m4a": "inCloud", "bad.m4a": "failed",
            "bad_edit.m4a": "inCloud", "grab_screen2.heic": "inCloud", "nested": "failed", "twice.m4a": "inCloud",
        },
        "errors": {"bad.m4a": "quota"},
        "bases": ["grab"],
    }));
    let unchanged = json!({"unchanged": true});
    assert_eq!(states(&library.store, Some(revision)).unwrap(), unchanged);
    Ledger::with(&library.store, |ledger| ledger.note_sync(at(0))).unwrap();
    assert_eq!(states(&library.store, Some(revision)).unwrap(), unchanged);
    Ledger::with(&library.store, |ledger| ledger.failed("1", "x")).unwrap();
    assert_eq!(states(&library.store, Some(revision)).unwrap()["revision"], revision + 1);
}

#[test]
fn only_what_can_never_succeed_is_pruned() {
    let entry = |id: &str, status, tag: Option<&str>| Entry {
        cloud_change_tag: tag.map(Into::into),
        ..Entry::new(id, &format!("Recordings/{id}.m4a"), status, at(0))
    };
    let entries = [
        entry("cloud", Status::Failed, Some("t")),
        entry("lost", Status::Failed, None),
        entry("present", Status::Failed, None),
        entry("renamed", Status::Failed, Some("t")),
        entry("trashed", Status::Uploaded, Some("t")),
        entry("waits", Status::PendingUpload, None),
        Entry { local_relative_path: String::new(), ..entry("pathless", Status::Failed, None) },
    ];
    let plan = prunable(entries.iter(), |id| id == "renamed", |path| path == "Recordings/present.m4a" || path.is_empty());
    let ids = |entries: &[&Entry]| entries.iter().map(|entry| entry.sync_id.clone()).collect::<Vec<_>>();
    assert_eq!(plan.failed, 5);
    assert_eq!(ids(&plan.remove), ["pathless", "lost"]);
    assert_eq!((ids(&plan.renamed), ids(&plan.in_cloud)), (vec!["renamed".to_string()], vec!["cloud".to_string()]));
}

#[test]
fn a_prune_shows_first_what_it_would_forget() {
    let library = Library::new();
    let note = |name: &str| library.store.recordings_dir().join(name);
    for name in ["present.txt", "new_name.txt"] {
        fs::write(note(name), "text").unwrap();
    }
    fs::write(note("new_name.meta.json"), r#"{"syncId":"renamed"}"#).unwrap();
    Ledger::with(&library.store, |ledger| {
        for id in ["lost", "present", "renamed", "cloud"] {
            let tag = (id == "cloud").then(|| "t".to_string());
            ledger.downloaded(Entry { cloud_change_tag: tag, ..Entry::new(id, &format!("Recordings/{id}.txt"), Status::Failed, at(0)) })?;
        }
        ledger.upload("waits")
    })
    .unwrap();
    let bytes = fs::read(library.journal()).unwrap();
    let mut wanted = json!({
        "entries": 5, "failed": 4, "removed": 0,
        "remove": [{"id": "lost", "path": "Recordings/lost.txt"}],
        "kept": {
            "reached iCloud": [{"id": "cloud", "path": "Recordings/cloud.txt"}],
            "note is in Recordings under another name": [{"id": "renamed", "path": "Recordings/renamed.txt"}],
        },
    });
    assert_eq!(prune(&library.store, false).unwrap(), wanted);
    assert_eq!((fs::read(library.journal()).unwrap(), library.snapshot().exists()), (bytes, false));
    wanted["removed"] = 1.into();
    assert_eq!(prune(&library.store, true).unwrap(), wanted);
    assert_eq!(library.open().ids(), ["cloud", "present", "renamed", "waits"]);
    assert_eq!(prune(&library.store, true).unwrap()["remove"], json!([]));
}

/// Every file would count as gone.
#[test]
fn nothing_is_pruned_while_the_notes_cannot_be_listed() {
    let library = Library::new();
    let recordings = library.store.recordings_dir();
    fs::write(recordings.join("a.m4a"), "sound").unwrap();
    Ledger::with(&library.store, |ledger| ledger.upload("a").and_then(|()| ledger.failed("a", "x"))).unwrap();
    fs::set_permissions(&recordings, fs::Permissions::from_mode(0o000)).unwrap();
    let said = prune(&library.store, true);
    fs::set_permissions(&recordings, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(is_unreadable(said));
    assert_eq!(library.open().ids(), ["a"]);
    check(&library.store).unwrap();
}
