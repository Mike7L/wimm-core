//! Notes and task drafts that an assistant saves through the phone relay. The
//! assistant may lose the reply and ask again, so the same words within ten
//! minutes are the same note, and a save that its process did not live to finish
//! is finished by the next one. The receipts hold hashes, IDs and file names,
//! never text. Sending the note to iCloud stays in Swift (`ShareUploadHandoff`).
use crate::document::sorted;
use crate::evidence::{object, raw};
use crate::identity::{self, iso8601, CREATED_AT_KEY, FILE_EXTENSION_KEY, RECORDING_ID_KEY};
use crate::letters::{swift_trim, without_bom};
use crate::library::{stable_id, SnapshotError};
use crate::phone::{start, PhoneError, MAX_NOTE_BYTES};
use crate::sidecar::{self, write_atomically};
use crate::store::{extension_lowercased, sidecar_path};
use crate::{markdown, marking, Store};
use chrono::{DateTime, Duration, FixedOffset, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

const WINDOW_SECONDS: i64 = 600;
const KEPT_RECEIPTS: usize = 20;
const SOURCE: &str = "agent-discussion";
const CHANNEL: &str = "phone-relay";
const DRAFT: &str = "task-draft";
/// After this Studio no longer offers a draft (`PhoneTaskDraft.lifetime`).
const DRAFT_SECONDS: i64 = 86_400;
const MAX_DRAFT_BYTES: usize = 8_000;
/// The longest run of blanks a draft may hold.
const MAX_BLANK_RUN: usize = 40;
const DRAFT_CLIENTS: [&str; 2] = ["claude", "chatgpt"];

/// As Swift stored them until iOS 1.23.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Receipt {
    hash: String,
    /// The note's `recordingId`.
    recording: String,
    /// Milliseconds.
    created: f64,
    file: String,
    /// The note's ID, once the note is whole on disk.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    note: Option<String>,
}

impl Receipt {
    fn created(&self) -> DateTime<Utc> {
        DateTime::from_timestamp_millis(self.created as i64).unwrap_or_default()
    }
}

struct Saved {
    receipt: Receipt,
    bytes: usize,
    /// An earlier call saved the note or began to.
    repeated: bool,
    /// This call finished it.
    fresh: bool,
}

struct New<'a> {
    title: &'a str,
    markdown: &'a str,
    origin: Value,
    /// Keeps a draft and a note with the same words apart.
    salt: Option<&'a str>,
}

/// When and where: Swift knows the time zone, which an extension may not find on
/// disk. The file name has the local time.
#[derive(Clone, Copy)]
pub(crate) struct Moment {
    pub now: DateTime<Utc>,
    pub zone: FixedOffset,
}

pub(crate) fn create(store: &Store, title: &str, markdown: &str, moment: Moment) -> Result<Value, PhoneError> {
    let origin = json!({"source":SOURCE, "channel":CHANNEL});
    let _lock = lock(store)?;
    let saved = save(store, New { title, markdown, origin, salt: None }, moment)?;
    let text = json!({
        "status":"saved", "id":saved.receipt.note, "created":iso8601(saved.receipt.created()),
        "bytes":saved.bytes, "repeated":saved.repeated,
    });
    Ok(answer(&saved, &text))
}

/// `allowed` is the phone's own switch for drafts, `test` a place outside the library.
pub(crate) fn draft(
    store: &Store, text: &str, client: Option<&str>, allowed: bool, test: bool, moment: Moment,
) -> Result<Value, PhoneError> {
    if !allowed {
        return Err(PhoneError::CreateDisabled);
    }
    let text = normalized(text).ok_or(PhoneError::InvalidRequest)?;
    let mut origin = json!({"source":SOURCE, "channel":CHANNEL, "kind":DRAFT});
    if let Some(client) = client.filter(|client| DRAFT_CLIENTS.contains(client)) {
        origin["client"] = json!(client);
    }
    let _lock = lock(store)?;
    let saved = save(store, New { title: &draft_title(&text), markdown: &text, origin, salt: Some(DRAFT) }, moment)?;
    // A sidecar that another writer made first has no `kind`. Studio would never
    // offer that note, so it is no saved draft, and the same text is saved anew.
    let sidecar = sidecar::read(&sidecar_path(&store.recordings_dir().join(&saved.receipt.file))).unwrap_or_default();
    let origin = sidecar.get("origin");
    let is = |key: &str, value: &str| origin.and_then(|origin| origin[key].as_str()) == Some(value);
    if !is("channel", CHANNEL) || !is("kind", DRAFT) {
        let mut receipts = load(store)?;
        receipts.retain(|receipt| receipt.note != saved.receipt.note);
        write(store, &receipts)?;
        return Err(PhoneError::NotSaved);
    }
    let created = saved.receipt.created();
    // The reply leaves before the upload: it names an attempt, not a result.
    let (delivery, next) = if test {
        ("test_only", "Test mode: the draft is saved on the iPhone outside the library and is sent nowhere. Nothing was started.")
    } else {
        ("phone_uploads_now", "The draft is saved on the iPhone and has not been started. The iPhone sends it to iCloud now; it normally appears in Wimm Studio on the Mac within a minute. If it does not, opening Wimm on the iPhone sends it. It starts only by the «Запустить» button there, within 24 hours.")
    };
    let text = json!({
        "status":"draft_saved", "id":saved.receipt.note, "created":iso8601(created),
        "expires":iso8601(created + Duration::seconds(DRAFT_SECONDS)), "bytes":saved.bytes,
        "repeated":saved.repeated, "started":false, "delivery":delivery, "next":next,
    });
    Ok(answer(&saved, &text))
}

/// A note saved here is not in the app's file until the app is opened again, so
/// it is read by its whole ID from its own file.
pub(crate) fn saved_note(store: &Store, id: &str) -> Option<Value> {
    let receipts = load(store).ok()?;
    let receipt = receipts.iter().rev().find(|receipt| receipt.note.as_deref().is_some_and(|note| note.eq_ignore_ascii_case(id)))?;
    let bytes = fs::read(store.recordings_dir().join(&receipt.file)).ok()?;
    let whole = String::from_utf8_lossy(&bytes);
    let text = start(&whole, MAX_NOTE_BYTES);
    Some(json!({"id":receipt.note, "date":iso8601(receipt.created()), "text":text, "truncated":text.len() < whole.len()}))
}

/// Swift leaves the hand-off for iCloud when the note is `fresh`.
fn answer(saved: &Saved, text: &Value) -> Value {
    json!({"text":sorted(text), "id":saved.receipt.note, "file":saved.receipt.file, "repeated":saved.repeated, "fresh":saved.fresh})
}

// MARK: - Saving

/// Under the lock.
fn save(store: &Store, new: New, moment: Moment) -> Result<Saved, PhoneError> {
    let title = swift_trim(new.title);
    if swift_trim(new.markdown).is_empty() || markdown::validate(title, new.markdown).is_err() {
        return Err(PhoneError::InvalidRequest);
    }
    let body = new.markdown.as_bytes();
    let mut hasher = Sha256::new();
    hasher.update(title);
    hasher.update([0]);
    hasher.update(body);
    if let Some(salt) = new.salt {
        hasher.update([0]);
        hasher.update(salt);
    }
    let hash: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();

    let recordings = store.recordings_dir();
    let mut receipts = load(store)?;
    // Either way round: of two requests at once the later one may have got the lock first.
    let recent = |receipt: &Receipt| {
        let apart = (moment.now.timestamp_millis() as f64 - receipt.created).abs();
        receipt.hash == hash && apart < WINDOW_SECONDS as f64 * 1000.0
    };
    let mut begun = None;
    if let Some(index) = receipts.iter().position(recent) {
        let found = receipts.remove(index);
        if found.note.is_none() {
            begun = Some(found);
        } else if recordings.join(&found.file).is_file() {
            return Ok(Saved { receipt: found, bytes: body.len(), repeated: true, fresh: false });
        }
        // Otherwise deleted since: a new request is a new note with a new identity.
    }
    let repeated = begun.is_some();
    // Reserved on disk before the note, so a process that dies in between is
    // finished by the next call and leaves no second note.
    let mut receipt = begun.unwrap_or_else(|| {
        let id = Uuid::new_v4();
        let file = identity::file_name(id, moment.now.with_timezone(&moment.zone), "md", 32);
        Receipt { hash, recording: id.to_string().to_uppercase(), created: moment.now.timestamp_millis() as f64, file, note: None }
    });
    receipts.push(receipt.clone());
    write(store, &receipts)?;

    store.ensure_dirs().map_err(|_| PhoneError::NotSaved)?;
    let file = recordings.join(&receipt.file);
    let sidecar = sidecar_path(&file);
    // Without its sidecar, whatever is there is this reservation's own torn write.
    let wrote = !sidecar.exists();
    if wrote {
        write_atomically(&file, body, None).map_err(|_| PhoneError::NotSaved)?;
    }
    let stamped = sidecar::mutate(&sidecar, |metadata| {
        if metadata.contains_key(RECORDING_ID_KEY) {
            return false;
        }
        metadata.insert(RECORDING_ID_KEY.into(), json!(receipt.recording));
        metadata.insert(CREATED_AT_KEY.into(), json!(iso8601(receipt.created())));
        metadata.insert(FILE_EXTENSION_KEY.into(), json!("md"));
        metadata.insert("title".into(), json!(title));
        metadata.insert("origin".into(), new.origin);
        // The file is the body; a second copy here would go stale.
        metadata.insert("document".into(), json!({"title":title}));
        true
    });
    if stamped.is_err() {
        if wrote {
            let _ = fs::remove_file(&file);
        }
        return Err(PhoneError::NotSaved);
    }
    if fs::read(&file).ok().as_deref() != Some(body) {
        return Err(PhoneError::NotSaved);
    }
    receipt.note = Some(stable_id(store, &file));
    *receipts.last_mut().expect("the reservation") = receipt.clone();
    write(store, &receipts)?;
    Ok(Saved { receipt, bytes: body.len(), repeated, fresh: true })
}

fn receipts_file(store: &Store) -> PathBuf {
    store.base_dir().join("Cache/VoiceCreate/receipts.json")
}

/// The app and its extension are two processes, and an extension gets several requests.
fn lock(store: &Store) -> Result<File, PhoneError> {
    let file = receipts_file(store);
    fs::create_dir_all(file.parent().expect("a folder")).map_err(|_| PhoneError::NotSaved)?;
    marking::lock_file(&file.with_extension("json.lock")).map_err(|_| PhoneError::NotSaved)
}

/// Damaged receipts are none: they only find a repeated request.
fn load(store: &Store) -> Result<Vec<Receipt>, PhoneError> {
    match fs::read(receipts_file(store)) {
        Ok(bytes) => {
            let mut receipts: Vec<Receipt> = serde_json::from_slice(&bytes).unwrap_or_default();
            receipts.retain(|receipt| !receipt.file.contains('/') && Uuid::parse_str(&receipt.recording).is_ok());
            Ok(receipts)
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(_) => Err(PhoneError::NotSaved),
    }
}

fn write(store: &Store, receipts: &[Receipt]) -> Result<(), PhoneError> {
    let newest = &receipts[receipts.len().saturating_sub(KEPT_RECEIPTS)..];
    let bytes = serde_json::to_vec(newest).map_err(|_| PhoneError::NotSaved)?;
    write_atomically(&receipts_file(store), &bytes, None).map_err(|_| PhoneError::NotSaved)
}

// MARK: - Drafts that wait

/// A saved draft that nobody has started yet.
#[derive(Debug, Serialize, PartialEq)]
pub(crate) struct Waiting {
    file: String,
    /// The note's `recordingId`, which becomes the run's.
    recording: String,
    created_at: i64,
    /// Which assistant asked for it, when that is known.
    client: Option<String>,
    text: String,
}

/// The drafts Studio offers, oldest first: all, or those among `names`. Only the sidecar's field makes a note a draft,
/// never its words. One in the Trash is not here, so a dismissed draft does not come back.
pub(crate) fn waiting(store: &Store, now: DateTime<Utc>, names: Option<Vec<String>>) -> Result<Vec<Waiting>, SnapshotError> {
    let folder = store.recordings_dir();
    if !folder.is_dir() {
        return Err(SnapshotError::Missing);
    }
    let names = match names {
        Some(names) => names,
        None => fs::read_dir(&folder).map_err(|_| SnapshotError::Unreadable)?.flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| is_recent(&folder.join(name), now)).collect(),
    };
    let mut drafts: Vec<Waiting> = names.into_iter().filter_map(|name| waiting_in(&folder.join(&name), name, now)).collect();
    drafts.sort_by(|a, b| (a.created_at, &a.file).cmp(&(b.created_at, &b.file)));
    Ok(drafts)
}

/// The name is in its maker's local time: two days cover the lifetime of a draft and any zone.
fn is_recent(file: &Path, now: DateTime<Utc>) -> bool {
    is_draft_name(file)
        && identity::date_from_file_name(file).is_some_and(|at| (now - at.to_utc()).abs() <= Duration::seconds(2 * DRAFT_SECONDS))
}

fn is_draft_name(file: &Path) -> bool {
    extension_lowercased(file) == "md"
}

fn waiting_in(file: &Path, name: String, now: DateTime<Utc>) -> Option<Waiting> {
    if !is_draft_name(file) {
        return None;
    }
    let sidecar = sidecar::read(&sidecar_path(file))?;
    let origin = object(&sidecar, "origin")?;
    if raw(origin, "channel") != Some(CHANNEL) || raw(origin, "kind") != Some(DRAFT) {
        return None;
    }
    let recording = Uuid::try_parse(raw(&sidecar, RECORDING_ID_KEY)?).ok()?.to_string().to_uppercase();
    let created = DateTime::parse_from_rfc3339(raw(&sidecar, CREATED_AT_KEY)?).ok()?.to_utc();
    if created > now || now - created >= Duration::seconds(DRAFT_SECONDS) {
        return None;
    }
    let text = normalized(without_bom(&String::from_utf8(fs::read(file).ok()?).ok()?))?;
    let client = raw(origin, "client").filter(|client| DRAFT_CLIENTS.contains(client)).map(String::from);
    Some(Waiting { file: name, recording, created_at: created.timestamp_millis(), client, text })
}

// MARK: - The text of a draft

/// The text as it is stored and started: CRLF as LF, trimmed. `None` when it is
/// empty, too long, or holds what the owner would not see on Studio's card. The
/// relay's `hiddenRune` and `paddedText` have the same rules: keep both in step.
fn normalized(text: &str) -> Option<String> {
    let text = text.replace("\r\n", "\n");
    let text = swift_trim(&text);
    let fits = (1..=MAX_DRAFT_BYTES).contains(&text.len()) && !text.chars().any(hidden) && !padded(text);
    fits.then(|| text.to_string())
}

/// A control other than line break and tab, a format character other than the
/// emoji joiner, a text variation selector, a line or paragraph separator, or a
/// letter or mark that draws nothing.
fn hidden(c: char) -> bool {
    if matches!(c, '\n' | '\t' | '\u{200D}') {
        return false;
    }
    matches!(c.general_category(), GeneralCategory::Control | GeneralCategory::Format)
        || matches!(c,
            '\u{034F}' | '\u{115F}' | '\u{1160}' | '\u{17B4}' | '\u{17B5}' | '\u{2028}' | '\u{2029}' | '\u{2065}'
            | '\u{2800}' | '\u{3164}' | '\u{FFA0}' | '\u{FE00}'..='\u{FE0E}' | '\u{E0000}'..='\u{E0FFF}'
            | '\u{180B}'..='\u{180F}' | '\u{FFF0}'..='\u{FFF8}')
}

/// More than one empty line in a row or a long run of blanks: the rest of the
/// text would sit below what the card shows at first.
fn padded(text: &str) -> bool {
    let (mut run, mut breaks) = (0, 0);
    for c in text.chars() {
        // The emoji joiner and selector draw nothing by themselves.
        if !c.is_whitespace() && c != '\u{200D}' && c != '\u{FE0F}' {
            (run, breaks) = (0, 0);
            continue;
        }
        run += 1;
        breaks += usize::from(c == '\n');
        if run > MAX_BLANK_RUN || breaks > 2 {
            return true;
        }
    }
    false
}

/// The first line, cut: characters can be long, and a title has a byte limit.
fn draft_title(text: &str) -> String {
    let Some(line) = text.lines().map(swift_trim).find(|line| !line.is_empty()) else { return "Поручение".into() };
    let mut title = String::from("Поручение: ");
    let prefix = title.len();
    for character in line.graphemes(true).take(60) {
        if title.len() - prefix + character.len() > 240 {
            break;
        }
        title += character;
    }
    title
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::path::Path;

    const TITLE: &str = " Калитка ";
    const BODY: &str = "У зелёной калитки семь ступеней.\n";
    const TASK: &str = "Сверь расписание парома на субботу.\nРезультат: список рейсов.";

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        (dir, store)
    }

    fn at(seconds: i64) -> Moment {
        Moment { now: DateTime::from_timestamp(1_790_000_000 + seconds, 0).unwrap(), zone: FixedOffset::east_opt(7_200).unwrap() }
    }

    fn note(store: &Store, seconds: i64) -> Value {
        create(store, TITLE, BODY, at(seconds)).unwrap()
    }

    fn task(store: &Store, text: &str, seconds: i64) -> Result<Value, PhoneError> {
        draft(store, text, Some("claude"), true, false, at(seconds))
    }

    fn notes(store: &Store) -> Vec<PathBuf> {
        let Ok(files) = fs::read_dir(store.recordings_dir()) else { return Vec::new() };
        files.map(|file| file.unwrap().path()).filter(|path| path.extension().is_some_and(|e| e == "md")).collect()
    }

    fn meta(file: &Path) -> Value {
        Value::Object(sidecar::read(&sidecar_path(file)).unwrap())
    }

    fn text(answer: &Value) -> Value {
        serde_json::from_str(answer["text"].as_str().unwrap()).unwrap()
    }

    /// As a process leaves the receipts that died before the note was whole.
    fn unfinish(store: &Store) {
        let mut receipts = load(store).unwrap();
        receipts.last_mut().unwrap().note = None;
        write(store, &receipts).unwrap();
    }

    #[test]
    fn a_saved_note_is_an_ordinary_note_and_reads_back() {
        let (_dir, store) = library();
        let saved = note(&store, 0);
        let file = &notes(&store)[0];
        assert_eq!(fs::read_to_string(file).unwrap(), BODY);
        let name = file.file_name().unwrap().to_str().unwrap();
        assert!(name.starts_with("Wimm_2026-09-21_16-13-20_"), "the local time of the given zone: {name}");
        assert_eq!((&saved["file"], &saved["repeated"], &saved["fresh"]), (&json!(name), &json!(false), &json!(true)));
        assert_eq!(saved["id"], stable_id(&store, file));
        assert_eq!(text(&saved), json!({"status":"saved", "id":saved["id"], "created":"2026-09-21T14:13:20Z", "bytes":BODY.len(), "repeated":false}));
        let meta = meta(file);
        assert_eq!(meta, json!({
            "recordingId":meta["recordingId"], "createdAt":"2026-09-21T14:13:20Z", "fileExtension":"md", "title":"Калитка",
            "origin":{"source":"agent-discussion", "channel":"phone-relay"}, "document":{"title":"Калитка"},
        }));

        let id = saved["id"].as_str().unwrap();
        assert_eq!(saved_note(&store, &id.to_lowercase()),
                   Some(json!({"id":id, "date":"2026-09-21T14:13:20Z", "text":BODY, "truncated":false})));
        assert_eq!(saved_note(&store, &id[..8]), None);
        assert!(!fs::read_to_string(receipts_file(&store)).unwrap().contains("калитк"), "the receipts hold no text");
        let long = "я".repeat(10_000);
        let saved = create(&store, "Т", &long, at(1)).unwrap();
        let read = saved_note(&store, saved["id"].as_str().unwrap()).unwrap();
        assert_eq!((read["text"].as_str().unwrap().len(), &read["truncated"]), (12_000, &json!(true)));
    }

    #[test]
    fn the_same_words_within_ten_minutes_are_one_note() {
        let (_dir, store) = library();
        let first = note(&store, 0);
        let again = note(&store, 599);
        assert_eq!((&again["id"], &again["repeated"], &again["fresh"]), (&first["id"], &json!(true), &json!(false)));
        assert_eq!(text(&again)["created"], text(&first)["created"]);
        assert_ne!(create(&store, "Калитка", "Ступеней восемь.", at(5)).unwrap()["id"], first["id"]);
        assert_ne!(note(&store, 600)["id"], first["id"]);
        assert_eq!(notes(&store).len(), 3);
        // Deleted since: a new note with a new identity.
        let (_dir, store) = library();
        let first = note(&store, 0);
        fs::remove_file(&notes(&store)[0]).unwrap();
        let second = note(&store, 30);
        assert_ne!((&second["id"], &second["file"]), (&first["id"], &first["file"]));
        assert_eq!(second["repeated"], false);
    }

    #[test]
    fn a_save_cut_off_anywhere_is_finished() {
        let (_dir, store) = library();
        let first = note(&store, 0);
        let file = notes(&store).remove(0);
        // Before the last receipt; with a torn body; right after the reservation.
        for (step, (sidecar, body)) in [(true, Some(BODY)), (false, Some("У зелё")), (false, None)].into_iter().enumerate() {
            unfinish(&store);
            if !sidecar {
                fs::remove_file(sidecar_path(&file)).unwrap();
            }
            match body {
                Some(body) => fs::write(&file, body).unwrap(),
                None => fs::remove_file(&file).unwrap(),
            }
            // The phone may have changed its time zone since.
            let moment = Moment { zone: FixedOffset::east_opt(-3_600 * step as i32).unwrap(), ..at(3 + step as i64) };
            let done = create(&store, TITLE, BODY, moment).unwrap();
            assert_eq!((&done["id"], &done["repeated"], &done["fresh"]), (&first["id"], &json!(true), &json!(true)));
            assert_eq!(fs::read_to_string(&file).unwrap(), BODY);
            assert_eq!(meta(&file)["title"], "Калитка");
            assert_eq!(notes(&store).len(), 1);
        }
    }

    #[test]
    fn receipts_are_few_and_damaged_ones_are_none() {
        let (_dir, store) = library();
        let first = note(&store, 0);
        for index in 1..=KEPT_RECEIPTS {
            create(&store, "Т", &format!("запись {index}"), at(index as i64)).unwrap();
        }
        assert_eq!(load(&store).unwrap().len(), KEPT_RECEIPTS);
        assert_eq!(saved_note(&store, first["id"].as_str().unwrap()), None);
        fs::write(receipts_file(&store), "{").unwrap();
        note(&store, 0);
        assert_eq!(notes(&store).len(), KEPT_RECEIPTS + 2);
        // What Swift wrote until 1.23.
        let id = "61DB96D3-2560-4FD8-AED3-D051F614AE10";
        let old = json!([{"hash":"0", "recording":id, "created":1_790_000_000_123.5, "file":"a.md", "note":"B"},
                         {"hash":"1", "recording":id, "created":1_790_000_000_000_i64, "file":"../a.md"}]);
        fs::write(receipts_file(&store), old.to_string()).unwrap();
        let read = load(&store).unwrap();
        assert_eq!((read.len(), read[0].recording.as_str()), (1, id));
    }

    #[test]
    fn drafts_are_marked_notes() {
        let (_dir, store) = library();
        let saved = task(&store, &format!("  {}\r\n", TASK.replace('\n', "\r\n")), 0).unwrap();
        let file = notes(&store).remove(0);
        assert_eq!(fs::read_to_string(&file).unwrap(), TASK);
        assert_eq!(meta(&file)["origin"], json!({"source":"agent-discussion", "channel":"phone-relay", "kind":"task-draft", "client":"claude"}));
        assert_eq!(meta(&file)["title"], "Поручение: Сверь расписание парома на субботу.");
        let reply = text(&saved);
        assert_eq!((&reply["status"], &reply["expires"], &reply["started"], &reply["delivery"]),
                   (&json!("draft_saved"), &json!("2026-09-22T14:13:20Z"), &json!(false), &json!("phone_uploads_now")));
        assert!(!saved["text"].as_str().unwrap().contains("паром"), "the reply never echoes the text");
        assert_eq!(task(&store, TASK, 599).unwrap()["id"], saved["id"]);
        // A note with the same words, an unknown client, a test place.
        let plain = create(&store, meta(&file)["title"].as_str().unwrap(), TASK, at(1)).unwrap();
        assert_ne!(plain["id"], saved["id"]);
        let other = draft(&store, "Другое", Some("gemini"), true, true, at(2)).unwrap();
        assert_eq!(text(&other)["delivery"], "test_only");
        let other = meta(&store.recordings_dir().join(other["file"].as_str().unwrap()));
        assert_eq!(other["origin"], json!({"source":"agent-discussion", "channel":"phone-relay", "kind":"task-draft"}));
    }

    #[test]
    fn a_draft_that_lost_its_mark_is_saved_anew() {
        let (_dir, store) = library();
        let first = task(&store, TASK, 0).unwrap();
        sidecar::mutate(&sidecar_path(&notes(&store)[0]), |meta| meta.remove("origin").is_some()).unwrap();
        assert_eq!(task(&store, TASK, 5), Err(PhoneError::NotSaved));
        let second = task(&store, TASK, 9).unwrap();
        assert_ne!(second["id"], first["id"]);
        assert_eq!(second["repeated"], false);
    }

    #[test]
    fn refused_texts_write_nothing() {
        let (_dir, store) = library();
        assert_eq!(draft(&store, " ", None, false, false, at(0)), Err(PhoneError::CreateDisabled), "the switch comes first");
        let long = format!("{}!", "я".repeat(4_000));
        let blanks = |blank: &str, count: usize| format!("первое{}второе", blank.repeat(count));
        for text in [
            "", " \r\n\t", &long, "строка\0", "экран\u{1B}[2J", "одна\rдве", "конец\u{7F}", "шов\u{85}шов", "право\u{202E}лево",
            "вставка\u{2066}внутри", "шов\u{200B}шов", "шов\u{FEFF}шов", "мягкий\u{AD}перенос", "хвост\u{E0041}скрыт",
            "хвост\u{FE0E}", "хвост\u{E0100}", "пусто\u{3164}место", "пусто\u{2800}место", "строка\u{2028}строка", "шов\u{34F}шов",
            "первое\n\n\nвторое", "первое\r\n \r\n\t\r\nвторое", &blanks(" ", 41), &blanks("\u{A0}", 41),
            &blanks("\n\u{200D}", 30), "первое\n\u{FE0F}\n\u{FE0F}\nвторое",
        ] {
            assert_eq!(task(&store, text, 0), Err(PhoneError::InvalidRequest), "{text:?}");
        }
        for (title, body) in [("Т", " \n"), (" ", "текст"), ("Т", "\u{200B}"), (&*"т".repeat(501), "текст")] {
            assert_eq!(create(&store, title, body, at(0)), Err(PhoneError::InvalidRequest));
        }
        assert!(notes(&store).is_empty() && !receipts_file(&store).exists(), "no reservation is left");
        for text in ["я".repeat(4_000).as_str(), "шаг 1:\tсверить\nшаг 2: записать", "семья 👨\u{200D}👩\u{200D}👧 и ❤\u{FE0F}",
                     &format!("шаг 1\n\nшаг 2:\n{}записать", " ".repeat(39))] {
            assert_eq!(normalized(text).as_deref(), Some(text));
        }
        assert_eq!(draft_title("\n  Полить герань  \nи фикус"), "Поручение: Полить герань");
        assert_eq!(draft_title(&"я".repeat(80)), format!("Поручение: {}", "я".repeat(60)));
        assert_eq!(draft_title(&"👨\u{200D}👩\u{200D}👧".repeat(60)), format!("Поручение: {}", "👨\u{200D}👩\u{200D}👧".repeat(13)));
        assert_eq!(draft_title(" \n"), "Поручение");
    }

    #[test]
    fn a_note_that_cannot_be_written_is_an_error_and_leaves_no_half() {
        use std::os::unix::fs::PermissionsExt;
        let (_dir, store) = library();
        store.ensure_dirs().unwrap();
        let mode = |mode: u32| fs::set_permissions(store.recordings_dir(), fs::Permissions::from_mode(mode)).unwrap();
        mode(0o500);
        let refused = create(&store, TITLE, BODY, at(0));
        mode(0o700);
        if refused.is_err() {
            // Not for root, who may write anywhere.
            assert_eq!(refused, Err(PhoneError::NotSaved));
            assert!(notes(&store).is_empty());
            assert_eq!(note(&store, 1)["repeated"], true, "the reservation is used");
        }
        assert_eq!(notes(&store).len(), 1);
    }

    #[test]
    fn parallel_repeats_make_one_note() {
        let (_dir, store) = library();
        let ids: Vec<Value> = std::thread::scope(|scope| {
            let calls: Vec<_> = (0..8).map(|n| scope.spawn({ let store = &store; move || note(store, -n)["id"].clone() })).collect();
            calls.into_iter().map(|call| call.join().unwrap()).collect()
        });
        assert!(ids.iter().all(|id| *id == ids[0]));
        assert_eq!(notes(&store).len(), 1);
        // The request that began first got the lock last.
        assert_eq!(note(&store, -9)["repeated"], true);
    }

    /// Runs as a program of its own for the test below.
    #[test]
    fn child_that_saves_until_it_is_killed() {
        let Some(base) = std::env::var_os("WIMM_TEST_KILLED_SAVES") else { return };
        let store = Store::at(base);
        for index in 0.. {
            create(&store, "Т", &format!("запись {}", index % 10), at(0)).unwrap();
            if index % 10 == 9 {
                // So that every round saves.
                for file in notes(&store) {
                    fs::remove_file(&file).unwrap();
                    let _ = fs::remove_file(sidecar_path(&file));
                }
            }
        }
    }

    #[test]
    fn a_killed_program_leaves_no_second_or_half_note() {
        use std::process::{Command, Stdio};
        let (dir, store) = library();
        for round in 0..25 {
            let mut child = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "phone_create::tests::child_that_saves_until_it_is_killed"])
                .env("WIMM_TEST_KILLED_SAVES", dir.path())
                .stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
            std::thread::sleep(std::time::Duration::from_millis(40 + round * 7));
            child.kill().unwrap();
            child.wait().unwrap();
            let mut ids = HashSet::new();
            for index in 0..10 {
                let body = format!("запись {index}");
                let saved = create(&store, "Т", &body, at(0)).unwrap();
                let file = store.recordings_dir().join(saved["file"].as_str().unwrap());
                assert_eq!(fs::read_to_string(&file).unwrap(), body);
                assert_eq!(meta(&file)["origin"]["channel"], "phone-relay");
                ids.insert(saved["id"].to_string());
            }
            assert_eq!((ids.len(), notes(&store).len()), (10, 10), "round {round}");
        }
    }
}
