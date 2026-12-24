//! A file shared to the iPhone app becomes a note. The share extension puts it
//! into `ShareInbox/` with a `<file>.share.json` beside it and imports it at once.
//! The app imports what the extension left behind. Reading a photo, a recording or
//! a PDF needs Apple's frameworks, so Swift (`ShareInboxImport`) looks into the file
//! first and passes on what it says.
//!
//! What the user adds in the app itself (a written text, a photo, a scan, a picked
//! file) goes the same way, with a `Made` beside it.
use crate::identity::{self, iso8601, RecordingIdentity, FILE_EXTENSION_KEY, RECORDING_ID_KEY};
use crate::letters::{swift_trim, without_bom};
use crate::phone::PhoneError;
use crate::sidecar::{self, Sidecar};
use crate::store::{extension_lowercased, file_base, is_listed_extension, sidecar_path};
use crate::Store;
use chrono::{DateTime, FixedOffset, Local};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use unicode_segmentation::UnicodeSegmentation;

const SUFFIX: &str = ".share.json";
/// Files that are their own text.
const TEXT_EXTENSIONS: [&str; 6] = ["txt", "md", "markdown", "log", "csv", "text"];
/// Characters. A long log would otherwise stand in the sidecar once more.
const TEXT_LIMIT: usize = 20_000;
/// A file made this shortly before it was shared is the sending app's own copy.
const COPY_SECONDS: i64 = 60;

/// `now`, `shared_at` and `shot_at` have the offset of the iPhone's time zone at
/// that date: the note's name shows local time, and Rust may not find the zone in
/// an extension. A date that cannot be read is none, so it never keeps a file out.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Import {
    /// Its name in `ShareInbox/`.
    file: String,
    now: String,
    /// From the `.share.json`.
    shared_at: Option<String>,
    /// When a photo or a video was shot.
    shot_at: Option<String>,
    /// What the file says of the original: its date, and the app or camera.
    source_date: Option<String>,
    source_app: Option<String>,
    place: Option<Place>,
    platform: String,
    device: String,
    made: Option<Made>,
}

/// What the app says of a note made in it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Made {
    title: String,
    /// Stands for the text of a file that has none.
    caption: String,
    /// The user's own words are never cut.
    is_whole_text: bool,
    /// Seconds since 2001, as Swift writes a date into a card. The user wrote the
    /// text here, so the note was not added from elsewhere.
    written_at: Option<f64>,
    /// The paragraph or question it answers, for the note's `origin`.
    answers: BTreeMap<String, String>,
}

/// Where a photo or a video was shot. The accuracy is in metres.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Place {
    latitude: f64,
    longitude: f64,
    accuracy: Option<f64>,
}

impl Place {
    /// As Swift's `NoteLocation` writes it. Six decimals are some 0.1 m.
    fn sidecar(&self) -> Value {
        let rounded = |degrees: f64| (degrees * 1e6).round() / 1e6;
        let mut value = json!({"latitude":rounded(self.latitude), "longitude":rounded(self.longitude), "source":"media"});
        if let Some(accuracy) = self.accuracy {
            value["accuracy"] = json!(accuracy.round());
        }
        value
    }
}

/// `outcome` is `imported` with the note's `file`, `taken` when another process
/// was first, or `unsupported` for a type that no note can hold.
pub(crate) fn import(store: &Store, asked: Import) -> Result<Value, PhoneError> {
    let name = Path::new(&asked.file);
    if name.file_name() != Some(name.as_os_str()) || asked.file.ends_with(SUFFIX) {
        return Err(PhoneError::InvalidRequest);
    }
    let now = date(&asked.now).ok_or(PhoneError::InvalidRequest)?;
    let known = |text: &Option<String>| text.as_deref().and_then(date);
    let shared_at = known(&asked.shared_at);

    let source = store.base_dir().join("ShareInbox").join(name);
    let inbox_sidecar = PathBuf::from(format!("{}{SUFFIX}", source.display()));
    let extension = extension_lowercased(&source);
    if !is_listed_extension(&extension) {
        // Otherwise the app would try it at every start.
        let _ = fs::remove_file(&source);
        let _ = fs::remove_file(&inbox_sidecar);
        return Ok(json!({"outcome":"unsupported"}));
    }
    if !source.exists() {
        return Ok(json!({"outcome":"taken"}));
    }
    let inbox = sidecar::read(&inbox_sidecar).unwrap_or_default();
    // The moment of sharing, never that of the import. A wrong clock dates no note.
    let added_at = shared_at.filter(|shared| *shared <= now).unwrap_or(now);
    let created_at = known(&asked.shot_at).unwrap_or(added_at);

    store.ensure_dirs().map_err(|_| PhoneError::NotSaved)?;
    let identity = RecordingIdentity::at(created_at.with_timezone(&Local));
    let file = free_path(store, &identity, created_at, &extension);
    // Whoever moves the file first makes the note.
    match fs::rename(&source, &file) {
        Ok(()) => {}
        Err(error) if error.kind() == ErrorKind::NotFound && !source.exists() => return Ok(json!({"outcome":"taken"})),
        Err(_) => return Err(PhoneError::NotSaved),
    }

    // The app leaves it in the inbox too, for a photo or scan that has to wait there.
    let made = asked.made.or_else(|| inbox.get("made").and_then(|made| serde_json::from_value(made.clone()).ok()));
    let limit = if made.as_ref().is_some_and(|made| made.is_whole_text) { usize::MAX } else { TEXT_LIMIT };
    let text = own_text(&file, &extension, limit);
    // The note's own date is in its file name.
    let mut fields = json!({
        RECORDING_ID_KEY: identity.uuid_string(),
        FILE_EXTENSION_KEY: extension,
        "recordingURL": store.relative_path(&file),
        "transcription": text,
        "duration": 0,
        "timestamp": iso8601(added_at),
        "isComplete": true,
        "lastSaved": iso8601(now),
        "origin": {"platform":asked.platform, "device":asked.device},
        "addedAt": iso8601(added_at),
        "schema": "WimmMeta@v1",
        "lang": null,
        "noteCard": card(&file, &file_base(&source), &text),
    });
    // A scan's PDF names the system that wrote it: no app that shared it.
    if made.is_none() {
        if let Some(origin) = share_source(&inbox, shared_at, known(&asked.source_date), asked.source_app) {
            fields["shareSource"] = origin;
        }
    }
    if let Some(place) = asked.place {
        fields["location"] = place.sidecar();
    }
    if let Some(made) = made {
        fields["noteCard"]["title"] = json!(made.title);
        if text.is_empty() {
            fields["transcription"] = json!(made.caption);
        }
        for (key, value) in made.answers {
            fields["origin"][key] = json!(value);
        }
        if let Some(at) = made.written_at {
            fields["noteCard"]["refined_edited_at"] = json!(at);
            fields.as_object_mut().expect("an object").remove("addedAt");
        }
    }
    let Value::Object(fields) = fields else { unreachable!("an object") };
    if sidecar::upsert(&sidecar_path(&file), fields).is_err() {
        // Back into the inbox, where the app finds it again.
        if !source.exists() {
            let _ = fs::rename(&file, &source);
        }
        return Err(PhoneError::NotSaved);
    }
    let _ = fs::remove_file(&inbox_sidecar);
    Ok(json!({"outcome":"imported", "file":file.file_name().and_then(|name| name.to_str())}))
}

/// `RecordingIdentity::new_file_path` with the offset of `at`.
fn free_path(store: &Store, identity: &RecordingIdentity, at: DateTime<FixedOffset>, extension: &str) -> PathBuf {
    let path = |length| store.recordings_dir().join(identity::file_name(identity.id, at, extension, length));
    let free = |path: &PathBuf| !path.exists() && !sidecar_path(path).exists();
    [8, 12].into_iter().map(path).find(free).unwrap_or_else(|| path(32))
}

fn date(text: &str) -> Option<DateTime<FixedOffset>> {
    DateTime::parse_from_rfc3339(text).ok()
}

/// Shared links, notes and text files are readable at once, others wait for
/// their transcript or description.
fn own_text(file: &Path, extension: &str, limit: usize) -> String {
    if !TEXT_EXTENSIONS.contains(&extension) {
        return String::new();
    }
    let text = fs::read(file).ok().and_then(|bytes| String::from_utf8(bytes).ok()).unwrap_or_default();
    let text = without_bom(&text);
    match text.grapheme_indices(true).nth(limit) {
        Some((end, _)) => text[..end].to_string(),
        None => text.to_string(),
    }
}

fn card(file: &Path, title: &str, text: &str) -> Value {
    json!({
        "schema": "NoteCard@v1",
        "note_file": file.file_name().and_then(|name| name.to_str()),
        "lang": null,
        "title": title,
        "summary": text,
        "refined_text": if text.is_empty() { Value::Null } else { json!(text) },
        "refined_edited_at": null,
        "agent_recommendation": null,
        "agent_reason": null,
        "is_artifact": false,
        "is_liked": false,
        "is_insight": false,
        "processed_at": null,
        "connected_note_ids": null,
    })
}

/// Where the original came from and when it was made, never when it was imported.
/// The file's own date goes before those of the file system. `None` when nothing
/// but the moment of sharing is known.
fn share_source(
    inbox: &Sidecar, shared_at: Option<DateTime<FixedOffset>>, embedded: Option<DateTime<FixedOffset>>, app: Option<String>,
) -> Option<Value> {
    let mut source = Sidecar::new();
    if let Some(app) = app {
        source.insert("app".into(), json!(app));
    }
    for key in ["url", "fileName", "title"] {
        let text = inbox.get(key).and_then(Value::as_str).map(swift_trim).filter(|text| !text.is_empty());
        if let Some(text) = text {
            source.insert(key.into(), json!(text));
        }
    }
    let of_file = || {
        ["fileCreated", "fileModified"].into_iter()
            .filter_map(|key| inbox.get(key).and_then(Value::as_str).and_then(date))
            .filter(|made| shared_at.is_none_or(|shared| (shared - *made).num_milliseconds() > COPY_SECONDS * 1000))
            .min()
    };
    if let Some((date, basis)) = embedded.map(|date| (date, "embedded")).or_else(|| of_file().map(|date| (date, "file"))) {
        source.insert("date".into(), json!(iso8601(date)));
        source.insert("dateBasis".into(), json!(basis));
    }
    if source.is_empty() {
        return None;
    }
    if let Some(shared) = shared_at {
        source.insert("sharedAt".into(), json!(iso8601(shared)));
    }
    Some(Value::Object(source))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHARED: &str = "2026-12-09T14:46:36Z";
    const LOCAL: &str = "2026-12-09T15:46:36+01:00";

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("ShareInbox")).unwrap();
        let store = Store::at(dir.path());
        (dir, store)
    }

    fn drop_in(store: &Store, name: &str, bytes: &[u8], inbox: Value) {
        let folder = store.base_dir().join("ShareInbox");
        fs::write(folder.join(name), bytes).unwrap();
        fs::write(folder.join(format!("{name}{SUFFIX}")), inbox.to_string()).unwrap();
    }

    fn request(name: &str, more: Value) -> Import {
        let mut request = json!({"file":name, "now":"2026-12-09T15:54:14+01:00", "shared_at":LOCAL, "platform":"iPhone", "device":"iPhone15,2"});
        request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        serde_json::from_value(request).unwrap()
    }

    fn imported(store: &Store, name: &str, more: Value) -> (PathBuf, Sidecar) {
        let reply = import(store, request(name, more)).unwrap();
        assert_eq!(reply["outcome"], "imported");
        let file = store.recordings_dir().join(reply["file"].as_str().unwrap());
        let sidecar = sidecar::read(&sidecar_path(&file)).unwrap();
        (file, sidecar)
    }

    fn names(folder: &Path) -> Vec<String> {
        fs::read_dir(folder).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect()
    }

    fn inbox(store: &Store) -> Vec<String> {
        names(&store.base_dir().join("ShareInbox"))
    }

    #[test]
    fn a_shared_text_is_a_note_of_the_moment_it_was_shared() {
        let (_dir, store) = library();
        drop_in(&store, "talk 3.46.md", "# Разговор\nтекст".as_bytes(), json!({"fileName":"talk 3.46.md", "sharedAt":SHARED}));
        let (file, sidecar) = imported(&store, "talk 3.46.md", json!({}));
        let name = file.file_name().unwrap().to_str().unwrap();
        let id = sidecar["recordingId"].as_str().unwrap();
        assert_eq!(name, format!("Wimm_2026-12-09_15-46-36_{}.md", &id[..8]));
        assert_eq!(fs::read_to_string(&file).unwrap(), "# Разговор\nтекст");
        assert_eq!(Value::Object(sidecar.clone()), json!({
            "recordingId":id, "fileExtension":"md", "recordingURL":format!("Recordings/{name}"),
            "transcription":"# Разговор\nтекст", "duration":0, "timestamp":SHARED, "isComplete":true,
            "lastSaved":"2026-12-09T14:54:14Z", "origin":{"platform":"iPhone", "device":"iPhone15,2"}, "addedAt":SHARED,
            "shareSource":{"fileName":"talk 3.46.md", "sharedAt":SHARED}, "schema":"WimmMeta@v1", "lang":null,
            "noteCard":{
                "schema":"NoteCard@v1", "note_file":name, "lang":null, "title":"talk 3.46", "summary":"# Разговор\nтекст",
                "refined_text":"# Разговор\nтекст", "refined_edited_at":null, "agent_recommendation":null, "agent_reason":null,
                "is_artifact":false, "is_liked":false, "is_insight":false, "processed_at":null, "connected_note_ids":null,
            },
        }));
        assert!(inbox(&store).is_empty());
        assert_eq!(import(&store, request("talk 3.46.md", json!({}))).unwrap(), json!({"outcome":"taken"}));
        assert_eq!(names(&store.recordings_dir()).len(), 2);
    }

    #[test]
    fn a_photo_is_dated_when_it_was_shot() {
        let (_dir, store) = library();
        drop_in(&store, "IMG_1.HEIC", b"\xffphoto", json!({"sharedAt":SHARED}));
        let place = json!({"latitude":55.755_800_4, "longitude":-37.6173, "accuracy":4.7});
        let (file, sidecar) = imported(&store, "IMG_1.HEIC", json!({
            "shot_at":"2026-07-01T12:00:00+02:00", "source_date":"2026-07-01T12:00:00+02:00", "source_app":"iPhone 14 Pro", "place":place,
        }));
        assert!(file.to_str().unwrap().contains("/Wimm_2026-07-01_12-00-00_"));
        assert_eq!(file.extension().unwrap(), "heic");
        assert_eq!(sidecar["addedAt"], SHARED);
        assert_eq!(sidecar["location"], json!({"latitude":55.7558, "longitude":-37.6173, "accuracy":5.0, "source":"media"}));
        assert_eq!(sidecar["shareSource"], json!({
            "app":"iPhone 14 Pro", "date":"2026-07-01T10:00:00Z", "dateBasis":"embedded", "sharedAt":SHARED,
        }));
        assert_eq!((&sidecar["transcription"], &sidecar["noteCard"]["refined_text"]), (&json!(""), &Value::Null));
    }

    #[test]
    fn a_share_from_the_future_or_without_a_date_is_dated_now() {
        let (_dir, store) = library();
        for shared in [json!("2027-01-01T00:00:00+01:00"), json!("yesterday"), Value::Null] {
            fs::write(store.base_dir().join("ShareInbox/a.txt"), "one").unwrap();
            let (file, sidecar) = imported(&store, "a.txt", json!({"shared_at":shared, "shot_at":"2026", "source_date":"1885-06-01T12:00:00+00:53:28"}));
            assert!(file.to_str().unwrap().contains("/Wimm_2026-12-09_15-54-14_"));
            assert_eq!(sidecar["addedAt"], "2026-12-09T14:54:14Z");
            assert!(!sidecar.contains_key("shareSource"));
        }
    }

    #[test]
    fn the_date_of_the_original() {
        let source = |inbox: Value, embedded: Option<&str>| {
            let inbox = inbox.as_object().unwrap().clone();
            let shared = inbox.get("sharedAt").and_then(Value::as_str).and_then(date);
            share_source(&inbox, shared, embedded.and_then(date), None).map(|source| (source["date"].clone(), source["dateBasis"].clone()))
        };
        let files = json!({"fileCreated":"2026-09-03T12:00:00Z", "fileModified":"2026-09-02T12:00:00.5Z", "sharedAt":SHARED});
        assert_eq!(source(files.clone(), Some("2026-10-01T08:30:00Z")), Some((json!("2026-10-01T08:30:00Z"), json!("embedded"))));
        assert_eq!(source(files, None), Some((json!("2026-09-02T12:00:00Z"), json!("file"))));
        // The sending app's copy, made seconds before.
        assert_eq!(source(json!({"fileCreated":"2026-12-09T14:45:36Z", "sharedAt":SHARED}), None), None);
        assert_eq!(source(json!({"title":" ", "url":7, "sharedAt":SHARED}), None), None);
        assert_eq!(source(json!({"url":"https://example.com/a?b=1"}), None), Some((Value::Null, Value::Null)));
    }

    #[test]
    fn a_long_text_is_cut_between_characters_and_a_broken_one_left_out() {
        let (_dir, store) = library();
        drop_in(&store, "excel.csv", "\u{feff}а;б".as_bytes(), json!({}));
        assert_eq!(imported(&store, "excel.csv", json!({})).1["transcription"], "а;б");
        drop_in(&store, "long.log", "и\u{306}".repeat(TEXT_LIMIT + 5).as_bytes(), json!({}));
        assert_eq!(imported(&store, "long.log", json!({})).1["transcription"], "и\u{306}".repeat(TEXT_LIMIT));
        drop_in(&store, "broken.txt", b"\xff\xfe\x00", json!({}));
        let (file, sidecar) = imported(&store, "broken.txt", json!({}));
        assert_eq!(sidecar["transcription"], "");
        assert_eq!(fs::read(file).unwrap(), b"\xff\xfe\x00");
    }

    #[test]
    fn a_text_written_in_the_app_is_whole_and_says_what_it_answers() {
        let (_dir, store) = library();
        let text = "и\u{306}".repeat(TEXT_LIMIT + 5);
        drop_in(&store, "7.txt", text.as_bytes(), json!({}));
        let made = json!({"title":"Ответ", "caption":"", "is_whole_text":true, "written_at":788_270_400.5,
                          "answers":{"source":"personal-document", "quote":"абзац"}});
        let (file, sidecar) = imported(&store, "7.txt", json!({"shared_at":null, "made":made}));
        assert!(file.to_str().unwrap().contains("/Wimm_2026-12-09_15-54-14_"));
        assert_eq!((&sidecar["transcription"], &sidecar["noteCard"]["refined_text"]), (&json!(text), &json!(text)));
        assert_eq!((&sidecar["noteCard"]["title"], &sidecar["noteCard"]["refined_edited_at"]), (&json!("Ответ"), &json!(788_270_400.5)));
        assert_eq!(sidecar["origin"], json!({"platform":"iPhone", "device":"iPhone15,2", "source":"personal-document", "quote":"абзац"}));
        assert!(!sidecar.contains_key("addedAt") && !sidecar.contains_key("shareSource"));
    }

    #[test]
    fn a_photo_taken_in_the_app_has_a_caption_and_no_text() {
        let (_dir, store) = library();
        drop_in(&store, "8.heic", b"\xffphoto", json!({"sharedAt":SHARED}));
        let made = json!({"title":"Фото", "caption":"Фото", "is_whole_text":false, "answers":{}});
        let (_, sidecar) = imported(&store, "8.heic", json!({"shared_at":null, "made":made.clone()}));
        assert_eq!((&sidecar["transcription"], &sidecar["noteCard"]["title"]), (&json!("Фото"), &json!("Фото")));
        assert_eq!((&sidecar["noteCard"]["summary"], &sidecar["noteCard"]["refined_text"]), (&json!(""), &Value::Null));
        assert_eq!(sidecar["addedAt"], "2026-12-09T14:54:14Z");
        assert!(!sidecar.contains_key("shareSource"));

        // The same photo, made into a note at a later start.
        drop_in(&store, "9.heic", b"\xffphoto", json!({"sharedAt":SHARED, "made":made}));
        let (_, sidecar) = imported(&store, "9.heic", json!({"source_app":"iOS Version 27.2", "source_date":SHARED}));
        assert_eq!((&sidecar["transcription"], &sidecar["noteCard"]["title"]), (&json!("Фото"), &json!("Фото")));
        assert_eq!(sidecar["addedAt"], SHARED);
        assert!(!sidecar.contains_key("shareSource") && !sidecar.contains_key("made"));
    }

    #[test]
    fn other_types_leave_the_inbox_and_other_folders_are_refused() {
        let (_dir, store) = library();
        drop_in(&store, "thing.xyz", b"?", json!({"sharedAt":SHARED}));
        assert_eq!(import(&store, request("thing.xyz", json!({}))).unwrap(), json!({"outcome":"unsupported"}));
        assert!(inbox(&store).is_empty());
        drop_in(&store, "a.txt", b"one", json!({}));
        for name in ["", ".", "..", "../a.txt", "/a.txt", "a.txt/", "x/a.txt", "a.txt.share.json"] {
            assert!(matches!(import(&store, request(name, json!({}))), Err(PhoneError::InvalidRequest)), "{name}");
        }
        assert!(matches!(import(&store, request("a.txt", json!({"now":"today"}))), Err(PhoneError::InvalidRequest)));
        assert_eq!(inbox(&store).len(), 2);
    }

    #[test]
    fn a_note_that_cannot_be_described_goes_back() {
        use std::os::unix::fs::PermissionsExt;
        let (_dir, store) = library();
        drop_in(&store, "a.txt", b"one", json!({"sharedAt":SHARED}));
        store.ensure_dirs().unwrap();
        let mode = |mode: u32| fs::set_permissions(store.recordings_dir(), fs::Permissions::from_mode(mode)).unwrap();
        mode(0o500);
        let refused = import(&store, request("a.txt", json!({})));
        mode(0o700);
        if refused.is_ok() {
            return; // root writes everywhere
        }
        assert!(matches!(refused, Err(PhoneError::NotSaved)));
        assert_eq!(inbox(&store).len(), 2);
        imported(&store, "a.txt", json!({}));
    }

    #[test]
    fn of_several_importers_one_makes_the_note() {
        for _ in 0..20 {
            let (_dir, store) = library();
            drop_in(&store, "a.txt", b"one", json!({"sharedAt":SHARED}));
            let outcomes: Vec<Value> = std::thread::scope(|scope| {
                let all: Vec<_> = (0..4).map(|_| scope.spawn(|| import(&store, request("a.txt", json!({}))).unwrap())).collect();
                all.into_iter().map(|one| one.join().unwrap()["outcome"].clone()).collect()
            });
            assert_eq!(outcomes.iter().filter(|outcome| *outcome == "imported").count(), 1, "{outcomes:?}");
            assert_eq!(outcomes.iter().filter(|outcome| *outcome == "taken").count(), 3);
            assert_eq!(names(&store.recordings_dir()).len(), 2);
        }
    }
}
