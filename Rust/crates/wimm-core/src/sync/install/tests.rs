//! A record of invented notes put into a library of its own.
use super::super::local_version;
use super::*;
use chrono::{TimeDelta, TimeZone, Utc};

const ID: &str = "6A03CBEF-1234-5678-9ABC-DEF012345678";
const BASE: &str = "Wimm_2026-11-11_10-00-00_6A03CBEF";

fn at(seconds: i64) -> Time {
    Utc.with_ymd_and_hms(2026, 11, 11, 10, 0, 0).unwrap() + TimeDelta::seconds(seconds)
}

struct Library {
    dir: tempfile::TempDir,
    store: Store,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path().join("library"));
        store.ensure_dirs().unwrap();
        Library { dir, store }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.store.recordings_dir().join(name)
    }

    fn write(&self, name: &str, text: &str, seconds: i64) -> PathBuf {
        let file = self.path(name);
        fs::write(&file, text).unwrap();
        File::open(&file).unwrap().set_modified(at(seconds).into()).unwrap();
        file
    }

    fn text(&self, name: &str) -> String {
        fs::read_to_string(self.path(name)).unwrap()
    }

    fn meta(&self, name: &str) -> Value {
        serde_json::from_str(&self.text(name)).unwrap()
    }

    fn names(&self) -> Vec<String> {
        let entries = fs::read_dir(self.store.recordings_dir()).unwrap();
        let mut names: Vec<String> = entries.map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        names
    }

    fn kept(&self, name: &str) -> Vec<String> {
        history::versions(&self.store, name).into_iter().map(|version| version.text).collect()
    }

    /// A record of these files: role, name, text, and when they were written.
    fn record(&self, prefix: &str, files: &[(Role, &str, &str, i64)]) -> Arrived {
        let folder = self.dir.path().join(Uuid::new_v4().to_string());
        fs::create_dir(&folder).unwrap();
        let files: Vec<(Listed, PathBuf)> = files.iter().enumerate().map(|(index, (role, name, text, seconds))| {
            let source = folder.join(index.to_string());
            fs::write(&source, text).unwrap();
            fs::set_permissions(&source, fs::Permissions::from_mode(0o400)).unwrap();
            let listed = Listed {
                role: *role, relative_path: format!("Recordings/{name}"), file_name: name.to_string(),
                byte_size: text.len() as u64, modified_at: at(*seconds),
            };
            (listed, source)
        }).collect();
        let manifest = Manifest {
            sync_id: ID.into(), filename_prefix: prefix.into(), created_at: at(-3600), updated_at: at(1000),
            origin_device_id: "other".into(), schema_version: 1, files: files.iter().map(|file| file.0.clone()).collect(),
            is_deleted: false,
        };
        Arrived { manifest, files }
    }

    fn install(&self, arrived: &Arrived, existing: Option<&Path>) -> Result<Installed, String> {
        install(&self.store, arrived, existing, false, at(2000))
    }
}

/// The typed note `BASE`, here since `mine.1` and in the record since second 100, each with its card.
fn typed(mine: (&str, i64), theirs: &str) -> (Library, PathBuf, Arrived) {
    let library = Library::new();
    let card = |text: &str, seconds: i64| {
        json!({"syncId":ID, "noteCard":{"refined_text":text, "refined_edited_at":at(seconds).timestamp() - 978_307_200}}).to_string()
    };
    let file = library.write(&format!("{BASE}.md"), mine.0, mine.1);
    library.write(&format!("{BASE}.meta.json"), &card(mine.0, mine.1), mine.1);
    let arrived = library.record(BASE, &[
        (Role::Primary, &format!("{BASE}.md"), theirs, 100),
        (Role::Metadata, &format!("{BASE}.meta.json"), &card(theirs, 100), 100),
    ]);
    (library, file, arrived)
}

#[test]
fn a_new_note_arrives_with_its_dates_and_its_id() {
    let library = Library::new();
    let (audio, meta) = (format!("{BASE}.m4a"), format!("{BASE}.meta.json"));
    let arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 7), (Role::Metadata, &meta, r#"{"title":"т"}"#, 8)]);
    let installed = library.install(&arrived, None).unwrap();
    assert_eq!((&installed.file, installed.kept_local, installed.log.len()), (&library.path(&audio), false, 0));
    assert_eq!(installed.version, local_version(&installed.file));
    assert_eq!(library.names(), [audio.clone(), meta.clone()]);
    let there = fs::metadata(&installed.file).unwrap();
    assert_eq!((Time::from(there.modified().unwrap()), Time::from(there.created().unwrap())), (at(7), at(-3600)));
    assert_eq!(there.permissions().mode() & 0o777, 0o644);
    assert_eq!(library.meta(&meta), json!({"title":"т", "syncId":ID, "recordingId":ID, "syncUpdatedAt":"2026-11-11T10:16:40.000Z"}));
    // The same record once more writes nothing into the sidecar.
    let before = fs::metadata(library.path(&meta)).unwrap().modified().unwrap();
    library.install(&arrived, Some(&installed.file)).unwrap();
    assert_eq!(fs::metadata(library.path(&meta)).unwrap().modified().unwrap(), before);
}

#[test]
fn a_file_is_fetched_only_if_it_is_not_here() {
    let library = Library::new();
    let arrived = library.record("Rec_A", &[
        (Role::Primary, "Rec_A.m4a", "audio", 100), (Role::Metadata, "Rec_A.meta.json", "{}", 100), (Role::Primary, "Rec_A.md", "17", 100),
    ]);
    let is_here = |index: usize, existing: &Path| reusable(Some(existing), &arrived.manifest, &arrived.manifest.files[index]);
    let audio = library.write("Rec_B.m4a", "AUDIO", 100);
    library.write("Rec_B.meta.json", "{}", 100);
    assert!(is_here(0, &audio) && !is_here(1, &audio));
    library.write("Rec_B.m4a", "AUDIO", 900);
    assert!(is_here(0, &audio));
    library.write("Rec_B.m4a", "AUDIO", 99);
    assert!(!is_here(0, &audio));
    library.write("Rec_B.m4a", "longer", 100);
    assert!(!is_here(0, &audio));
    // The same length does not make a typed text the same.
    let text = library.write("Rec_B.md", "18", 100);
    assert!(is_here(2, &text));
    library.write("Rec_B.md", "18", 101);
    assert!(!is_here(2, &text));
    assert!(!reusable(None, &arrived.manifest, &arrived.manifest.files[0]));
    assert!(!is_here(0, &library.path("gone.m4a")));
}

#[test]
fn the_later_text_is_shown_and_the_other_is_kept() {
    for (my_time, shown, lost) in [(60, "theirs", "mine"), (100, "theirs", "mine"), (140, "mine", "theirs")] {
        let (library, file, arrived) = typed(("mine", my_time), "theirs");
        let installed = library.install(&arrived, Some(&file)).unwrap();
        assert_eq!(installed.kept_local, shown == "mine");
        assert_eq!(fs::read_to_string(&file).unwrap(), shown);
        assert_eq!(library.meta(&format!("{BASE}.meta.json"))["noteCard"]["refined_text"], shown);
        assert_eq!(library.kept(&format!("{BASE}.md")), [lost]);
        let modified = Time::from(fs::metadata(&file).unwrap().modified().unwrap());
        assert_eq!(modified, at(if shown == "mine" { my_time } else { 100 }));
        assert_eq!(library.names().len(), 2);
    }
}

#[test]
fn nothing_is_replaced_when_the_text_cannot_be_kept() {
    let (library, file, arrived) = typed(("mine", 60), "theirs");
    let sidecar = library.text(&format!("{BASE}.meta.json"));
    let block = library.store.base_dir().join("NoteHistory");
    fs::write(&block, "x").unwrap();
    assert!(library.install(&arrived, Some(&file)).is_err());
    assert_eq!((fs::read_to_string(&file).unwrap().as_str(), library.text(&format!("{BASE}.meta.json"))), ("mine", sidecar));
    assert_eq!(library.names().len(), 2);
    fs::remove_file(block).unwrap();
    library.install(&arrived, Some(&file)).unwrap();
    assert_eq!((library.text(&format!("{BASE}.md")).as_str(), library.kept(&format!("{BASE}.md"))), ("theirs", vec!["mine".into()]));
}

#[test]
fn a_damaged_sidecar_on_either_side_changes_nothing() {
    for damaged in ["not json", "[1]"] {
        let (library, file, mut arrived) = typed(("mine", 60), "theirs");
        let source = library.dir.path().join("damaged");
        fs::write(&source, damaged).unwrap();
        arrived.files[1].1 = source;
        assert!(library.install(&arrived, Some(&file)).unwrap_err().contains("not a JSON object"));
        assert_eq!(fs::read_to_string(&file).unwrap(), "mine");

        let (library, file, arrived) = typed(("mine", 60), "theirs");
        library.write(&format!("{BASE}.meta.json"), damaged, 60);
        assert!(library.install(&arrived, Some(&file)).unwrap_err().contains("cannot be read"));
        assert_eq!((fs::read_to_string(&file).unwrap().as_str(), library.text(&format!("{BASE}.meta.json")).as_str()), ("mine", damaged));
    }
}

/// Stopped after the sidecar was written and before the file or the ledger: the same record comes again.
#[test]
fn an_install_that_stopped_halfway_is_made_again() {
    let (library, file, arrived) = typed(("mine", 60), "theirs");
    library.install(&arrived, Some(&file)).unwrap();
    library.write(&format!("{BASE}.md"), "mine", 60);
    let again = library.install(&arrived, Some(&file)).unwrap();
    assert!(!again.kept_local);
    assert_eq!((fs::read_to_string(&file).unwrap().as_str(), library.kept(&format!("{BASE}.md"))), ("theirs", vec!["mine".into()]));
}

#[test]
fn a_record_without_its_primary_file_is_refused() {
    let library = Library::new();
    let (audio, meta) = (format!("{BASE}.m4a"), format!("{BASE}.meta.json"));
    let mut arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 1), (Role::Metadata, &meta, "{}", 1)]);
    arrived.files.remove(0);
    assert!(library.install(&arrived, None).unwrap_err().contains("did not come"));
    arrived.manifest.files.remove(0);
    assert!(library.install(&arrived, None).unwrap_err().contains("no primary file"));
    let arrived = library.record("../x", &[(Role::Primary, "../x.m4a", "audio", 1)]);
    assert!(library.install(&arrived, None).unwrap_err().contains("plain file name"));
    assert_eq!(library.names(), [""; 0]);
    // It is here and was not fetched: only the sidecar is merged.
    let file = library.write(&audio, "audio", 1);
    let mut arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 1), (Role::Metadata, &meta, r#"{"title":"t"}"#, 1)]);
    arrived.files.remove(0);
    library.install(&arrived, Some(&file)).unwrap();
    assert_eq!((library.text(&audio).as_str(), &library.meta(&meta)["title"]), ("audio", &json!("t")));
}

#[test]
fn unsafe_names_and_names_of_the_notes_own_files_are_skipped() {
    let (library, file, _) = typed(("mine", 60), "theirs");
    let (own, meta) = (format!("{BASE}.md"), format!("{BASE}.META.json"));
    let arrived = library.record(BASE, &[
        (Role::Primary, &own, "mine", 60), (Role::Attachment, "../evil.txt", "x", 1), (Role::Other, &meta, "x", 1),
        (Role::Attachment, "photo.jpg", "image", 1),
    ]);
    let installed = library.install(&arrived, Some(&file)).unwrap();
    assert_eq!(library.names(), [own, format!("{BASE}.meta.json"), format!("{BASE}_Attach_photo.jpg")]);
    assert_eq!(library.meta(&format!("{BASE}.meta.json"))["noteCard"]["refined_text"], "mine");
    assert_eq!(installed.log, [
        format!("[CloudSync] {ID}: skipped 2 unsafe file names in the manifest"),
        format!("[CloudSync] {ID}: 1 attachments of an older build beside the note"),
    ]);
    assert!(!library.dir.path().join("library/evil.txt").exists());
}

#[test]
fn a_note_keeps_its_name_and_an_old_one_loses_its_colons() {
    let library = Library::new();
    let (old, new) = ("recording_2026-07-23T08:47:17Z", "recording_2026-07-23T08-47-17Z");
    let base = |wanted: &str, existing: Option<&Path>| free_base(&library.store, wanted, Some("m4a"), ID, existing);
    assert_eq!(base(old, None), new);
    assert_eq!(base(old, Some(&library.path("kept.m4a"))), "kept");
    assert_eq!(base("x", Some(&library.path(&format!("{old}.m4a")))), new);
    let there = library.write(&format!("{old}.m4a"), "a", 1);
    assert_eq!(base("x", Some(&there)), old);
}

#[test]
fn a_taken_name_gets_a_part_of_the_id() {
    let library = Library::new();
    let base = |wanted: &str| free_base(&library.store, wanted, Some("m4a"), ID, None);
    library.write("same.m4a", "local", 1);
    assert_eq!(base("same"), "same_6A03CBEF");
    // A sidecar alone holds a name too.
    library.write("same_6A03CBEF.meta.json", r#"{"syncId":"another"}"#, 1);
    assert_eq!(base("same"), "same_6A03CBEF1234");
    library.write("same_6A03CBEF1234.m4a", "local", 1);
    let whole = "same_6A03CBEF123456789ABCDEF012345678";
    assert_eq!(base("same"), whole);
    library.write(&format!("{whole}.m4a"), "local", 1);
    assert_eq!(base("same"), format!("{whole}_2"));
    library.write(&format!("{whole}_2.meta.json"), "{}", 1);
    assert_eq!(base("same"), format!("{whole}_3"));
    // One that ends in the id gets more of it, and a note with this very id is the note.
    library.write(&format!("{BASE}.m4a"), "local", 1);
    assert_eq!(base(BASE), format!("{BASE}1234"));
    library.write(&format!("{BASE}.meta.json"), &json!({"syncId":ID}).to_string(), 1);
    assert_eq!(base(BASE), BASE);
}

#[test]
fn a_renamed_note_brings_its_files_and_paths_along() {
    let library = Library::new();
    library.write("same.m4a", "local", 1);
    let meta = r#"{"recordingURL":"Recordings/same.m4a", "noteCard":{"note_file":"same.m4a"}}"#;
    let arrived = library.record("same", &[
        (Role::Primary, "same.m4a", "remote", 1), (Role::Metadata, "same.meta.json", meta, 1), (Role::Screenshot, "same_screen1.heic", "image", 1),
    ]);
    let installed = library.install(&arrived, None).unwrap();
    assert_eq!(installed.file, library.path("same_6A03CBEF.m4a"));
    assert_eq!((library.text("same.m4a").as_str(), library.text("same_6A03CBEF.m4a").as_str()), ("local", "remote"));
    assert_eq!(library.text("same_6A03CBEF_screen1.heic"), "image");
    let meta = library.meta("same_6A03CBEF.meta.json");
    assert_eq!((&meta["recordingURL"], &meta["noteCard"]["note_file"]), (&json!("Recordings/same_6A03CBEF.m4a"), &json!("same_6A03CBEF.m4a")));
}

#[test]
fn what_only_this_device_wrote_stays_beside_the_records_transcript() {
    let library = Library::new();
    let (audio, meta) = (format!("{BASE}.m4a"), format!("{BASE}.meta.json"));
    let file = library.write(&audio, "audio", 1);
    library.write(&meta, r#"{"syncId":"x", "recordingId":"own", "summary":"here", "transcription":{"transcript":"run", "provider":"gemini"}}"#, 1);
    let arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 1), (Role::Metadata, &meta, r#"{"transcription":"edited"}"#, 1)]);
    library.install(&arrived, Some(&file)).unwrap();
    let merged = library.meta(&meta);
    assert_eq!((&merged["summary"], &merged["transcription"]["transcript"]), (&json!("here"), &json!("edited")));
    assert_eq!(merged["transcription"]["previousRuns"][0]["transcript"], "run");
    assert_eq!(merged["syncId"], ID);
    // Two plain texts: the one that goes is in the history.
    library.write(&meta, r#"{"transcription":"typed here"}"#, 1);
    library.install(&arrived, Some(&file)).unwrap();
    assert_eq!((&library.meta(&meta)["transcription"], library.kept(&audio)), (&json!("edited"), vec!["typed here".into()]));
}

#[test]
fn a_text_written_after_the_merge_looked_stays() {
    let library = Library::new();
    let source = library.dir.path().join("source");
    fs::write(&source, "theirs").unwrap();
    let target = library.write("a.md", "typed just now", 1);
    let ready = || Ready::copy(&source, &target, at(0), at(5)).unwrap();
    assert!(!ready().put_over(b"seen").unwrap());
    assert_eq!((library.names(), library.text("a.md").as_str()), (vec!["a.md".to_string()], "typed just now"));
    assert!(ready().put_over(b"typed just now").unwrap());
    assert_eq!(library.text("a.md"), "theirs");
}

#[test]
fn a_file_beside_its_place_leaves_nothing_behind() {
    let library = Library::new();
    let source = library.dir.path().join("source");
    fs::write(&source, "new").unwrap();
    let target = library.write("a.md", "old", 1);
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    drop(Ready::copy(&source, &target, at(0), at(5)).unwrap());
    assert_eq!((library.names(), library.text("a.md").as_str()), (vec!["a.md".to_string()], "old"));
    Ready::copy(&source, &target, at(0), at(5)).unwrap().put().unwrap();
    assert_eq!((library.names(), library.text("a.md").as_str()), (vec!["a.md".to_string()], "new"));
    assert_eq!(fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(Ready::copy(&library.path("none"), &target, at(0), at(5)).is_err());
    assert_eq!(library.names(), ["a.md"]);
}

/// A stop between the two leaves a sidecar with the note's id and no note: the same name is taken again.
#[test]
fn a_note_is_never_there_without_its_sidecar() {
    let library = Library::new();
    let (audio, meta) = (format!("{BASE}.m4a"), format!("{BASE}.meta.json"));
    let arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 7), (Role::Metadata, &meta, r#"{"title":"т"}"#, 8)]);
    // The last step fails.
    fs::create_dir(library.path(&audio)).unwrap();
    assert!(library.install(&arrived, Some(&library.path(&audio))).unwrap_err().contains("put in place"));
    assert_eq!((&library.meta(&meta)["syncId"], &library.meta(&meta)["title"]), (&json!(ID), &json!("т")));
    fs::remove_dir(library.path(&audio)).unwrap();
    assert_eq!(library.install(&arrived, None).unwrap().file, library.path(&audio));
    assert_eq!(library.names(), [audio, meta]);
}

/// The transcription of this device ends while the record is read: it is merged, and iCloud does not have it yet.
#[test]
fn a_transcript_that_is_written_during_the_install_goes_up() {
    let library = Library::new();
    let (audio, meta) = (format!("{BASE}.m4a"), format!("{BASE}.meta.json"));
    let file = library.write(&audio, "audio", 1);
    let own = library.write(&meta, &json!({"syncId":ID}).to_string(), 1);
    let mut arrived = library.record(BASE, &[(Role::Primary, &audio, "audio", 1), (Role::Metadata, &meta, "{}", 1)]);
    arrived.files.remove(0);
    let pipe = library.dir.path().join("pipe");
    let name = std::ffi::CString::new(pipe.to_str().unwrap()).unwrap();
    // SAFETY: the name ends in a zero and lives through the call.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    arrived.files[0].1 = pipe.clone();
    let writer = std::thread::spawn(move || {
        // Opens when the install reads the record's sidecar.
        let mut pipe = fs::OpenOptions::new().write(true).open(pipe).unwrap();
        fs::write(own, json!({"syncId":ID, "transcription":{"transcript":"words", "provider":"p"}}).to_string()).unwrap();
        io::Write::write_all(&mut pipe, br#"{"title":"t"}"#).unwrap();
    });
    let installed = library.install(&arrived, Some(&file)).unwrap();
    writer.join().unwrap();
    assert_eq!((&library.meta(&meta)["transcription"]["transcript"], &library.meta(&meta)["title"]), (&json!("words"), &json!("t")));
    assert!(installed.kept_local);
}

/// An old build could list one file under two roles.
#[test]
fn a_file_that_is_listed_twice_still_arrives() {
    let library = Library::new();
    let (image, meta) = (format!("{BASE}.png"), format!("{BASE}.meta.json"));
    let arrived = library.record(BASE, &[
        (Role::Primary, &image, "image", 1), (Role::Metadata, &meta, "{}", 1), (Role::Screenshot, &image, "image", 1),
    ]);
    library.install(&arrived, None).unwrap();
    assert_eq!(library.names(), [meta, image]);
}

/// Written in the file alone, as an evening note is, while the record is read: its file was not fetched, so nobody
/// compared the two, and iCloud does not have this text.
#[test]
fn a_file_that_is_written_during_the_install_goes_up() {
    let library = Library::new();
    let (own, meta) = (format!("{BASE}.md"), format!("{BASE}.meta.json"));
    let file = library.write(&own, "before", 1);
    library.write(&meta, &json!({"syncId":ID}).to_string(), 1);
    let mut arrived = library.record(BASE, &[(Role::Primary, &own, "before", 1), (Role::Metadata, &meta, "{}", 1)]);
    arrived.files.remove(0);
    let pipe = library.dir.path().join("pipe");
    let name = std::ffi::CString::new(pipe.to_str().unwrap()).unwrap();
    // SAFETY: the name ends in a zero and lives through the call.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    arrived.files[0].1 = pipe.clone();
    let there = file.clone();
    let writer = std::thread::spawn(move || {
        let mut pipe = fs::OpenOptions::new().write(true).open(pipe).unwrap();
        fs::write(there, "written meanwhile").unwrap();
        io::Write::write_all(&mut pipe, br#"{"title":"t"}"#).unwrap();
    });
    let installed = library.install(&arrived, Some(&file)).unwrap();
    writer.join().unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), "written meanwhile");
    assert!(installed.kept_local);
}
