//! Trash requests: the user's "move these notes to Wimm's Trash", asked through
//! an agent. This side never moves a library file, writes a sidecar or touches
//! the sync ledger: it checks the names, shows what would go, and leaves an
//! immutable request. Studio carries it out with its own delete (files into
//! `Trash/`, tombstone through its one sync engine, the only process that may
//! reach iCloud) and answers with a receipt. While Studio is closed the request
//! waits; it can be cancelled until Studio claims it.
//!
//! One request is one file in the queue, and its state is its extension. Every
//! change of state is an atomic rename of the `.request` file, so a cancel and
//! Studio's claim can never both win:
//!
//! - `<id>.request`      waiting (written here, read by Studio)
//! - `<id>.cancelled`    cancelled before Studio took it (here)
//! - `<id>.claimed`      taken by Studio, being carried out
//! - `<id>.receipt.json` Studio's answer, one entry per name
//!
//! On the Mac the queue is `<library>/Requests/trash`. On a mirror (a library
//! with `.wimm-outbox`, e.g. Windows) the request goes to `<Outbox>/trash` and
//! `sync_mirror.sh` carries it, and any `<id>.cancel` marker, to the Mac
//! (`import`); receipts come back into `<library>/Receipts/trash`.
//! The Swift reader of this contract is `NoteTrashRequests` (WimmInfrastructure).

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{bail, ensure, Context, Result};
use chrono::{DateTime, Duration, Local, SecondsFormat};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::identity::date_from_file_name;
use crate::store::{file_base, is_sidecar_name, sidecar_path, strip_derived_audio_suffix, Store};
use crate::NoteKind;

/// At most this many notes in one request: a mistake stays small.
pub const MAX_NOTES: usize = 25;
/// Studio refuses a request older than this.
pub const LIFETIME_HOURS: i64 = 24;
/// Posted (Darwin notify) after a request lands on the Mac; Studio listens.
pub const STUDIO_WAKE: &str = "com.micha.wimm.studio.trashRequests";

const REQUEST: &str = "request";
const CANCELLED: &str = "cancelled";
const CLAIMED: &str = "claimed";
const CANCEL_MARK: &str = "cancel";
const RECEIPT_SUFFIX: &str = ".receipt.json";
const MAX_FILE_BYTES: u64 = 1_000_000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Request {
    pub version: u8,
    pub id: String,
    pub created_at: String,
    pub expires_at: String,
    pub names: Vec<String>,
    /// `mac` or `mirror`: where the request was made.
    pub origin: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Receipt {
    pub version: u8,
    pub id: String,
    pub finished_at: String,
    /// `done`, `expired` or `invalid`.
    pub status: String,
    #[serde(default)]
    pub notes: Vec<ReceiptNote>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReceiptNote {
    pub name: String,
    /// `trashed` or `refused`.
    pub result: String,
    /// For a trashed note: `sent`, `queued` (iCloud later), `local` (never in iCloud) or
    /// `failed` (it is in Trash here, and iCloud does not know).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Rejection {
    NotAName,
    Duplicate,
    NotANote,
    NotFound,
}

impl Rejection {
    pub fn text(&self) -> &'static str {
        match self {
            Rejection::NotAName => "not a plain file name",
            Rejection::Duplicate => "listed twice",
            Rejection::NotANote => "sidecar or derived file, not a note",
            Rejection::NotFound => "not found in Recordings",
        }
    }
}

#[derive(Debug, Clone)]
pub struct PlannedNote {
    pub name: String,
    pub kind: NoteKind,
    pub date: Option<DateTime<Local>>,
}

#[derive(Debug, Default)]
pub struct Plan {
    pub notes: Vec<PlannedNote>,
    pub rejected: Vec<(String, Rejection)>,
}

/// Checks the names the user gave against the library. On a mirror the audio,
/// image and PDF originals are not copied, so a note counts as present when its
/// file or its sidecar is there.
pub fn plan(store: &Store, names: &[String]) -> Plan {
    let is_mirror = is_mirror(store).unwrap_or(false);
    let recordings = store.recordings_dir();
    let mut plan = Plan::default();
    let mut seen = std::collections::HashSet::new();
    for raw in names {
        let name = raw.trim();
        if name.is_empty() {
            continue;
        }
        if name.contains('/') || name.contains('\\') || name == "." || name == ".." || name.starts_with('.') {
            plan.rejected.push((name.into(), Rejection::NotAName));
            continue;
        }
        if !seen.insert(name.to_string()) {
            plan.rejected.push((name.into(), Rejection::Duplicate));
            continue;
        }
        let path = recordings.join(name);
        let base = file_base(&path);
        if is_sidecar_name(name) || strip_derived_audio_suffix(&base) != base {
            plan.rejected.push((name.into(), Rejection::NotANote));
            continue;
        }
        if !(path.is_file() || is_mirror && sidecar_path(&path).is_file()) {
            plan.rejected.push((name.into(), Rejection::NotFound));
            continue;
        }
        plan.notes.push(PlannedNote { name: name.into(), kind: NoteKind::of(&path), date: date_from_file_name(&path) });
    }
    plan
}

/// True when this library is a mirror: requests go to the Outbox, not to Studio.
pub fn is_mirror(store: &Store) -> Result<bool> {
    Ok(crate::outbox::directory(store)?.is_some())
}

/// Where this side writes requests.
pub fn queue_dir(store: &Store) -> Result<PathBuf> {
    Ok(match crate::outbox::directory(store)? {
        Some(outbox) => outbox.join("trash"),
        None => mac_queue(store),
    })
}

/// Where this side finds Studio's receipts.
pub fn receipts_dir(store: &Store) -> Result<PathBuf> {
    Ok(if is_mirror(store)? { store.base_dir().join("Receipts").join("trash") } else { mac_queue(store) })
}

fn mac_queue(store: &Store) -> PathBuf {
    store.base_dir().join("Requests").join("trash")
}

fn state_path(dir: &Path, id: &str, state: &str) -> PathBuf {
    dir.join(format!("{id}.{state}"))
}

fn receipt_path(dir: &Path, id: &str) -> PathBuf {
    dir.join(format!("{id}{RECEIPT_SUFFIX}"))
}

fn durable_new(path: &Path, bytes: &[u8]) -> Result<()> {
    let tmp = path.with_extension(format!("tmp-{}", Uuid::new_v4().simple()));
    {
        let mut file = fs::File::create_new(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    // A hard link refuses an existing target on every platform: never replace a request.
    let linked = fs::hard_link(&tmp, path);
    let _ = fs::remove_file(&tmp);
    linked.with_context(|| format!("writing {}", path.display()))
}

/// Writes a request for the planned notes. Refuses when any name was rejected:
/// the user approved this exact list.
pub fn submit(store: &Store, plan: &Plan, now: DateTime<Local>) -> Result<Request> {
    ensure!(plan.rejected.is_empty(), "some names were rejected; nothing was queued");
    ensure!(!plan.notes.is_empty(), "no notes to move");
    ensure!(plan.notes.len() <= MAX_NOTES, "at most {MAX_NOTES} notes per request");
    let request = Request {
        version: 1,
        id: Uuid::new_v4().to_string(),
        // Whole seconds: Studio's ISO 8601 reader takes no nanoseconds.
        created_at: now.to_rfc3339_opts(SecondsFormat::Secs, false),
        expires_at: (now + Duration::hours(LIFETIME_HOURS)).to_rfc3339_opts(SecondsFormat::Secs, false),
        names: plan.notes.iter().map(|n| n.name.clone()).collect(),
        origin: if is_mirror(store)? { "mirror".into() } else { "mac".into() },
    };
    let dir = queue_dir(store)?;
    fs::create_dir_all(&dir)?;
    durable_new(&state_path(&dir, &request.id, REQUEST), &serde_json::to_vec_pretty(&request)?)?;
    Ok(request)
}

fn read_request(path: &Path) -> Result<Request> {
    let meta = fs::symlink_metadata(path)?;
    ensure!(meta.is_file() && meta.len() < MAX_FILE_BYTES, "invalid request file");
    let request: Request = serde_json::from_slice(&fs::read(path)?)?;
    let id = Uuid::parse_str(&request.id)?;
    ensure!(request.version == 1 && request.id == id.to_string(), "invalid version or id");
    ensure!(path.file_stem().and_then(|s| s.to_str()) == Some(request.id.as_str()), "file name and id differ");
    ensure!(!request.names.is_empty() && request.names.len() <= MAX_NOTES, "invalid name count");
    ensure!(matches!(request.origin.as_str(), "mac" | "mirror"), "invalid origin");
    DateTime::parse_from_rfc3339(&request.created_at)?;
    DateTime::parse_from_rfc3339(&request.expires_at)?;
    Ok(request)
}

fn files_with(dir: &Path, suffix: &str) -> Result<Vec<PathBuf>> {
    if !dir.try_exists()? {
        return Ok(vec![]);
    }
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.ends_with(suffix)))
        .collect();
    paths.sort();
    Ok(paths)
}

/// Requests written here and not yet taken (by Studio, or by the mirror pull).
pub fn waiting(store: &Store) -> Result<Vec<Request>> {
    let mut out = Vec::new();
    for path in files_with(&queue_dir(store)?, &format!(".{REQUEST}"))? {
        match read_request(&path) {
            Ok(request) => out.push(request),
            Err(e) => eprintln!("Skipping {}: {e:#}", path.display()),
        }
    }
    out.sort_by(|a, b| a.created_at.cmp(&b.created_at));
    Ok(out)
}

/// Studio's receipts, newest first.
pub fn receipts(store: &Store) -> Result<Vec<Receipt>> {
    let mut out: Vec<Receipt> = Vec::new();
    for path in files_with(&receipts_dir(store)?, RECEIPT_SUFFIX)? {
        match fs::read(&path).map_err(anyhow::Error::from).and_then(|b| Ok(serde_json::from_slice(&b)?)) {
            Ok(receipt) => out.push(receipt),
            Err(e) => eprintln!("Skipping {}: {e:#}", path.display()),
        }
    }
    out.sort_by(|a, b| b.finished_at.cmp(&a.finished_at));
    Ok(out)
}

pub fn receipt(store: &Store, id: &str) -> Result<Option<Receipt>> {
    let path = receipt_path(&receipts_dir(store)?, id);
    if !path.try_exists()? {
        return Ok(None);
    }
    Ok(Some(serde_json::from_slice(&fs::read(path)?)?))
}

#[derive(Debug, PartialEq, Eq)]
pub enum CancelOutcome {
    /// It will never run.
    Cancelled,
    /// A mirror request already on its way to the Mac: the cancel follows it and
    /// wins unless Studio takes the request first (see the receipt).
    CancelSent,
    AlreadyCancelled,
    /// Studio has taken it or finished it.
    TooLate,
}

/// Cancels a waiting request. On the Mac: the rename from `.request` to
/// `.cancelled`, which Studio's claim cannot follow. On a mirror the same rename
/// in the Outbox, plus a `.cancel` marker the pull carries to the Mac in case
/// the request has already left.
pub fn cancel(store: &Store, id: &str) -> Result<CancelOutcome> {
    let id = Uuid::parse_str(id.trim()).context("not a request id")?.to_string();
    let dir = queue_dir(store)?;
    if receipt_path(&receipts_dir(store)?, &id).try_exists()? {
        return Ok(CancelOutcome::TooLate);
    }
    if is_mirror(store)? {
        fs::create_dir_all(&dir)?;
        let mark = state_path(&dir, &id, CANCEL_MARK);
        if !mark.try_exists()? {
            durable_new(&mark, id.as_bytes())?;
        }
        return Ok(match fs::rename(state_path(&dir, &id, REQUEST), state_path(&dir, &id, CANCELLED)) {
            Ok(()) => CancelOutcome::Cancelled,
            Err(_) => CancelOutcome::CancelSent,
        });
    }
    cancel_on_mac(&dir, &id)
}

fn cancel_on_mac(dir: &Path, id: &str) -> Result<CancelOutcome> {
    let request = state_path(dir, id, REQUEST);
    let cancelled = state_path(dir, id, CANCELLED);
    if request.try_exists()? {
        if cancelled.try_exists()? {
            fs::remove_file(&request)?;
            return Ok(CancelOutcome::AlreadyCancelled);
        }
        // Atomic: Studio claims by renaming the same `.request` file.
        return Ok(match fs::rename(&request, &cancelled) {
            Ok(()) => CancelOutcome::Cancelled,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => CancelOutcome::TooLate,
            Err(e) => return Err(e.into()),
        });
    }
    if cancelled.try_exists()? {
        return Ok(CancelOutcome::AlreadyCancelled);
    }
    if state_path(dir, id, CLAIMED).try_exists()? || receipt_path(dir, id).try_exists()? {
        return Ok(CancelOutcome::TooLate);
    }
    bail!("no request {id}")
}

/// The Mac side of the mirror pull: copies requests and cancel markers that
/// the mirror pass (`mirror.rs`, or `sync_mirror.sh`) fetched into `dir` into
/// this library's queue. Returns the
/// file names that may leave the mirror's Outbox (delivered, or already known).
pub fn import(store: &Store, dir: &Path) -> Result<Vec<String>> {
    ensure!(!is_mirror(store)?, "cannot import into a mirror");
    let queue = mac_queue(store);
    fs::create_dir_all(&queue)?;
    let mut ack = Vec::new();
    // Requests first: a cancel fetched in the same batch then finds its request.
    for path in files_with(dir, &format!(".{REQUEST}"))? {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        match import_request(&queue, &path) {
            Ok(()) => ack.push(name),
            Err(e) => eprintln!("Retaining {}: {e:#}", path.display()),
        }
    }
    for path in files_with(dir, &format!(".{CANCEL_MARK}"))? {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        match import_cancel(&queue, &path) {
            Ok(()) => ack.push(name),
            Err(e) => eprintln!("Retaining {}: {e:#}", path.display()),
        }
    }
    Ok(ack)
}

fn import_request(queue: &Path, path: &Path) -> Result<()> {
    let request = read_request(path)?;
    ensure!(request.origin == "mirror", "only mirror requests are imported");
    let id = &request.id;
    let known = [REQUEST, CANCELLED, CLAIMED].iter().any(|s| state_path(queue, id, s).exists())
        || receipt_path(queue, id).exists();
    if !known {
        durable_new(&state_path(queue, id, REQUEST), &serde_json::to_vec_pretty(&request)?)?;
    }
    Ok(())
}

fn import_cancel(queue: &Path, path: &Path) -> Result<()> {
    let id = path.file_stem().and_then(|s| s.to_str()).context("bad name")?;
    let id = Uuid::parse_str(id)?.to_string();
    match cancel_on_mac(queue, &id) {
        Ok(_) => Ok(()),
        // The request never reached the Mac: keep it from ever running here.
        Err(_) => {
            let cancelled = state_path(queue, &id, CANCELLED);
            if !cancelled.exists() {
                durable_new(&cancelled, id.as_bytes())?;
            }
            Ok(())
        }
    }
}

/// A request that Studio has taken: these notes are to go, one by one, and then `finish`.
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct Claimed {
    pub id: String,
    pub names: Vec<String>,
}

/// Answered and cancelled requests are kept this long.
const KEPT_DAYS: u64 = 30;

/// Takes the next request in which there is something to do. One that says nothing, has
/// expired or names no note is answered here. A request that was taken and never answered
/// comes first: Studio was interrupted, and what it had already moved is found no more.
pub fn claim(store: &Store, now: DateTime<Local>) -> Result<Option<Claimed>> {
    let dir = mac_queue(store);
    remove_old(&dir)?;
    for path in files_with(&dir, &format!(".{CLAIMED}"))? {
        let id = file_base(&path);
        if receipt_path(&dir, &id).try_exists()? {
            // Answered, and stopped before it was taken away.
            fs::remove_file(&path)?;
        } else if let Some(claimed) = open(store, &dir, &id, now)? {
            return Ok(Some(claimed));
        }
    }
    for path in files_with(&dir, &format!(".{REQUEST}"))? {
        let id = file_base(&path);
        if state_path(&dir, &id, CANCELLED).try_exists()? {
            fs::remove_file(&path)?;
            continue;
        }
        // The same rename that a cancel makes, so only one of them succeeds.
        if fs::rename(&path, state_path(&dir, &id, CLAIMED)).is_err() {
            continue;
        }
        if let Some(claimed) = open(store, &dir, &id, now)? {
            return Ok(Some(claimed));
        }
    }
    Ok(None)
}

fn open(store: &Store, dir: &Path, id: &str, now: DateTime<Local>) -> Result<Option<Claimed>> {
    let Ok(request) = read_request(&state_path(dir, id, CLAIMED)) else {
        answer(dir, id, "invalid", vec![], now)?;
        return Ok(None);
    };
    if DateTime::parse_from_rfc3339(&request.expires_at)? < now {
        let refuse = |name: &String| refused(name, "request expired");
        answer(dir, id, "expired", request.names.iter().map(refuse).collect(), now)?;
        return Ok(None);
    }
    let names: Vec<String> = plan(store, &request.names).notes.into_iter().map(|note| note.name).collect();
    if names.is_empty() {
        finish(store, id, vec![], now)?;
        return Ok(None);
    }
    Ok(Some(Claimed { id: id.into(), names }))
}

/// Answers a taken request: `done` is what became of the notes that `claim` named.
pub fn finish(store: &Store, id: &str, done: Vec<ReceiptNote>, now: DateTime<Local>) -> Result<Receipt> {
    let dir = mac_queue(store);
    let request = read_request(&state_path(&dir, id, CLAIMED))?;
    let mut notes: Vec<ReceiptNote> = Vec::new();
    for name in request.names.iter().map(|name| name.trim()) {
        if name.is_empty() || notes.iter().any(|note| note.name == name) {
            continue;
        }
        let result = done.iter().find(|note| note.name == name).cloned();
        notes.push(result.unwrap_or_else(|| {
            let why = plan(store, &[name.to_string()]).rejected.first().map(|(_, why)| why.text());
            refused(name, why.unwrap_or("could not be moved to Trash"))
        }));
    }
    answer(&dir, id, "done", notes, now)
}

fn refused(name: &str, reason: &str) -> ReceiptNote {
    ReceiptNote { name: name.into(), result: "refused".into(), cloud: None, reason: Some(reason.into()) }
}

/// The request goes only once its receipt is there.
fn answer(dir: &Path, id: &str, status: &str, notes: Vec<ReceiptNote>, now: DateTime<Local>) -> Result<Receipt> {
    let finished_at = now.to_rfc3339_opts(SecondsFormat::Secs, false);
    let receipt = Receipt { version: 1, id: id.into(), finished_at, status: status.into(), notes };
    crate::sidecar::write_atomically(&receipt_path(dir, id), &serde_json::to_vec_pretty(&receipt)?, None)?;
    fs::remove_file(state_path(dir, id, CLAIMED))?;
    Ok(receipt)
}

fn remove_old(dir: &Path) -> Result<()> {
    let kept = std::time::Duration::from_secs(KEPT_DAYS * 24 * 3600);
    for path in files_with(dir, RECEIPT_SUFFIX)?.into_iter().chain(files_with(dir, &format!(".{CANCELLED}"))?) {
        let age = fs::metadata(&path)?.modified()?.elapsed().unwrap_or_default();
        if age > kept {
            fs::remove_file(&path)?;
        }
    }
    Ok(())
}

/// Tells a running Studio to look at the queue now (it also looks at launch
/// and every few minutes). Nothing happens when Studio is not running.
#[cfg(target_os = "macos")]
pub fn wake_studio() {
    extern "C" {
        fn notify_post(name: *const std::ffi::c_char) -> u32;
    }
    if let Ok(name) = std::ffi::CString::new(STUDIO_WAKE) {
        // SAFETY: a valid C string that lives through the call.
        unsafe {
            notify_post(name.as_ptr());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        (dir, store)
    }

    fn note(store: &Store, name: &str) {
        let path = store.recordings_dir().join(name);
        fs::write(&path, "x").unwrap();
        fs::write(sidecar_path(&path), "{}").unwrap();
    }

    #[test]
    fn plan_takes_only_plain_existing_note_names() {
        let (_dir, store) = library();
        note(&store, "Wimm_2026-01-02_03-04-05_AAAA0001.aac");
        let names: Vec<String> = [
            "Wimm_2026-01-02_03-04-05_AAAA0001.aac",
            "Wimm_2026-01-02_03-04-05_AAAA0001.aac",
            "../x.aac",
            "Wimm_2026-01-02_03-04-05_AAAA0001.meta.json",
            "Wimm_2026-01-02_03-04-05_AAAA0001_micro.m4a",
            "missing.txt",
            "  ",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let plan = plan(&store, &names);
        assert_eq!(plan.notes.len(), 1);
        assert_eq!(plan.notes[0].kind, NoteKind::Audio);
        assert!(plan.notes[0].date.is_some());
        let reasons: Vec<_> = plan.rejected.iter().map(|r| r.1.clone()).collect();
        assert_eq!(
            reasons,
            vec![Rejection::Duplicate, Rejection::NotAName, Rejection::NotANote, Rejection::NotANote, Rejection::NotFound]
        );
    }

    #[test]
    fn mirror_counts_a_note_whose_original_was_not_copied() {
        let (dir, store) = library();
        fs::write(dir.path().join(".wimm-outbox"), "").unwrap();
        let audio = store.recordings_dir().join("Wimm_2026-01-02_03-04-05_AAAA0002.aac");
        fs::write(sidecar_path(&audio), "{}").unwrap();
        let plan = plan(&store, &["Wimm_2026-01-02_03-04-05_AAAA0002.aac".into()]);
        assert_eq!(plan.notes.len(), 1);
    }

    #[test]
    fn submit_refuses_a_list_with_a_rejected_name_and_never_touches_notes() {
        let (_dir, store) = library();
        note(&store, "Wimm_2026-01-02_03-04-05_AAAA0003.txt");
        let bad = plan(&store, &["Wimm_2026-01-02_03-04-05_AAAA0003.txt".into(), "nope.txt".into()]);
        assert!(submit(&store, &bad, Local::now()).is_err());
        assert!(waiting(&store).unwrap().is_empty());

        let good = plan(&store, &["Wimm_2026-01-02_03-04-05_AAAA0003.txt".into()]);
        let request = submit(&store, &good, Local::now()).unwrap();
        assert_eq!(request.origin, "mac");
        assert_eq!(waiting(&store).unwrap(), vec![request.clone()]);
        assert!(store.recordings_dir().join("Wimm_2026-01-02_03-04-05_AAAA0003.txt").exists());
        assert!(fs::read_dir(store.trash_dir()).unwrap().next().is_none());
        assert!(mac_queue(&store).join(format!("{}.request", request.id)).exists());
    }

    #[test]
    fn cancel_wins_or_loses_against_the_claim_atomically() {
        let (_dir, store) = library();
        note(&store, "Wimm_2026-01-02_03-04-05_AAAA0004.txt");
        let names = vec!["Wimm_2026-01-02_03-04-05_AAAA0004.txt".to_string()];
        let first = submit(&store, &plan(&store, &names), Local::now()).unwrap();
        assert_eq!(cancel(&store, &first.id).unwrap(), CancelOutcome::Cancelled);
        assert_eq!(cancel(&store, &first.id).unwrap(), CancelOutcome::AlreadyCancelled);
        assert!(waiting(&store).unwrap().is_empty());

        let second = submit(&store, &plan(&store, &names), Local::now()).unwrap();
        let queue = mac_queue(&store);
        // Studio's claim.
        fs::rename(queue.join(format!("{}.request", second.id)), queue.join(format!("{}.claimed", second.id))).unwrap();
        assert_eq!(cancel(&store, &second.id).unwrap(), CancelOutcome::TooLate);
        assert!(cancel(&store, &Uuid::new_v4().to_string()).is_err());
        assert!(cancel(&store, "not-an-id").is_err());
    }

    #[test]
    fn mirror_request_travels_to_the_mac_and_a_late_cancel_follows_it() {
        let mirror_dir = tempfile::tempdir().unwrap();
        let mirror = Store::at(mirror_dir.path());
        mirror.ensure_dirs().unwrap();
        fs::write(mirror_dir.path().join(".wimm-outbox"), "").unwrap();
        note(&mirror, "Wimm_2026-01-02_03-04-05_AAAA0005.md");
        let names = vec!["Wimm_2026-01-02_03-04-05_AAAA0005.md".to_string()];
        let request = submit(&mirror, &plan(&mirror, &names), Local::now()).unwrap();
        assert_eq!(request.origin, "mirror");
        let outbox = queue_dir(&mirror).unwrap();
        // The store resolves its base (macOS temp dirs sit behind /var → /private/var).
        assert!(outbox.starts_with(mirror.base_dir().join("Outbox")));

        let (_mac_dir, mac) = library();
        // The pull fetched the request; it is delivered once, then acknowledged again.
        let ack = import(&mac, &outbox).unwrap();
        assert_eq!(ack, vec![format!("{}.request", request.id)]);
        assert_eq!(import(&mac, &outbox).unwrap(), ack);
        assert_eq!(waiting(&mac).unwrap().len(), 1);
        assert!(import(&mirror, &outbox).is_err());

        // The request already left the Outbox when the user cancels on the mirror.
        fs::remove_file(outbox.join(format!("{}.request", request.id))).unwrap();
        assert_eq!(cancel(&mirror, &request.id).unwrap(), CancelOutcome::CancelSent);
        assert_eq!(import(&mac, &outbox).unwrap(), vec![format!("{}.cancel", request.id)]);
        assert!(waiting(&mac).unwrap().is_empty());
        assert!(mac_queue(&mac).join(format!("{}.cancelled", request.id)).exists());
    }

    #[test]
    fn a_cancel_that_arrives_first_keeps_the_request_from_running() {
        let (_mac_dir, mac) = library();
        let fetched = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4().to_string();
        fs::write(fetched.path().join(format!("{id}.cancel")), &id).unwrap();
        import(&mac, fetched.path()).unwrap();
        let now = Local::now();
        let request = Request {
            version: 1,
            id: id.clone(),
            created_at: now.to_rfc3339(),
            expires_at: (now + Duration::hours(1)).to_rfc3339(),
            names: vec!["Wimm_2026-01-02_03-04-05_AAAA0006.md".into()],
            origin: "mirror".into(),
        };
        fs::write(fetched.path().join(format!("{id}.request")), serde_json::to_vec(&request).unwrap()).unwrap();
        import(&mac, fetched.path()).unwrap();
        assert!(waiting(&mac).unwrap().is_empty());
    }

    #[test]
    fn studio_takes_a_request_once_and_answers_every_name() {
        let (_dir, store) = library();
        let names = ["a.m4a", "b.m4a"].map(String::from);
        names.iter().for_each(|name| note(&store, name));
        let now = Local::now();
        let request = submit(&store, &plan(&store, &names), now).unwrap();
        fs::remove_file(store.recordings_dir().join("b.m4a")).unwrap();
        let claimed = claim(&store, now).unwrap().unwrap();
        assert_eq!((claimed.id.as_str(), claimed.names.as_slice()), (request.id.as_str(), &names[..1]));
        assert_eq!(cancel(&store, &request.id).unwrap(), CancelOutcome::TooLate);
        // Interrupted, it is taken up again.
        assert_eq!(claim(&store, now).unwrap(), Some(claimed));
        let done = ReceiptNote { name: "a.m4a".into(), result: "trashed".into(), cloud: Some("sent".into()), reason: None };
        let answer = finish(&store, &request.id, vec![done.clone()], now).unwrap();
        assert_eq!(answer.notes, [done, refused("b.m4a", "not found in Recordings")]);
        assert_eq!(receipt(&store, &request.id).unwrap(), Some(answer));
        assert_eq!(claim(&store, now).unwrap(), None);
    }

    #[test]
    fn what_needs_no_studio_is_answered_at_once() {
        let (_dir, store) = library();
        note(&store, "a.m4a");
        let now = Local::now();
        let submit = || submit(&store, &plan(&store, &["a.m4a".to_string()]), now).unwrap();
        let expired = submit();
        assert_eq!(claim(&store, now + Duration::hours(25)).unwrap(), None);
        let answer = receipt(&store, &expired.id).unwrap().unwrap();
        assert_eq!((answer.status.as_str(), answer.notes), ("expired", vec![refused("a.m4a", "request expired")]));
        let broken = submit();
        fs::write(state_path(&mac_queue(&store), &broken.id, REQUEST), "{}").unwrap();
        assert_eq!(claim(&store, now).unwrap(), None);
        assert_eq!(receipt(&store, &broken.id).unwrap().unwrap().status, "invalid");
        let gone = submit();
        fs::remove_file(store.recordings_dir().join("a.m4a")).unwrap();
        assert_eq!(claim(&store, now).unwrap(), None);
        assert_eq!(receipt(&store, &gone.id).unwrap().unwrap().notes, [refused("a.m4a", "not found in Recordings")]);
    }
}
