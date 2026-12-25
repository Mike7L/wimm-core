use super::*;
use crate::sync::{code, scan, Summary};
use chrono::Utc;

const ID: &str = "6A03CBEF-1234-5678-9ABC-DEF012345678";
const NOTE: &str = "Wimm_2026-11-11_10-00-00_6A03CBEF.md";

fn library() -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    store.ensure_dirs().unwrap();
    (dir, store)
}

/// A note as the relay saves it: with an id of its own, and no `syncId`.
fn note(store: &Store, name: &str, id: &str) -> PathBuf {
    let file = store.recordings_dir().join(name);
    fs::write(&file, "Seven steps lead to the green gate.").unwrap();
    fs::write(file.with_extension("meta.json"), json!({"recordingId": id}).to_string()).unwrap();
    file
}

fn left(store: &Store) -> Vec<Handoff> {
    let mut files: Vec<PathBuf> = fs::read_dir(folder(store)).into_iter().flatten().map(|entry| entry.unwrap().path()).collect();
    files.sort();
    files.iter().map(|file| serde_json::from_slice(&fs::read(file).unwrap()).unwrap()).collect()
}

fn entry(store: &Store, id: &str) -> Option<Entry> {
    Ledger::with(store, |ledger| Ok(ledger.entry(id).cloned())).unwrap()
}

fn receipt(planned: &Value) -> &str {
    planned["save"]["receipt"].as_str().unwrap_or_else(|| panic!("{planned}"))
}

#[test]
fn a_saved_note_goes_up_once_and_the_app_only_takes_it_over() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    let sidecar = fs::read(file.with_extension("meta.json")).unwrap();
    let now = Utc::now();
    leave(&store, &file).unwrap();
    assert_eq!(left(&store), [Handoff::new(ID, format!("Recordings/{NOTE}"))]);
    assert!(waits_for(&store, ID));

    let planned = plan(&store, &file, None, now).unwrap();
    assert_eq!(planned["save"]["fields"]["texts"]["syncId"], ID);
    assert_eq!(left(&store)[0].change_tag, None, "until the save is through the app has it to send");
    let said = sent(&store, receipt(&planned), Some("tag"), "relay", now).unwrap();
    let line = said["log"][0].as_str().unwrap();
    assert!(line.starts_with(&format!("[CloudSync] uploaded {ID} sent=")) && line.ends_with(" new from=relay"), "{line}");
    assert!(!line.contains("Wimm_"));
    assert_eq!(fs::read(file.with_extension("meta.json")).unwrap(), sidecar);

    // The assistant lost the answer and asks again.
    leave(&store, &file).unwrap();
    assert_eq!(left(&store)[0].change_tag.as_deref(), Some("tag"));
    assert_eq!(plan(&store, &file, None, now).unwrap(), json!({"sent": true}));

    assert_eq!(adopt(&store).unwrap(), 1);
    let known = entry(&store, ID).unwrap();
    assert_eq!((known.status, known.cloud_change_tag.as_deref()), (Status::Uploaded, Some("tag")));
    assert_eq!(known.local_relative_path, format!("Recordings/{NOTE}"));
    assert_eq!(known.updated_at.timestamp(), now.timestamp());
    assert!(!scan::is_edited(&store, Some(&known), &file));
    assert!(!waits_for(&store, ID));
    let asked = scan::Queue { untracked: true, edits: true, capturing: vec![] };
    assert_eq!(scan::queue(&store, &asked, now).unwrap(), json!({"log": []}));
}

#[test]
fn a_note_that_was_not_sent_is_queued() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    let now = Utc::now();
    plan(&store, &file, None, now).unwrap();
    failed(&store, &CloudError { code: Some(code::NETWORK_FAILURE), retry_after: None, text: "offline".into() }, now);
    assert_eq!(throttled_until(&store, now), None);
    let asked = scan::Queue { untracked: false, edits: false, capturing: vec![] };
    scan::queue(&store, &asked, now).unwrap();
    let known = entry(&store, ID).unwrap();
    assert_eq!((known.status, known.cloud_change_tag), (Status::PendingUpload, None));
    // Not the time of now, which would count as a restore.
    assert_eq!(known.updated_at, Time::from(fs::metadata(&file).unwrap().modified().unwrap()));
    assert!(left(&store).is_empty());
}

#[test]
fn a_record_that_is_there_already_is_left_to_the_app() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    let now = Utc::now();
    let summary = Summary { id: ID.into(), updated_at: now.timestamp_millis(), is_deleted: false, tag: Some("other".into()) };
    let head = Head { summary, manifest: None, assets: vec![] };
    assert_eq!(plan(&store, &file, Some(&head), now).unwrap(), json!({"changed": true}));
    assert_eq!(left(&store), [Handoff::new(ID, format!("Recordings/{NOTE}"))]);
}

#[test]
fn what_the_ledger_knows_stays() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    leave(&store, &file).unwrap();
    // Deleted before the app took it over.
    Ledger::with(&store, |ledger| ledger.delete(&[(ID.into(), format!("Recordings/{NOTE}"))], Utc::now())).unwrap();
    let before = entry(&store, ID);
    assert_eq!(adopt(&store).unwrap(), 0);
    assert_eq!(entry(&store, ID), before);
    assert!(left(&store).is_empty());
    // The file is gone, and nobody knows the note.
    leave(&store, &note(&store, "gone.md", "gone")).unwrap();
    fs::remove_file(store.recordings_dir().join("gone.md")).unwrap();
    assert_eq!(adopt(&store).unwrap(), 0);
    assert_eq!(entry(&store, "gone"), None);
    assert!(left(&store).is_empty());
}

#[test]
fn a_ledger_that_cannot_be_written_leaves_the_hand_offs() {
    let (_dir, store) = library();
    leave(&store, &note(&store, NOTE, ID)).unwrap();
    fs::create_dir(store.base_dir().join("sync/state.json.journal.jsonl")).unwrap();
    assert!(adopt(&store).is_err());
    assert_eq!(left(&store).len(), 1);
}

#[test]
fn a_damaged_hand_off_goes_and_an_unreadable_one_stays() {
    use std::os::unix::fs::PermissionsExt;
    let (_dir, store) = library();
    fs::create_dir_all(folder(&store)).unwrap();
    let file = |name: &str| folder(&store).join(name);
    fs::write(file("damaged.json"), "{").unwrap();
    fs::write(file("other.txt"), "{").unwrap();
    fs::write(file("locked.json"), "{}").unwrap();
    fs::set_permissions(file("locked.json"), fs::Permissions::from_mode(0)).unwrap();
    assert_eq!(adopt(&store).unwrap(), 0);
    assert!(!file("damaged.json").exists());
    assert!(file("other.txt").exists() && file("locked.json").exists());
}

/// Written by a build that is not this one: the app and its extensions are replaced together, the files stay.
#[test]
fn the_file_is_the_one_of_older_builds() {
    let (_dir, store) = library();
    note(&store, NOTE, ID);
    fs::create_dir_all(folder(&store)).unwrap();
    let text = format!(
        r#"{{"localModifiedAt":"2026-11-11T10:00:05Z","syncId":"{ID}","relativePath":"Recordings\/{NOTE}","changeTag":"t","uploadedAt":"2026-11-11T10:00:09Z"}}"#
    );
    fs::write(path(&store, ID).unwrap(), &text).unwrap();
    assert_eq!(json!(left(&store)[0]), serde_json::from_str::<Value>(&text).unwrap());
    assert_eq!(json!(Handoff::new("a", "b".into())), json!({"syncId": "a", "relativePath": "b"}));
    adopt(&store).unwrap();
    let known = entry(&store, ID).unwrap();
    assert_eq!(known.updated_at.to_rfc3339(), "2026-11-11T10:00:09+00:00");
    assert_eq!(known.local_modified_at.unwrap().to_rfc3339(), "2026-11-11T10:00:05+00:00");
}

#[test]
fn no_id_leads_out_of_the_folder() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, "../state");
    assert!(leave(&store, &file).is_err());
    assert!(plan(&store, &file, None, Utc::now()).is_err());
    assert!(!waits_for(&store, "../state"));
    assert!(!store.base_dir().join("sync/state.json").exists());
}

#[test]
fn what_cannot_be_sent_leaves_nothing() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    fs::remove_file(&file).unwrap();
    let refused = plan(&store, &file, None, Utc::now()).unwrap_err();
    assert!(!refused.contains("Wimm_"), "{refused}");
    assert!(plan(&store, &note(&store, "thing.zip", "zip"), None, Utc::now()).is_err());
    assert!(left(&store).is_empty());
    let bare = store.recordings_dir().join("bare.txt");
    fs::write(&bare, "no sidecar").unwrap();
    leave(&store, &bare).unwrap();
    assert!(left(&store).is_empty());
}

#[test]
fn the_time_to_wait_holds_for_the_next_extension() {
    let (_dir, store) = library();
    let file = note(&store, NOTE, ID);
    let now = Time::from_timestamp(1_800_000_000, 250_000_000).unwrap();
    failed(&store, &CloudError { code: Some(code::REQUEST_RATE_LIMITED), retry_after: Some(120.0), text: "wait".into() }, now);
    let until = throttled_until(&store, now).unwrap();
    assert_eq!(until, Time::from_timestamp(1_800_000_121, 0).unwrap());
    assert_eq!(fs::read_to_string(throttle_file(&store)).unwrap(), "1800000121");
    // The note is left to the app.
    assert_eq!(plan(&store, &file, None, now).unwrap(), json!({"wait": 121}));
    assert_eq!(left(&store), [Handoff::new(ID, format!("Recordings/{NOTE}"))]);
    assert_eq!(throttled_until(&store, until), None);
    // Longer than CloudKit's waits are ever taken for.
    note_throttle(&store, now + TimeDelta::hours(2));
    assert_eq!(throttled_until(&store, now), None);
    for text in ["", "soon", "nan", "1e300", "-5"] {
        fs::write(throttle_file(&store), text).unwrap();
        assert_eq!(throttled_until(&store, now), None, "{text}");
    }
    fs::write(throttle_file(&store), " 1800000060.5\n").unwrap();
    assert_eq!(throttled_until(&store, now), Time::from_timestamp(1_800_000_060, 500_000_000));
}
