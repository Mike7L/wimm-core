//! One device and what it says to Swift. How two devices and iCloud go together is in `download/tests.rs`.
use std::fs;
use std::os::unix::fs::PermissionsExt;

use super::*;
use crate::sidecar;
use crate::sync::{code, local};
use crate::trash_files::{self, to_trash};

const NOTE: &str = "Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a";
const OTHER: &str = "Wimm_2026-11-11_10-00-01_BBBBBBBB.md";

fn at(seconds: i64) -> Time {
    DateTime::from_timestamp(1_800_000_000 + seconds, 0).unwrap()
}

struct Library {
    store: Store,
    _dir: tempfile::TempDir,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        Library { store, _dir: dir }
    }

    fn write(&self, name: &str, text: &str, seconds: i64) -> PathBuf {
        let file = self.store.recordings_dir().join(name);
        fs::write(&file, text).unwrap();
        fs::File::open(&file).unwrap().set_modified(at(seconds).into()).unwrap();
        file
    }

    fn note(&self, name: &str, id: &str) -> PathBuf {
        let file = self.write(name, "audio", -100);
        sidecar::upsert(&sidecar_path(&file), json!({"syncId":id}).as_object().unwrap().clone()).unwrap();
        file
    }

    fn queue(&self, id: &str, name: &str, seconds: i64) {
        let queued = [(id.to_string(), format!("Recordings/{name}"), at(seconds))];
        Ledger::with(&self.store, |ledger| ledger.enqueue(&queued, &[])).unwrap();
    }

    fn put(&self, entry: Entry) {
        Ledger::with(&self.store, |ledger| ledger.downloaded(entry)).unwrap();
    }

    fn entry(&self, id: &str) -> Entry {
        Ledger::with(&self.store, |ledger| Ok(ledger.entry(id).unwrap().clone())).unwrap()
    }

    fn save(&self, id: &str, head: Option<&Head>, seconds: i64) -> Value {
        let answer = plan(&self.store, id, head, at(seconds)).unwrap();
        assert!(answer["save"].is_object(), "{answer}");
        answer["save"].clone()
    }

    fn ready(&self, id: &str) -> Value {
        ready(&self.store, id, &[]).unwrap()
    }
}

/// The record as it is after `save`.
fn head(save: &Value, id: &str, tag: &str) -> Head {
    let count = save["fields"]["numbers"]["assetCount"].as_u64().unwrap_or(0);
    let paths: Vec<&Value> = (0..count).map(|index| &save["fields"]["texts"][format!("asset{index}RelativePath")]).collect();
    let summary = json!({
        "id":id, "updated_at":save["fields"]["times"]["updatedAt"], "is_deleted":save["fields"]["numbers"]["isDeleted"] == 1, "tag":tag,
    });
    serde_json::from_value(json!({"summary":summary, "manifest":save["fields"]["texts"]["manifestJSON"], "assets":paths})).unwrap()
}

fn error(code: Option<i64>, retry_after: Option<f64>) -> CloudError {
    CloudError { code, retry_after, text: "invented".into() }
}

fn lines(answer: &Value) -> Vec<&str> {
    answer["log"].as_array().unwrap().iter().map(|line| line.as_str().unwrap()).collect()
}

fn listed(role: Role, name: &str) -> Listed {
    Listed { role, relative_path: format!("Recordings/{name}"), file_name: name.into(), byte_size: 1, modified_at: at(0) }
}

// MARK: - The record

#[test]
fn every_version_is_later_than_the_one_it_replaces() {
    assert_eq!(stamp(at(0) + TimeDelta::milliseconds(700), None), at(0));
    assert_eq!(stamp(at(0), Some(at(-60))), at(0));
    assert_eq!(stamp(at(0), Some(at(0))), at(1));
    assert_eq!(stamp(at(0), Some(at(3600))), at(3601));
}

#[test]
fn a_line_names_what_was_transferred() {
    let line = |verb, files: &[(Role, u64)], millis, extra| {
        transfer_line(verb, "ABC-123", files, 1, at(0).timestamp_millis(), at(0) + TimeDelta::milliseconds(millis), extra)
    };
    assert_eq!(
        line("downloaded", &[(Role::Primary, 2_750_000), (Role::Metadata, 4_000)], 3240, "lag=245"),
        "[CloudSync] downloaded ABC-123 sent=sidecar+original files=2 bytes=2754000 skipped=1 seconds=3.2 lag=245"
    );
    assert_eq!(
        line("uploaded", &[(Role::Metadata, 900)], 400, "update"),
        "[CloudSync] uploaded ABC-123 sent=sidecar files=1 bytes=900 skipped=1 seconds=0.4 update"
    );
    assert_eq!(
        line("uploaded", &[(Role::Screenshot, 1), (Role::Screenshot, 2)], -5, "new"),
        "[CloudSync] uploaded ABC-123 sent=screenshot×2 files=2 bytes=3 skipped=1 seconds=0.0 new"
    );
    assert!(line("uploaded", &[], 0, "update").contains("sent=none files=0 bytes=0"));
}

#[test]
fn a_new_note_gets_every_field() {
    let library = Library::new();
    library.note(NOTE, "ID");
    library.queue("ID", NOTE, 0);
    let save = library.save("ID", None, 5);
    let (texts, numbers) = (&save["fields"]["texts"], &save["fields"]["numbers"]);
    assert_eq!((&texts["syncId"], &texts["prefix"]), (&json!("ID"), &json!("Wimm_2026-11-11_10-00-00_AAAAAAAA")));
    assert_eq!(numbers, &json!({"schemaVersion":1, "isDeleted":0, "assetCount":2, "assetTruncated":0}));
    assert_eq!(save["fields"]["times"]["updatedAt"], at(5).timestamp_millis());
    assert_eq!((&texts["asset0Role"], &texts["asset0Name"]), (&json!("primary"), &json!(NOTE)));
    assert_eq!(texts["asset1Role"], "metadata");
    assert_eq!(save["assets"].as_array().unwrap().len(), 2);
    let manifest = texts["manifestJSON"].as_str().unwrap();
    assert!(manifest.contains("Recordings\\/"));
    assert_eq!(serde_json::from_str::<Manifest>(manifest).unwrap().files.len(), 2);

    let answer = sent(&library.store, save["receipt"].as_str().unwrap(), Some("t1"), at(7)).unwrap();
    assert!(lines(&answer)[0].ends_with("skipped=0 seconds=2.0 new"), "{answer}");
    let entry = library.entry("ID");
    assert_eq!((entry.status, entry.cloud_change_tag.as_deref(), entry.updated_at), (Status::Uploaded, Some("t1"), at(5)));
    assert_eq!(plan(&library.store, "ID", None, at(8)).unwrap(), json!({"nothing":true, "log":[]}));
}

/// Also after an upload whose answer was lost: the recording is there already.
#[test]
fn a_recording_does_not_go_up_again_with_its_sidecar() {
    let library = Library::new();
    library.note(NOTE, "ID");
    library.queue("ID", NOTE, 0);
    let first = library.save("ID", None, 5);
    let there = head(&first, "ID", "t1");
    sent(&library.store, first["receipt"].as_str().unwrap(), Some("t1"), at(5)).unwrap();
    library.queue("ID", NOTE, 10);
    let second = library.save("ID", Some(&there), 5);
    assert_eq!(second["assets"].as_array().unwrap().len(), 1);
    assert_eq!(second["assets"][0]["key"], "asset1");
    assert_eq!(second["fields"]["texts"].get("asset0Role"), None);
    assert_eq!(second["fields"]["numbers"]["assetCount"], 2);
    assert_eq!(second["fields"]["times"]["updatedAt"], at(6).timestamp_millis());
    let answer = sent(&library.store, second["receipt"].as_str().unwrap(), Some("t2"), at(6)).unwrap();
    assert!(lines(&answer)[0].contains("sent=sidecar files=1") && lines(&answer)[0].contains("skipped=1"), "{answer}");
    assert!(lines(&answer)[0].ends_with("update"));

    // In another place of the record it is another file, and a changed one goes too.
    library.queue("ID", NOTE, 20);
    let mut moved = there.clone();
    moved.summary.tag = Some("t2".into());
    moved.assets.swap(0, 1);
    assert_eq!(library.save("ID", Some(&moved), 20)["assets"].as_array().unwrap().len(), 2);
    moved.assets.swap(0, 1);
    library.write(NOTE, "longer audio", -100);
    assert_eq!(library.save("ID", Some(&moved), 20)["assets"].as_array().unwrap().len(), 2);
}

#[test]
fn nothing_is_saved_over_a_version_that_was_not_taken_in() {
    let library = Library::new();
    let file = library.note(NOTE, "ID");
    library.queue("ID", NOTE, 0);
    let first = library.save("ID", None, 5);
    sent(&library.store, first["receipt"].as_str().unwrap(), Some("t1"), at(5)).unwrap();
    library.queue("ID", NOTE, 10);
    let mut there = head(&first, "ID", "t2");
    there.summary.updated_at += 60_000;
    let answer = plan(&library.store, "ID", Some(&there), at(11)).unwrap();
    assert_eq!(answer["changed"], json!(there.summary));
    assert_eq!(lines(&answer), ["[CloudSync] ID changed in iCloud: merging before the upload"]);
    // An extension that takes the note for a new one meets the same.
    let planned = save_plan(&library.store, &file, None, Some(&there), at(11));
    assert!(matches!(planned, Ok(Planned::Changed(summary)) if summary == there.summary));
}

#[test]
fn a_record_takes_the_files_that_matter_most() {
    let few = [listed(Role::Other, "o"), listed(Role::Primary, "p")];
    assert_eq!(prioritized(&few), [0, 1]);
    let mut many: Vec<Listed> = (0..60).map(|index| listed(Role::Attachment, &index.to_string())).collect();
    many.push(listed(Role::Screenshot, "s"));
    many.push(listed(Role::Metadata, "m"));
    many.push(listed(Role::Primary, "p"));
    let kept = prioritized(&many);
    assert_eq!((kept.len(), &kept[..4]), (MOST_ASSETS, &[62, 61, 60, 0][..]));
}

#[test]
fn a_file_is_the_same_by_its_size_and_whole_seconds() {
    let old = [listed(Role::Primary, "p"), listed(Role::Metadata, "m")];
    let later = Listed { modified_at: at(0) + TimeDelta::milliseconds(400), ..old[0].clone() };
    assert!(is_unchanged(&later, &old));
    assert!(!is_unchanged(&Listed { byte_size: 2, ..old[0].clone() }, &old));
    assert!(!is_unchanged(&Listed { modified_at: at(1), ..old[0].clone() }, &old));
    assert!(!is_unchanged(&old[1], &old), "the sidecar always goes");
    assert!(!is_unchanged(&listed(Role::Primary, "new"), &old));
}

/// Swift would give it a new id, and so a second record.
#[test]
fn a_note_without_its_sidecar_keeps_its_record() {
    let library = Library::new();
    let file = library.write(NOTE, "audio", 0);
    library.queue("ID", NOTE, 0);
    assert_eq!(library.save("ID", None, 5)["fields"]["texts"]["syncId"], "ID");
    assert_eq!(meta::id_of(&file).as_deref(), Some("ID"));
    let other = Entry::new("X", &format!("Recordings/{NOTE}"), Status::PendingUpload, at(0));
    assert!(matches!(save_plan(&library.store, &file, Some(&other), None, at(5)), Err(Unbuilt::NotSaved(_))));
}

#[test]
fn a_note_that_cannot_be_read_says_why_in_the_ledger() {
    let library = Library::new();
    library.queue("ID", NOTE, 0);
    let answer = plan(&library.store, "ID", None, at(5)).unwrap();
    assert_eq!(answer["nothing"], true);
    assert!(lines(&answer)[0].starts_with("[CloudSync] upload ID failed (retry 0): "));
    assert!(!lines(&answer)[0].contains("AAAAAAAA"), "no file names in the log");
    let entry = library.entry("ID");
    assert_eq!((entry.status, entry.retry_count, entry.is_missing_file()), (Status::Failed, 1, true));
}

// MARK: - A pass

#[test]
fn new_notes_go_first_and_failed_ones_last() {
    let library = Library::new();
    for (id, seconds) in [("OLD", 1), ("NEW", 9), ("FAILED", 20), ("DONE", 5)] {
        library.queue(id, &format!("{id}.m4a"), seconds);
    }
    failed(&library.store, "FAILED", Step::Note, &error(None, None), at(21)).unwrap();
    library.put(Entry::new("DONE", "Recordings/DONE.m4a", Status::Uploaded, at(5)));
    let gone = [("LATER", 40), ("FIRST", 30)];
    for (id, seconds) in gone {
        Ledger::with(&library.store, |ledger| ledger.delete(&[(id.into(), format!("Recordings/{id}.m4a"))], at(seconds))).unwrap();
    }
    let answer = outbox(&library.store, at(50)).unwrap();
    assert_eq!(answer, json!({"wait":null, "deletes":["FIRST", "LATER"], "notes":["NEW", "OLD", "FAILED"], "log":[]}));

    handoff::note_throttle(&library.store, at(80));
    let answer = outbox(&library.store, at(50)).unwrap();
    assert_eq!((&answer["wait"], &answer["deletes"], &answer["notes"]), (&json!(30), &json!([]), &json!([])));
    assert_eq!(lines(&answer), ["[CloudSync] upload pass skipped: CloudKit asked to retry in 30 s"]);
    assert_eq!(outbox(&library.store, at(81)).unwrap()["wait"], Value::Null);
}

#[test]
fn a_note_goes_up_when_it_is_whole_and_its_own() {
    let library = Library::new();
    library.note(NOTE, "ID");
    assert_eq!(library.ready("ID"), json!({"is_ready":false, "log":[]}), "nothing waits");
    library.queue("ID", NOTE, 0);
    assert_eq!(library.ready("ID"), json!({"is_ready":true, "log":[]}));
    assert_eq!(ready(&library.store, "ID", &[NOTE.into()]).unwrap()["is_ready"], false);
    library.queue("X", NOTE, 0);
    assert_eq!(library.ready("X")["is_ready"], false, "the sidecar names another record");
    // An old ledger can name a place in Trash.
    let trashed = library.store.trash_dir().join(NOTE);
    fs::write(&trashed, "audio").unwrap();
    library.put(Entry::new("T", &library.store.relative_path(&trashed), Status::PendingUpload, at(0)));
    assert_eq!(library.ready("T")["is_ready"], false);
}

#[test]
fn the_ledger_follows_a_note_that_has_another_name() {
    let library = Library::new();
    library.note(NOTE, "ID");
    library.queue("ID", "Wimm_2026-11-11_10-00-00_AAAAAAAA.wav", 0);
    assert_eq!(library.ready("ID")["is_ready"], true);
    assert_eq!(library.entry("ID").local_relative_path, format!("Recordings/{NOTE}"));
}

#[test]
fn a_file_that_is_gone_is_told_of_once() {
    let library = Library::new();
    library.queue("LOST", NOTE, 0);
    let answer = library.ready("LOST");
    assert_eq!(answer["is_ready"], false);
    assert!(lines(&answer)[0].starts_with("[CloudSync] upload LOST: file gone before it reached iCloud"));
    assert!(library.entry("LOST").is_missing_file());
    assert_eq!(library.ready("LOST"), json!({"is_ready":false, "log":[]}));
    // Back again, it goes up.
    library.note(NOTE, "LOST");
    assert_eq!(library.ready("LOST")["is_ready"], true);

    let known = Entry::new("KNOWN", &format!("Recordings/{OTHER}"), Status::PendingUpload, at(0));
    library.put(Entry { cloud_change_tag: Some("t".into()), ..known });
    let answer = library.ready("KNOWN");
    assert_eq!(lines(&answer), ["[CloudSync] KNOWN is gone locally, already in iCloud: stopped retrying"]);
    assert_eq!(library.entry("KNOWN").status, Status::Uploaded);
}

// MARK: - Trouble

#[test]
fn a_full_icloud_ends_the_pass_but_not_for_deletions() {
    let library = Library::new();
    library.queue("ID", NOTE, 0);
    let full = error(Some(code::QUOTA_EXCEEDED), None);
    let answer = failed(&library.store, "ID", Step::Note, &full, at(1)).unwrap();
    assert_eq!((&answer["stops"], &answer["awaits_network"]), (&json!(true), &json!(false)));
    assert_eq!(lines(&answer), ["[CloudSync] iCloud storage is full (Quota Exceeded): 1 note(s) wait, first ID"]);
    Ledger::with(&library.store, |ledger| ledger.delete(&[("ID".into(), format!("Recordings/{NOTE}"))], at(2))).unwrap();
    let answer = failed(&library.store, "ID", Step::Delete, &full, at(3)).unwrap();
    assert_eq!(answer["stops"], false);
    assert_eq!(lines(&answer), ["[CloudSync] tombstone ID failed: invented"]);
    assert_eq!(library.entry("ID").status, Status::PendingDelete);
}

#[test]
fn a_throttle_or_a_lost_network_ends_the_pass() {
    let library = Library::new();
    library.queue("ID", NOTE, 0);
    let answer = failed(&library.store, "ID", Step::Note, &error(Some(code::ZONE_BUSY), Some(12.2)), at(1)).unwrap();
    assert_eq!((&answer["stops"], &answer["awaits_network"]), (&json!(true), &json!(false)));
    assert_eq!(lines(&answer), [
        "[CloudSync] upload ID failed (retry 0): invented",
        "[CloudSync] upload pass stopped: CloudKit throttled or network lost; 1 note(s) in the queue wait, retry after 13 s",
    ]);
    assert!(handoff::throttled_until(&library.store, at(2)).is_some());
    let answer = failed(&library.store, "ID", Step::Delete, &error(Some(code::NETWORK_FAILURE), None), at(3)).unwrap();
    assert_eq!((&answer["stops"], &answer["awaits_network"]), (&json!(true), &json!(true)));
    let answer = failed(&library.store, "ID", Step::Note, &error(None, Some(5.0)), at(4)).unwrap();
    assert_eq!(answer["stops"], false);
}

#[test]
fn a_failure_that_repeats_is_told_of_less_and_less() {
    let library = Library::new();
    library.queue("ID", NOTE, 0);
    let told: Vec<usize> = (0..20)
        .filter(|_| !lines(&failed(&library.store, "ID", Step::Note, &error(None, None), at(1)).unwrap()).is_empty())
        .collect();
    assert_eq!(told, [0, 1, 2, 4, 8, 16]);
    assert_eq!(library.entry("ID").retry_count, 20);
}

#[test]
fn a_receipt_of_another_build_is_refused() {
    let library = Library::new();
    assert!(sent(&library.store, "{}", None, at(0)).is_err());
    assert!(delete_sent(&library.store, "no").is_err());
}

// MARK: - Deletions

#[test]
fn a_deletion_is_dated_when_it_goes_up() {
    let library = Library::new();
    library.queue("ID", NOTE, 0);
    assert_eq!(delete_plan(&library.store, "ID", None, at(1)).unwrap()["nothing"], true, "not deleted");
    Ledger::with(&library.store, |ledger| ledger.delete(&[("ID".into(), format!("Recordings/{NOTE}"))], at(10))).unwrap();
    let save = delete_plan(&library.store, "ID", None, at(500)).unwrap()["save"].clone();
    let millis = at(500).timestamp_millis();
    let fields = json!({"texts":{"syncId":"ID"}, "numbers":{"isDeleted":1, "schemaVersion":1}, "times":{"updatedAt":millis}});
    assert_eq!((&save["fields"], &save["assets"]), (&fields, &json!([])));
    delete_sent(&library.store, save["receipt"].as_str().unwrap()).unwrap();
    let entry = library.entry("ID");
    assert_eq!((entry.status, entry.updated_at, entry.cloud_change_tag), (Status::Uploaded, at(500), None));
}

#[test]
fn a_deletion_looks_at_a_version_that_it_has_not_seen() {
    let library = Library::new();
    library.note(NOTE, "ID");
    library.queue("ID", NOTE, 0);
    let save = library.save("ID", None, 5);
    let mut there = head(&save, "ID", "t1");
    sent(&library.store, save["receipt"].as_str().unwrap(), Some("t1"), at(5)).unwrap();
    Ledger::with(&library.store, |ledger| ledger.delete(&[("ID".into(), format!("Recordings/{NOTE}"))], at(10))).unwrap();
    assert!(delete_plan(&library.store, "ID", Some(&there), at(20)).unwrap()["save"].is_object());
    // Older than the deletion, and yet not known here.
    there.summary = Summary { tag: Some("t2".into()), updated_at: at(8).timestamp_millis(), ..there.summary };
    let answer = delete_plan(&library.store, "ID", Some(&there), at(20)).unwrap();
    assert_eq!(answer["changed"], json!(there.summary));
    there.summary.is_deleted = true;
    assert!(delete_plan(&library.store, "ID", Some(&there), at(20)).unwrap()["save"].is_object());
}

#[test]
fn only_a_note_that_icloud_may_have_is_deleted_there() {
    let library = Library::new();
    library.write(NOTE, "audio", 0);
    let name = to_trash(&library.store, NOTE, local(at(1))).unwrap();
    assert!(!trashed(&library.store, &name, &format!("Recordings/{NOTE}"), at(1)).unwrap());
    assert!(outbox(&library.store, at(2)).unwrap()["deletes"].as_array().unwrap().is_empty());

    library.note(OTHER, "ID");
    let name = to_trash(&library.store, OTHER, local(at(1))).unwrap();
    assert!(trashed(&library.store, &name, &format!("Recordings/{OTHER}"), at(1)).unwrap());
    let entry = library.entry("ID");
    assert_eq!((entry.status, entry.local_relative_path), (Status::PendingDelete, format!("Recordings/{OTHER}")));
}

/// Otherwise the note would be gone here and stay on the user's other devices, and nobody would know.
#[test]
fn a_note_stays_while_another_program_holds_the_ledger() {
    let library = Library::new();
    let file = library.note(OTHER, "ID");
    let lock = library.store.base_dir().join("sync/state.lock");
    fs::create_dir_all(lock.parent().unwrap()).unwrap();
    let held = fs::File::create(&lock).unwrap();
    held.try_lock().unwrap();
    let moved = super::super::ops::to_trash(&library.store, OTHER, true, local(at(1)));
    assert_eq!(moved, Err(crate::trash_files::Refusal::Stuck(OTHER.into())));
    assert!(file.exists());
    drop(held);
    let moved = super::super::ops::to_trash(&library.store, OTHER, true, local(at(1))).unwrap();
    assert_eq!(moved["cloud"], "queued");
    assert!(!file.exists());
}

#[test]
fn a_note_from_the_trash_goes_up_again() {
    let library = Library::new();
    let file = library.note(OTHER, "ID");
    let name = to_trash(&library.store, OTHER, local(at(1))).unwrap();
    trashed(&library.store, &name, &format!("Recordings/{OTHER}"), at(1)).unwrap();
    let name = trash_files::restore(&library.store, &name).unwrap();
    assert!(restored(&library.store, &name, at(1)).unwrap());
    let entry = library.entry("ID");
    assert_eq!((entry.status, entry.updated_at), (Status::PendingUpload, at(3)), "later than its deletion");
    assert_eq!(sidecar::read(&sidecar_path(&file)).unwrap()["restoredAt"], iso8601(at(1)));

    library.write(NOTE, "audio", 0);
    assert!(!restored(&library.store, NOTE, at(1)).unwrap(), "never synced");
}

/// The note is back all the same; only the word for the other devices is missing.
#[test]
fn a_restore_that_cannot_be_written_down_still_goes_up() {
    let library = Library::new();
    library.note(NOTE, "ID");
    let folder = library.store.recordings_dir();
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o500)).unwrap();
    let is_queued = restored(&library.store, NOTE, at(1));
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(is_queued.unwrap());
    assert_eq!(library.entry("ID").status, Status::PendingUpload);
}

/// Another device has the same recording under a name whose accent it spells differently.
#[test]
fn a_recording_does_not_go_up_again_for_the_spelling_of_its_name() {
    let library = Library::new();
    library.note("Отчёт.m4a", "ID");
    library.queue("ID", "Отчёт.m4a", 0);
    let save = library.save("ID", None, 5);
    let mut there = head(&save, "ID", "t1");
    sent(&library.store, save["receipt"].as_str().unwrap(), Some("t1"), at(5)).unwrap();
    library.queue("ID", "Отчёт.m4a", 6);
    let respelled = |text: &String| text.replace('ё', "е\u{308}");
    there.manifest = there.manifest.as_ref().map(respelled);
    there.assets = there.assets.iter().map(|path| path.as_ref().map(respelled)).collect();
    let save = library.save("ID", Some(&there), 10);
    let keys: Vec<&Value> = save["assets"].as_array().unwrap().iter().map(|asset| &asset["key"]).collect();
    assert_eq!(keys, ["asset1"], "only the sidecar");
}

/// The clock of the device that deleted the note first is ahead of this one.
#[test]
fn a_restore_goes_over_a_deletion_that_is_dated_ahead() {
    let library = Library::new();
    library.note(NOTE, "ID");
    library.put(Entry { cloud_change_tag: Some("t1".into()), ..Entry::new("ID", &format!("Recordings/{NOTE}"), Status::Uploaded, at(0)) });
    let name = to_trash(&library.store, NOTE, local(at(10))).unwrap();
    assert!(trashed(&library.store, &name, &format!("Recordings/{NOTE}"), at(10)).unwrap());
    let summary = |seconds: i64, tag: &str| Summary {
        id: "ID".into(), updated_at: at(seconds).timestamp_millis(), is_deleted: true, tag: Some(tag.into()),
    };
    let theirs = Head { summary: summary(1000, "t2"), manifest: None, assets: vec![] };
    let save = delete_plan(&library.store, "ID", Some(&theirs), at(20)).unwrap()["save"].clone();
    assert_eq!(save["fields"]["times"]["updatedAt"], at(1001).timestamp_millis());
    delete_sent(&library.store, save["receipt"].as_str().unwrap()).unwrap();
    let name = trash_files::restore(&library.store, &name).unwrap();
    assert!(restored(&library.store, &name, at(30)).unwrap());
    // The upload meets this device's own deletion, and must not follow it.
    crate::sync::download::receive(&library.store, &summary(1001, "t3"), at(31)).unwrap();
    assert!(library.store.recordings_dir().join(NOTE).exists());
    assert_eq!(library.entry("ID").status, Status::PendingUpload);
}

/// The version was taken in here, but its date is ahead of this clock.
#[test]
fn a_deletion_does_not_wait_for_the_clock() {
    let library = Library::new();
    library.put(Entry { cloud_change_tag: Some("t1".into()), ..Entry::new("ID", &format!("Recordings/{NOTE}"), Status::Uploaded, at(0)) });
    Ledger::with(&library.store, |ledger| ledger.delete(&[("ID".into(), format!("Recordings/{NOTE}"))], at(10))).unwrap();
    let summary = Summary { id: "ID".into(), updated_at: at(1000).timestamp_millis(), is_deleted: false, tag: Some("t1".into()) };
    let theirs = Head { summary, manifest: None, assets: vec![] };
    let answer = delete_plan(&library.store, "ID", Some(&theirs), at(20)).unwrap();
    assert_eq!(answer["save"]["fields"]["times"]["updatedAt"], at(1001).timestamp_millis());
}
