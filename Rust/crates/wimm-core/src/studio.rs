//! Versioned in-process ABI for Studio, `wimm-cli`, the iPhone app and its notification
//! and share extensions: four functions, JSON requests and answers. Swift checks the exchange lease and private mode before
//! a call and before publishing its answer, and states private mode in every
//! request that reads notes. No user defaults subprocess.
//!
//! Every call answers `{"ok":{…}}` or `{"error":{"code":…,"message":…}}`. An
//! error's text is fixed by its code, so it never carries note text, a path, an
//! ID or the request.
use crate::agents_ops;
use crate::alena::{self, Alena};
#[cfg(target_os = "macos")]
use crate::holds;
use crate::library::{trashed_notes, SnapshotError, StudioLibrary};
use crate::library_view::Views;
use crate::conversation::{self, Conversations};
use crate::document_ops;
use crate::family::Fault;
use crate::journals_ops;
use crate::model::{self, ModelError, Models};
use crate::money_ops;
use crate::note_change;
use crate::note_edit;
use crate::open_items;
use crate::phone::{self, PhoneError};
use crate::phone_copy;
use crate::phone_create::{self, Moment};
use crate::phone_document;
use crate::prepare;
use crate::recall::{self, SearchSnapshot};
use crate::reconcile;
use crate::registry;
use crate::session;
use crate::share_import;
use crate::sidecar::Refusal;
use crate::sync;
use crate::trash;
use crate::trash_files;
use crate::view_ops;
use crate::waiting;
use crate::workspace_transfer;
use crate::Store;
use chrono::{DateTime, FixedOffset, Local, Utc};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

/// Grows with every change that a caller of the secretary's operations must have:
/// `SecretaryCore.interface` in Swift says what that program needs.
const SECRETARY_INTERFACE: u32 = 12;

/// One library root: its cache and the snapshots still in use. Calls may come
/// from several threads at once, but none during or after `close`.
struct Core {
    store: Store,
    library: Mutex<StudioLibrary>,
    snapshots: Mutex<Snapshots>,
    /// Each has a lock of its own, which is never held together with `library`.
    views: Mutex<Views>,
    /// Held while the document is read: several pushes at once would each hold a
    /// parsed one, and the extension has little memory.
    document: Mutex<()>,
    models: Models,
    conversations: Conversations,
    alena: Alena,
}

/// Snapshots stay valid across refreshes until they are released. Numbers are
/// not reused within a core, and mean nothing in another one.
#[derive(Default)]
struct Snapshots {
    last: u64,
    open: HashMap<u64, Arc<SearchSnapshot>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Failure {
    PrivateMode,
    InvalidRequest,
    UnknownOp,
    UnknownSnapshot,
    UnknownView,
    LibraryMissing,
    LibraryUnreadable,
    PhoneSnapshotMissing,
    PhoneSnapshotLocked,
    PhoneSnapshotOutdated,
    PhoneSnapshotNotWritten,
    CreateDisabled,
    NoteNotSaved,
    NoteMissing,
    NoteLocked,
    NoteUnreadable,
    NoteChanged,
    UnknownExchange,
    NotOpen,
    SyncLedger,
    Internal,
}

impl From<alena::Fault> for Failure {
    fn from(fault: alena::Fault) -> Failure {
        match fault {
            alena::Fault::PrivateMode => Failure::PrivateMode,
            alena::Fault::Invalid => Failure::InvalidRequest,
            alena::Fault::UnknownOp => Failure::UnknownOp,
            alena::Fault::NotOpen => Failure::NotOpen,
            alena::Fault::UnknownExchange => Failure::UnknownExchange,
            alena::Fault::LibraryMissing => Failure::LibraryMissing,
            alena::Fault::LibraryUnreadable => Failure::LibraryUnreadable,
        }
    }
}

impl From<Fault> for Failure {
    fn from(fault: Fault) -> Failure {
        match fault {
            Fault::PrivateMode => Failure::PrivateMode,
            Fault::Invalid => Failure::InvalidRequest,
            Fault::UnknownOp => Failure::UnknownOp,
            Fault::UnknownSnapshot => Failure::UnknownSnapshot,
            Fault::UnknownView => Failure::UnknownView,
            Fault::LibraryMissing => Failure::LibraryMissing,
            Fault::LibraryUnreadable => Failure::LibraryUnreadable,
            Fault::Note(refusal) => refusal.into(),
        }
    }
}

impl From<ModelError> for Failure {
    fn from(error: ModelError) -> Failure {
        match error {
            ModelError::Invalid => Failure::InvalidRequest,
            ModelError::UnknownExchange => Failure::UnknownExchange,
        }
    }
}

impl From<conversation::Fault> for Failure {
    fn from(fault: conversation::Fault) -> Failure {
        match fault {
            conversation::Fault::Invalid => Failure::InvalidRequest,
            conversation::Fault::Unknown => Failure::UnknownExchange,
            conversation::Fault::Broken => Failure::Internal,
            conversation::Fault::LibraryMissing => Failure::LibraryMissing,
            conversation::Fault::LibraryUnreadable => Failure::LibraryUnreadable,
        }
    }
}

impl From<PhoneError> for Failure {
    fn from(error: PhoneError) -> Failure {
        match error {
            PhoneError::Missing => Failure::PhoneSnapshotMissing,
            PhoneError::Locked => Failure::PhoneSnapshotLocked,
            PhoneError::Outdated => Failure::PhoneSnapshotOutdated,
            PhoneError::NotWritten => Failure::PhoneSnapshotNotWritten,
            PhoneError::InvalidRequest => Failure::InvalidRequest,
            PhoneError::LibraryMissing => Failure::LibraryMissing,
            PhoneError::LibraryUnreadable => Failure::LibraryUnreadable,
            PhoneError::CreateDisabled => Failure::CreateDisabled,
            PhoneError::NotSaved => Failure::NoteNotSaved,
        }
    }
}

impl From<Refusal> for Failure {
    fn from(refusal: Refusal) -> Failure {
        match refusal {
            Refusal::Missing => Failure::NoteMissing,
            Refusal::Locked => Failure::NoteLocked,
            Refusal::Unreadable => Failure::NoteUnreadable,
            Refusal::Changed => Failure::NoteChanged,
            Refusal::NotSaved => Failure::NoteNotSaved,
        }
    }
}

impl Failure {
    fn code(self) -> &'static str {
        match self {
            Failure::PrivateMode => "private_mode",
            Failure::InvalidRequest => "invalid_request",
            Failure::UnknownOp => "unknown_op",
            Failure::UnknownSnapshot => "unknown_snapshot",
            Failure::UnknownView => "unknown_view",
            Failure::LibraryMissing => "library_missing",
            Failure::LibraryUnreadable => "library_unreadable",
            Failure::PhoneSnapshotMissing => "phone_snapshot_missing",
            Failure::PhoneSnapshotLocked => "phone_snapshot_locked",
            Failure::PhoneSnapshotOutdated => "phone_snapshot_outdated",
            Failure::PhoneSnapshotNotWritten => "phone_snapshot_not_written",
            Failure::CreateDisabled => "create_disabled",
            Failure::NoteNotSaved => "note_not_saved",
            Failure::NoteMissing => "note_missing",
            Failure::NoteLocked => "note_locked",
            Failure::NoteUnreadable => "note_unreadable",
            Failure::NoteChanged => "note_changed",
            Failure::UnknownExchange => "unknown_exchange",
            Failure::NotOpen => "not_open",
            Failure::SyncLedger => "sync_ledger",
            Failure::Internal => "internal",
        }
    }

    fn message(self) -> &'static str {
        match self {
            Failure::PrivateMode => "private mode is on or its state was not given",
            Failure::InvalidRequest => "the request is not valid",
            Failure::UnknownOp => "the operation is not known",
            Failure::UnknownSnapshot => "the snapshot is not open",
            Failure::UnknownView => "the view is not open",
            Failure::LibraryMissing => "the library has no Recordings folder",
            Failure::LibraryUnreadable => "the library could not be listed",
            Failure::PhoneSnapshotMissing => "the app has not written the notes for the extension",
            Failure::PhoneSnapshotLocked => "the notes for the extension may not be opened now",
            Failure::PhoneSnapshotOutdated => "the notes for the extension must be written again",
            Failure::PhoneSnapshotNotWritten => "the notes for the extension could not be written",
            Failure::CreateDisabled => "saving is switched off on the phone",
            Failure::NoteNotSaved => "the note could not be saved",
            Failure::NoteMissing => "the note is not in the library",
            Failure::NoteLocked => "the note cannot be locked for a change",
            Failure::NoteUnreadable => "the note could not be read, so it was not changed",
            Failure::NoteChanged => "the note changed meanwhile",
            Failure::UnknownExchange => "the exchange with the model is not open",
            Failure::NotOpen => "the reader or the talk is not open",
            Failure::SyncLedger => "the record of what iCloud has cannot be used until the program starts again",
            Failure::Internal => "the operation failed",
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OpenSnapshot {
    /// File name of the note that asks, "" for none.
    exclude: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Search {
    snapshot: u64,
    query: String,
    since: Option<i64>,
    until: i64,
    offset: usize,
    limit: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Read {
    snapshot: u64,
    /// None: the newest note before `until`.
    id: Option<String>,
    until: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Session {
    snapshot: u64,
    since: i64,
    until: i64,
    bytes: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionPrepare {
    prepare: session::Prepare,
    utc_offset: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AskStart {
    about: conversation::About,
    utc_offset: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AskClose {
    ask: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionApply {
    apply: session::Apply,
    utc_offset: i32,
}

/// One of the two.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionSnapshot {
    run: Option<String>,
    checkpoint: Option<PathBuf>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SecretaryWaiting {
    /// The personal document, whose registry names the notes on hold.
    document: String,
    /// Count from the first note on when no pass has ended yet.
    #[serde(default)]
    from_start: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Release {
    snapshot: u64,
}

/// The dates are milliseconds: Swift reads what the agent wrote and knows the time zone.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneSearch {
    query: String,
    since: Option<i64>,
    until: Option<i64>,
    limit: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneRecent {
    since: Option<i64>,
    until: Option<i64>,
    limit: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneNote {
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneOutline {
    max_depth: Option<i64>,
    offset: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneSection {
    sections: Vec<String>,
    offset: Option<i64>,
    limit_bytes: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneFind {
    queries: Vec<String>,
    limit_bytes: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneOpenItems {
    offset: Option<i64>,
    limit_bytes: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneCreate {
    title: String,
    markdown: String,
    /// Seconds east of UTC, for the time in the file's name.
    utc_offset: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PhoneDraft {
    text: String,
    client: Option<String>,
    allowed: bool,
    test: bool,
    utc_offset: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ModelClose {
    exchange: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Nothing {}

fn fields<T: serde::de::DeserializeOwned>(request: Map<String, Value>) -> Result<T, Failure> {
    serde_json::from_value(Value::Object(request)).map_err(|_| Failure::InvalidRequest)
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn date(ms: i64) -> Result<DateTime<Local>, Failure> {
    DateTime::from_timestamp_millis(ms).map(|d| d.with_timezone(&Local)).ok_or(Failure::InvalidRequest)
}

fn moment(utc_offset: i32) -> Result<Moment, Failure> {
    let zone = FixedOffset::east_opt(utc_offset).ok_or(Failure::InvalidRequest)?;
    Ok(Moment { now: Utc::now(), zone })
}

fn told(answer: Result<String, prepare::Refusal>) -> Result<Value, Failure> {
    match answer {
        Ok(text) => Ok(json!({"text":text})),
        Err(prepare::Refusal::Nothing) => Ok(json!({"nothing":true})),
        Err(prepare::Refusal::Because(reason)) => Ok(json!({"refused":reason})),
        Err(prepare::Refusal::LibraryMissing) => Err(Failure::LibraryMissing),
        Err(prepare::Refusal::LibraryUnreadable) => Err(Failure::LibraryUnreadable),
    }
}

/// Tells two runs of one second apart.
fn tag() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..4].into()
}

fn window(since: Option<i64>, until: i64) -> Result<recall::Window, Failure> {
    Ok(recall::Window { since: since.map(date).transpose()?, until: Some(date(until)?), updated_since: None })
}

fn listing(n: &crate::Note, text: &str) -> Value {
    json!({"id":n.id, "date":n.date.timestamp_millis(), "kind":n.kind.as_str(),
           "speech":n.speech, "preview":text.chars().take(240).collect::<String>()})
}

impl Core {
    fn new(store: Store) -> Core {
        Core { store: store.clone(), library: Mutex::new(StudioLibrary::new(store)), snapshots: Mutex::default(), views: Mutex::default(), document: Mutex::default(),
               models: Models::default(), conversations: Conversations::default(), alena: Alena::default() }
    }

    fn exchange(&self, op: &str, mut request: Map<String, Value>) -> Result<Value, Failure> {
        let store = &self.store;
        let mut at = || {
            let offset = request.remove("utc_offset").and_then(|offset| i32::try_from(offset.as_i64()?).ok()).ok_or(Failure::InvalidRequest)?;
            let Moment { now, zone } = moment(offset)?;
            Ok::<_, Failure>(now.with_timezone(&zone))
        };
        let done = |done: Result<(), String>| done.map(|()| json!({}));
        let answer = match op {
            "workspace_export" => workspace_transfer::export(store, &fields(request)?),
            "workspace_published" => done(workspace_transfer::published(store, fields(request)?)),
            "workspace_offered" => workspace_transfer::offered(store, &fields(request)?),
            "workspace_install" => {
                let now = at()?;
                workspace_transfer::install(store, &fields(request)?, now, &tag())
            }
            "copy_state" => Ok(json!({"state":phone_copy::state(store)})),
            "copy_texts" => Ok(json!({"texts":phone_copy::texts(store)})),
            "copy_acknowledge" => done(phone_copy::acknowledge(store)),
            "copy_offered" => phone_copy::offered(store, &fields(request)?),
            "copy_adopt" => {
                let now = at()?;
                phone_copy::adopt(store, &fields(request)?, now)
            }
            "copy_result" => phone_copy::result(store, &fields(request)?),
            "copy_sent" => done(phone_copy::sent(store, fields(request)?)),
            _ => return Err(Failure::InvalidRequest),
        };
        Ok(answer.unwrap_or_else(|reason| json!({"refused":reason})))
    }

    fn answer(&self, request: &[u8]) -> Result<Value, Failure> {
        let mut request: Map<String, Value> =
            serde_json::from_slice(request).map_err(|_| Failure::InvalidRequest)?;
        let Some(Value::String(op)) = request.remove("op") else {
            return Err(Failure::InvalidRequest);
        };
        // It reads no notes, so it needs no word on private mode.
        if op == "release" {
            let q: Release = fields(request)?;
            let released = lock(&self.snapshots).open.remove(&q.snapshot);
            drop(released);
            return Ok(json!({}));
        }
        // Nor does it matter to what the user adds or writes: these give out no notes and send nothing.
        if op == "share_import" {
            return Ok(share_import::import(&self.store, fields(request)?)?);
        }
        if op == "note_edit" {
            return Ok(note_edit::edit(&self.store, fields(request)?)?);
        }
        if op == "trash_move" || op == "trash_restore" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Asked {
                file: String,
                /// Whether this library is synchronized at all.
                in_cloud: bool,
            }
            let Asked { file, in_cloud } = fields(request)?;
            let moved = match op.as_str() {
                "trash_move" => sync::to_trash(&self.store, &file, in_cloud, Local::now()),
                _ => sync::restore(&self.store, &file, in_cloud, Local::now()),
            };
            return match moved {
                Ok(moved) => Ok(moved),
                Err(trash_files::Refusal::Missing) => Err(Failure::NoteMissing),
                Err(trash_files::Refusal::Stuck(file)) => Ok(json!({"refused":file})),
            };
        }
        if op == "trash_list" {
            let Nothing {} = fields(request)?;
            let files = trashed_notes(&self.store).map_err(|_| Failure::LibraryUnreadable)?;
            return Ok(json!({"files":files}));
        }
        if op == "trash_claim" {
            let Nothing {} = fields(request)?;
            let claimed = trash::claim(&self.store, Local::now()).map_err(|_| Failure::Internal)?;
            return Ok(json!({"request":claimed}));
        }
        if op == "trash_finish" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Asked {
                id: String,
                notes: Vec<trash::ReceiptNote>,
            }
            let Asked { id, notes } = fields(request)?;
            let receipt = trash::finish(&self.store, &id, notes, Local::now()).map_err(|_| Failure::Internal)?;
            return Ok(json!({"receipt":receipt}));
        }
        // The user's own notes between their own devices. Swift asks about private mode before it opens a connection;
        // what came down is still written, and a hand-off still left.
        if ["sync_", "share_", "logs_"].iter().any(|kind| op.starts_with(kind)) {
            return match sync::answer(&self.store, &op, request, Utc::now()) {
                Ok(answer) => Ok(answer),
                Err(sync::Failure::Invalid) => Err(Failure::InvalidRequest),
                Err(sync::Failure::Ledger) => Err(Failure::SyncLedger),
                Err(sync::Failure::Refused(reason)) => Ok(json!({"refused":reason})),
            };
        }
        if op == "note_change" {
            return Ok(note_change::change(&self.store, fields(request)?, Local::now())?);
        }
        // What a caller asks before it relies on this library: `wimm-cli` finds its copy on disk.
        if op == "interface" {
            let Nothing {} = fields(request)?;
            return Ok(json!({"secretary":SECRETARY_INTERFACE}));
        }
        // Studio opens a question's source with it in private mode too. A refusal names rows of the
        // registry, so it goes inside `ok`: an error's text is fixed.
        if op == "secretary_registry" {
            return Ok(match registry::view(&fields(request)?) {
                Ok(text) => json!({"text":text}),
                Err(reason) => json!({"refused":reason}),
            });
        }
        // Counts, two times and no note: whether a pass may run is the caller's question. Marks that
        // cannot be read are refused in words, so they never look like an empty queue.
        if op == "secretary_waiting" {
            let q: SecretaryWaiting = fields(request)?;
            return match waiting::scan(&self.store, Path::new(&q.document), q.from_start) {
                Ok(found) => Ok(json!({"scan":found.map(|found| json!({
                    "boundary":found.boundary.map(|date| date.timestamp_millis()), "pending":found.pending, "unmarked":found.unmarked,
                    // Cut, not rounded: a boundary later than the note would skip it.
                    "oldest":found.oldest.map(|date| date.timestamp_millis()), "bytes":found.bytes,
                }))})),
                Err(waiting::Refusal::Marks(reason)) => Ok(json!({"refused":reason})),
                Err(waiting::Refusal::LibraryMissing) => Err(Failure::LibraryMissing),
                Err(waiting::Refusal::LibraryUnreadable) => Err(Failure::LibraryUnreadable),
            };
        }
        // What a model has already answered is read in any case; `feed` asks about private
        // mode itself before it gives out another request.
        if op == "model_feed" {
            return Ok(self.alena.feed(&self.models, fields(request)?, Utc::now())?);
        }
        if op == "model_close" {
            let q: ModelClose = fields(request)?;
            self.alena.end(q.exchange);
            self.models.close(q.exchange);
            return Ok(json!({}));
        }
        // The same for a secretary's conversation.
        if op == "ask_feed" {
            return Ok(self.conversations.feed(fields(request)?)?);
        }
        if op == "ask_close" {
            let q: AskClose = fields(request)?;
            self.conversations.close(q.ask);
            return Ok(json!({}));
        }
        // Which of her operations need a word on private mode, she says herself.
        if op.starts_with("alena_") || op == "notes_evict" {
            let around = alena::Around { store: &self.store, library: &self.library, models: &self.models };
            return Ok(self.alena.answer(&around, &op, request)?);
        }
        // These families say themselves which of theirs need a word on private mode, for the same reason.
        if agents_ops::OPS.contains(&op.as_str()) {
            return Ok(agents_ops::answer(&self.store, |number| self.snapshot(number).ok(), &op, request)?);
        }
        if money_ops::OPS.contains(&op.as_str()) {
            return Ok(money_ops::answer(&self.store, &op, request)?);
        }
        if journals_ops::OPS.contains(&op.as_str()) {
            return Ok(journals_ops::answer(&self.store, &op, request, Local::now())?);
        }
        // The user's own notes in the user's own window: no model, and nothing leaves the device.
        if view_ops::OPS.contains(&op.as_str()) {
            return Ok(view_ops::answer(&self.store, &self.views, &op, request)?);
        }
        // The user's own document and comments in the user's own window: files outside the library, and no model.
        if op.starts_with("document_") || op.starts_with("comments_") {
            return Ok(document_ops::answer(&op, request)?);
        }
        // Bytes and prices, no note.
        if op == "secretary_estimate" {
            return Ok(json!({"usd":conversation::estimate(&self.store, &fields(request)?)}));
        }
        // The secretary's workspace between the Mac and the iPhone: files that the user's own devices hold, in the user's
        // own cloud, and no model. Refusals are in words.
        if op.starts_with("workspace_") || op.starts_with("copy_") {
            return self.exchange(&op, request);
        }
        // Before the library is touched: only a stated `false` lets a read through.
        if request.remove("private") != Some(Value::Bool(false)) {
            return Err(Failure::PrivateMode);
        }
        match op.as_str() {
            // A refusal names files and rows, so it goes inside `ok`, like the registry's.
            #[cfg(target_os = "macos")]
            "secretary_hold" => {
                let q: holds::Request = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                Ok(match holds::run(&self.store, &q, now.with_timezone(&zone), &tag()) {
                    Ok(report) => json!({"report":report}),
                    Err(reason) => json!({"refused":reason}),
                })
            }
            // The file session. A prepared packet is given as JSON text: it goes to the reader as it is.
            "session_prepare" => {
                let q: SessionPrepare = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                told(session::prepare(&self.store, &q.prepare, now.with_timezone(&zone), &tag()))
            }
            "session_read" => told(session::read(&self.store, &fields(request)?, Utc::now())),
            // The other side of a conversation with a model: what comes back is to be sent.
            "ask_start" => {
                let q: AskStart = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                Ok(self.conversations.start(&self.store, q.about, now.with_timezone(&zone), tag())?)
            }
            "session_apply" => {
                let q: SessionApply = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                Ok(match session::apply(&self.store, &q.apply, now.with_timezone(&zone)) {
                    Ok(answer) => json!({"text":answer.report, "record":answer.record}),
                    Err(reason) => json!({"refused":reason}),
                })
            }
            "session_snapshot" => {
                let q: SessionSnapshot = fields(request)?;
                Ok(match q.run.map(|run| session::snapshot(&self.store, &run)).or(q.checkpoint.map(|file| session::checkpoint(&file))) {
                    Some(Ok(text)) => json!({"text":text}),
                    Some(Err(reason)) => json!({"refused":reason}),
                    None => return Err(Failure::InvalidRequest),
                })
            }
            "session_collect" => {
                let Nothing {} = fields(request)?;
                Ok(session::collect(&self.store).map_or_else(|reason| json!({"refused":reason}), |()| json!({})))
            }
            "secretary_reconcile" => {
                let q: reconcile::Request = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                Ok(match reconcile::reconcile(&self.store, &q, now.with_timezone(&zone), &tag()) {
                    Ok(bookkeeping) => json!({"bookkeeping":bookkeeping}),
                    Err(reason) => json!({"refused":reason}),
                })
            }
            "secretary_items" => {
                let q: open_items::Request = fields(request)?;
                let Moment { now, zone } = moment(q.utc_offset)?;
                Ok(match open_items::number_document(&q, now.with_timezone(&zone), &tag()) {
                    Ok(numbered) => json!({"numbered":numbered}),
                    Err(reason) => json!({"refused":reason}),
                })
            }
            "model_start" => {
                let q: model::Start = fields(request)?;
                Ok(self.models.start(q)?)
            }
            "snapshot" => self.open_snapshot(fields(request)?),
            "search" => self.search(fields(request)?),
            "read" => self.read(fields(request)?),
            "session" => self.session(fields(request)?),
            // The app, for its notification extension. Neither uses the cache above.
            "phone_state" => {
                let Nothing {} = fields(request)?;
                Ok(json!({"ready":phone::is_ready(&self.store)}))
            }
            "phone_publish" => {
                let Nothing {} = fields(request)?;
                let done = phone::publish(&self.store)?;
                let path = done.path.to_str().ok_or(Failure::Internal)?;
                Ok(json!({"path":path, "notes":done.notes, "failed":done.failed, "read":done.read, "written":done.written}))
            }
            // The extension.
            "phone_search" => {
                let q: PhoneSearch = fields(request)?;
                Ok(phone::search(&self.store, &q.query, phone::Dates { since: q.since, until: q.until }, q.limit)?)
            }
            "phone_recent" => {
                let q: PhoneRecent = fields(request)?;
                Ok(phone::recent(&self.store, phone::Dates { since: q.since, until: q.until }, q.limit)?)
            }
            "phone_note" => {
                let q: PhoneNote = fields(request)?;
                Ok(phone::note(&self.store, &q.id)?)
            }
            "phone_outline" => {
                let q: PhoneOutline = fields(request)?;
                let _one = lock(&self.document);
                Ok(phone_document::outline(&self.store, q.max_depth, q.offset))
            }
            "phone_section" => {
                let q: PhoneSection = fields(request)?;
                let _one = lock(&self.document);
                Ok(phone_document::section(&self.store, &q.sections, q.offset, q.limit_bytes)?)
            }
            "phone_find" => {
                let q: PhoneFind = fields(request)?;
                let _one = lock(&self.document);
                Ok(phone_document::find(&self.store, &q.queries, q.limit_bytes)?)
            }
            "phone_open_items" => {
                let q: PhoneOpenItems = fields(request)?;
                let _one = lock(&self.document);
                Ok(phone_document::open_items(&self.store, q.offset, q.limit_bytes))
            }
            "phone_create" => {
                let q: PhoneCreate = fields(request)?;
                Ok(phone_create::create(&self.store, &q.title, &q.markdown, moment(q.utc_offset)?)?)
            }
            "phone_draft" => {
                let q: PhoneDraft = fields(request)?;
                let moment = moment(q.utc_offset)?;
                Ok(phone_create::draft(&self.store, &q.text, q.client.as_deref(), q.allowed, q.test, moment)?)
            }
            _ => Err(Failure::UnknownOp),
        }
    }

    fn snapshot(&self, number: u64) -> Result<Arc<SearchSnapshot>, Failure> {
        lock(&self.snapshots).open.get(&number).cloned().ok_or(Failure::UnknownSnapshot)
    }

    /// Lists the library again and rebuilds only what changed.
    fn open_snapshot(&self, q: OpenSnapshot) -> Result<Value, Failure> {
        let snapshot = lock(&self.library).snapshot(&q.exclude).map_err(|error| match error {
            SnapshotError::Missing => Failure::LibraryMissing,
            SnapshotError::Unreadable => Failure::LibraryUnreadable,
        })?;
        let (notes, failed) = (snapshot.len(), snapshot.failed);
        let mut snapshots = lock(&self.snapshots);
        snapshots.last += 1;
        let number = snapshots.last;
        snapshots.open.insert(number, Arc::new(snapshot));
        Ok(json!({"snapshot":number, "notes":notes, "failed":failed}))
    }

    /// An empty query lists the window by date, notes without text included.
    fn search(&self, q: Search) -> Result<Value, Failure> {
        if q.limit > 50 {
            return Err(Failure::InvalidRequest);
        }
        let window = window(q.since, q.until)?;
        let notes = self.snapshot(q.snapshot)?;
        let (items, total): (Vec<Value>, _) = if q.query.is_empty() {
            let page = notes.recent(&window, true, q.offset, q.limit);
            (page.items.iter().map(|n| listing(n, &n.text)).collect(), page.total)
        } else {
            let page = notes.search(&q.query, &window, q.offset, q.limit).ok_or(Failure::Internal)?;
            (page.items.iter().map(|hit| listing(&hit.note, &hit.snippet)).collect(), page.total)
        };
        Ok(json!({"items":items, "total":total}))
    }

    /// Exactly one cached note, or null when none or several match. Swift renders
    /// its labeled evidence with the same MCP formatter used by the secretary,
    /// without a second library.
    fn read(&self, q: Read) -> Result<Value, Failure> {
        let until = date(q.until)?;
        let notes = self.snapshot(q.snapshot)?;
        let Some(n) = notes.read(q.id.as_deref(), until) else {
            return Ok(json!({"note":null}));
        };
        let path = n.path.to_str().ok_or(Failure::Internal)?;
        Ok(json!({"note":{"id":n.id, "date":n.date.timestamp_millis(), "kind":n.kind.as_str(),
            "text":n.text, "filePath":path, "duration":n.duration,
            "speech":n.speech, "device":n.device, "updated":n.updated.timestamp_millis()}}))
    }

    /// Whole notes, newest first, within `bytes`. The first one is kept even if
    /// oversized. The caller budgets the time and ID prefixes, so this body-only
    /// upper bound cannot omit a fit.
    fn session(&self, q: Session) -> Result<Value, Failure> {
        let window = window(Some(q.since), q.until)?;
        let notes = self.snapshot(q.snapshot)?;
        let page = notes.recent(&window, false, 0, 500);
        let mut bytes = 0usize;
        let mut items = Vec::new();
        for n in &page.items {
            bytes = bytes.saturating_add(n.text.trim().len());
            if !items.is_empty() && bytes > q.bytes {
                break;
            }
            items.push(json!({"id":n.id, "date":n.date.timestamp_millis(), "text":n.text}));
        }
        Ok(json!({"items":items, "total":page.items.len()}))
    }
}

fn encoded(reply: &Value) -> Result<CString, Failure> {
    let bytes = serde_json::to_vec(reply).map_err(|_| Failure::Internal)?;
    CString::new(bytes).map_err(|_| Failure::Internal)
}

/// A panic's own message can quote note text. Only its place is printed.
fn keep_panics_quiet() {
    #[cfg(not(test))]
    {
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| {
            std::panic::set_hook(Box::new(|info| match info.location() {
                Some(at) => eprintln!("[wimm-core] panic at {}:{}", at.file(), at.line()),
                None => eprintln!("[wimm-core] panic"),
            }));
        });
    }
}

/// `base` is the absolute path of the library folder. Reads nothing yet. Null
/// for any other path.
#[no_mangle]
unsafe extern "C" fn wimm_core_open_v1(base: *const c_char) -> *mut Core {
    catch_unwind(|| {
        keep_panics_quiet();
        if base.is_null() {
            return None;
        }
        let root = Path::new(CStr::from_ptr(base).to_str().ok()?);
        if !root.is_absolute() {
            return None;
        }
        Some(Box::into_raw(Box::new(Core::new(Store::at(root)))))
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// The answer belongs to the caller until `wimm_core_free_v1`.
#[no_mangle]
unsafe extern "C" fn wimm_core_call_v1(core: *const Core, request: *const c_char) -> *mut c_char {
    let answer = catch_unwind(AssertUnwindSafe(|| {
        let core = core.as_ref().ok_or(Failure::InvalidRequest)?;
        if request.is_null() {
            return Err(Failure::InvalidRequest);
        }
        encoded(&json!({"ok":core.answer(CStr::from_ptr(request).to_bytes())?}))
    }))
    .unwrap_or(Err(Failure::Internal));
    answer
        .or_else(|failure| {
            encoded(&json!({"error":{"code":failure.code(), "message":failure.message()}}))
        })
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

#[no_mangle]
unsafe extern "C" fn wimm_core_free_v1(reply: *mut c_char) {
    if !reply.is_null() {
        drop(CString::from_raw(reply));
    }
}

/// Drops the cache and every snapshot still open.
#[no_mangle]
unsafe extern "C" fn wimm_core_close_v1(core: *mut Core) {
    if !core.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(Box::from_raw(core))));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    /// The four functions as Swift uses them.
    struct Client(*mut Core);
    unsafe impl Sync for Client {}

    impl Client {
        fn open(base: &Path) -> Client {
            let base = CString::new(base.to_str().unwrap()).unwrap();
            let core = unsafe { wimm_core_open_v1(base.as_ptr()) };
            assert!(!core.is_null());
            Client(core)
        }

        fn raw(&self, request: &[u8]) -> Value {
            let request = CString::new(request).unwrap();
            unsafe { taken(wimm_core_call_v1(self.0, request.as_ptr())) }
        }

        fn ok(&self, request: Value) -> Value {
            let reply = self.raw(request.to_string().as_bytes());
            assert!(reply["ok"].is_object() && reply.get("error").is_none(), "{reply}");
            reply["ok"].clone()
        }

        fn code(&self, request: Value) -> String {
            code(&self.raw(request.to_string().as_bytes()))
        }

        fn snapshot(&self, exclude: &str) -> u64 {
            let reply = self.ok(json!({"op":"snapshot", "private":false, "exclude":exclude}));
            reply["snapshot"].as_u64().unwrap()
        }
    }

    impl Drop for Client {
        fn drop(&mut self) {
            unsafe { wimm_core_close_v1(self.0) }
        }
    }

    unsafe fn taken(reply: *mut c_char) -> Value {
        assert!(!reply.is_null());
        let value = serde_json::from_slice(CStr::from_ptr(reply).to_bytes()).unwrap();
        wimm_core_free_v1(reply);
        value
    }

    fn code(reply: &Value) -> String {
        assert!(reply.get("ok").is_none(), "{reply}");
        reply["error"]["code"].as_str().unwrap().to_string()
    }

    const FAR: i64 = 4_102_444_800_000; // 2100

    /// The user's own window: no word on private mode, and a view's number means nothing elsewhere.
    #[test]
    fn a_window_keeps_a_view_of_the_library() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let name = "Wimm_2026-11-01_10-00-00_AAAAAAAA.txt";
        fs::write(store.recordings_dir().join(name), "Полить герань").unwrap();
        let client = Client::open(dir.path());
        let open = json!({"op":"library_open", "folder":"recordings", "keep":"all"});
        let view = client.ok(open.clone())["view"].as_u64().unwrap();
        let look = json!({"op":"library_view", "view":view, "ask":"moved", "newest":{"least":30, "since":null}, "rows":null, "only":null});
        assert_eq!(client.ok(look.clone())["newest"][0]["text"], "Полить герань");
        let mut private = open;
        private["private"] = json!(false);
        assert_eq!(client.code(private), "invalid_request");
        client.ok(json!({"op":"library_close", "view":view}));
        assert_eq!(client.code(look), "unknown_view");
    }

    #[test]
    fn her_operations_say_themselves_which_need_a_word_on_private_mode() {
        let dir = tempfile::tempdir().unwrap();
        let client = Client::open(dir.path());
        let open = json!({"op":"alena_open", "surface":"phone", "document":{"text":"# Дом"}, "as_of":FAR, "zone":"UTC", "search":false});
        assert_eq!(client.code(open.clone()), "private_mode");
        let mut allowed = open;
        allowed["private"] = json!(false);
        let reader = client.ok(allowed)["reader"].clone();
        let read = json!({"op":"alena_read", "private":false, "reader":reader, "name":"document_outline", "arguments":"{}"});
        assert!(client.ok(read.clone())["text"].as_str().unwrap().contains("# Дом"));
        client.ok(json!({"op":"notes_evict"}));
        client.ok(json!({"op":"alena_close", "reader":reader}));
        assert_eq!(client.code(read), "not_open");
        assert_eq!(client.code(json!({"op":"alena_close", "reader":reader, "more":1})), "invalid_request");
        assert_eq!(client.code(json!({"op":"alena_sing", "private":false})), "unknown_op");
        assert_eq!(client.ok(json!({"op":"alena_hear", "surface":"phone", "ask":"stop", "text":"Стоп"}))["is"], true);
        // An exchange that is not hers goes on as before.
        let start = json!({"op":"model_start", "private":false, "provider":"claude", "model":"claude-opus-5-6", "system":"s", "messages":[],
                           "tools":[], "search":false, "log_text":false});
        let exchange = client.ok(start)["exchange"].clone();
        assert_eq!(client.ok(json!({"op":"model_feed", "private":false, "exchange":exchange, "line":"data: {}"})), json!({}));
        assert_eq!(client.code(json!({"op":"alena_tools", "private":false, "exchange":exchange, "results":[]})), "unknown_exchange");
    }

    /// One operation of each family that says itself what private mode refuses.
    #[test]
    fn agents_money_journals_and_the_document_answer_through_the_c_function() {
        let dir = tempfile::tempdir().unwrap();
        let client = Client::open(dir.path());
        // The document's window works in private mode, so its operations have no such field.
        let blocks = json!({"op":"document_blocks", "document":{"text":"# Дом"}});
        assert_eq!(client.ok(blocks.clone())["blocks"][0]["shown"], "# Дом");
        assert_eq!(client.code(json!({"op":"evening_open", "day":"вчера"})), "invalid_request");
        assert_eq!(client.code(json!({"op":"agent_inbox", "private":false, "reader":"a", "now":FAR})), "library_missing");
        assert_eq!(client.code(json!({"op":"stats"})), "library_missing");
        Store::at(dir.path()).ensure_dirs().unwrap();
        let inbox = json!({"op":"agent_inbox", "private":false, "reader":"a", "now":FAR});
        assert_eq!(client.ok(inbox.clone()), json!({"nothing":true, "cursor":FAR}));
        let request = json!({"op":"transcript_request", "private":false, "extension":"m4a", "bytes":5, "inline_limit":100});
        assert_eq!(client.ok(request.clone())["mime"], "audio/mp4");
        let evening = json!({"op":"evening_open", "day":"2026-12-24"});
        assert_eq!(client.ok(evening.clone())["document"]["title"], "Вечер, 24 декабря");

        for asked in [&inbox, &request] {
            let mut unstated = asked.clone();
            unstated.as_object_mut().unwrap().remove("private");
            assert_eq!(client.code(unstated), "private_mode", "{asked}");
            let mut private = asked.clone();
            private["private"] = json!(true);
            assert_eq!(client.code(private), "private_mode", "{asked}");
        }
        for asked in [inbox, request, evening, blocks] {
            let mut more = asked.clone();
            more["more"] = json!(1);
            assert_eq!(client.code(more), "invalid_request", "{asked}");
        }
        // These need no word on private mode, and what is no operation is not taken for one.
        assert_eq!(client.ok(json!({"op":"queue_entries"})), json!({"entries":[]}));
        assert_eq!(client.ok(json!({"op":"price_of", "model":"m", "usage":{}})), json!({"unknown":"no_table"}));
        for op in ["document_sing", "comments_sing", "queue_sing"] {
            assert_eq!(client.code(json!({"op":op, "private":false})), "unknown_op");
        }
        // A snapshot of the library is the same one for every family.
        let snapshot = client.ok(json!({"op":"snapshot", "private":false, "exclude":""}))["snapshot"].clone();
        let text = |snapshot: Value| json!({"op":"note_text", "private":false, "snapshot":snapshot, "id":"нет", "full":true});
        assert_eq!(client.ok(text(snapshot)), json!({"nothing":true}));
        assert_eq!(client.code(text(json!(99))), "unknown_snapshot");
        let missing = json!({"op":"evening_close", "file":"Wimm_2026-12-24_20-00-00_A1B2C3D4.md"});
        assert_eq!(client.code(missing), "note_missing");
    }

    fn search(snapshot: u64, query: &str, offset: usize, limit: usize) -> Value {
        json!({"op":"search", "private":false, "snapshot":snapshot, "query":query,
               "until":FAR, "offset":offset, "limit":limit})
    }

    fn library(notes: &[(&str, &str)]) -> (tempfile::TempDir, std::path::PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        for (name, text) in notes {
            fs::write(folder.join(name), text).unwrap();
        }
        (dir, folder)
    }

    #[test]
    fn every_operation_answers_through_the_abi() {
        let (dir, folder) = library(&[
            ("Wimm_2026-01-02_10-00-00_AAAAAAAA.md", "Ёлка у маяка"),
            ("Wimm_2026-01-02_11-00-00_BBBBBBBB.md", "нуль \0 внутри"),
            ("Wimm_2026-01-02_12-00-00_CCCCCCCC.md", "вопрос про маяк"),
        ]);
        let client = Client::open(dir.path());
        let opened = client.ok(json!({"op":"snapshot", "private":false,
                                      "exclude":"Wimm_2026-01-02_12-00-00_CCCCCCCC.md"}));
        assert_eq!((&opened["notes"], &opened["failed"]), (&json!(2), &json!(0)));
        let s = opened["snapshot"].as_u64().unwrap();

        let found = client.ok(search(s, "елка", 0, 10));
        assert_eq!(found["total"], 1);
        assert_eq!(found["items"][0]["preview"], "Ёлка у маяка");
        let (first, second) = (client.ok(search(s, "", 0, 1)), client.ok(search(s, "", 1, 1)));
        assert_eq!((&first["total"], &second["total"]), (&json!(2), &json!(2)));
        assert_eq!(second["items"][0]["id"], found["items"][0]["id"], "newest first");

        let read = |id: Value| client.ok(json!({"op":"read", "private":false, "snapshot":s, "id":id, "until":FAR}));
        let previous = read(Value::Null);
        assert_eq!(previous["note"]["text"], "нуль \0 внутри");
        assert_eq!(previous["note"]["id"], first["items"][0]["id"]);
        assert_eq!(read(json!("Wimm_2026-01-02_10-00-00_AAAAAAAA.md"))["note"]["text"], "Ёлка у маяка");
        assert_eq!(read(json!("нет такой")), json!({"note":null}));

        let session = |bytes: usize| {
            client.ok(json!({"op":"session", "private":false, "snapshot":s, "since":0, "until":FAR, "bytes":bytes}))
        };
        assert_eq!(session(10_000)["items"].as_array().unwrap().len(), 2);
        let short = session(1);
        assert_eq!((short["items"].as_array().unwrap().len(), &short["total"]), (1, &json!(2)));

        // A snapshot is frozen, a new one sees the change.
        fs::write(folder.join("Wimm_2026-01-02_10-30-00_DDDDDDDD.md"), "ещё маяк").unwrap();
        let later = client.snapshot("");
        assert_ne!(later, s);
        assert_eq!(client.ok(search(s, "маяк", 0, 10))["total"], 1);
        assert_eq!(client.ok(search(later, "маяк", 0, 10))["total"], 3);

        let release = json!({"op":"release", "snapshot":s});
        assert_eq!(client.ok(release.clone()), json!({}));
        assert_eq!(client.ok(release), json!({}), "a second release changes nothing");
        assert_eq!(client.code(search(s, "маяк", 0, 10)), "unknown_snapshot");
        assert_eq!(client.ok(search(later, "маяк", 0, 10))["total"], 3);
    }

    #[test]
    fn only_a_stated_false_lets_a_read_through() {
        let dir = tempfile::tempdir().unwrap();
        // No library there: private mode is judged before anything is read.
        let client = Client::open(&dir.path().join("нет"));
        let requests = [
            json!({"op":"snapshot", "exclude":""}),
            search(1, "маяк", 0, 10),
            json!({"op":"read", "snapshot":1, "until":FAR}),
            json!({"op":"session", "snapshot":1, "since":0, "until":FAR, "bytes":10}),
            json!({"op":"phone_state"}),
            json!({"op":"phone_publish"}),
            json!({"op":"phone_search", "query":"маяк"}),
            json!({"op":"phone_recent"}),
            json!({"op":"phone_note", "id":"A"}),
        ];
        for request in requests {
            for private in [None, Some(Value::Null), Some(json!(true)), Some(json!("false")), Some(json!(0))] {
                let mut request = request.clone();
                request.as_object_mut().unwrap().remove("private");
                if let Some(private) = private {
                    request["private"] = private;
                }
                assert_eq!(client.code(request.clone()), "private_mode", "{request}");
            }
        }
        assert_eq!(client.ok(json!({"op":"release", "snapshot":1})), json!({}));
    }

    #[test]
    fn a_failure_names_its_code_and_nothing_else() {
        let (dir, _) = library(&[("секрет.md", "секрет")]);
        let client = Client::open(dir.path());
        let s = client.snapshot("");
        let with = |mut request: Value, field: &str, value: Value| {
            request[field] = value;
            request
        };
        let mut unfinished = search(s, "секрет", 0, 10);
        unfinished.as_object_mut().unwrap().remove("until");
        for (request, wanted) in [
            (json!({"op":"секрет", "private":false}), "unknown_op"),
            (json!({"private":false, "exclude":"секрет"}), "invalid_request"),
            (json!(["секрет"]), "invalid_request"),
            (unfinished, "invalid_request"),
            (with(search(s, "секрет", 0, 10), "секрет", json!(1)), "invalid_request"),
            (with(search(s, "секрет", 0, 10), "until", json!(i64::MAX)), "invalid_request"),
            (with(search(s, "секрет", 0, 10), "offset", json!(-1)), "invalid_request"),
            (search(s, "секрет", 0, 51), "invalid_request"),
            (json!({"op":"release", "snapshot":s, "private":false}), "invalid_request"),
            (search(s + 1, "секрет", 0, 10), "unknown_snapshot"),
        ] {
            let reply = client.raw(request.to_string().as_bytes());
            assert_eq!(code(&reply), wanted, "{request}");
            assert!(!reply.to_string().contains("секрет"), "{reply}");
        }
        assert_eq!(code(&client.raw(b"{\"op\":\"search\"")), "invalid_request");
        assert_eq!(code(&client.raw(b"{\"op\":\"\xff\"}")), "invalid_request");
        unsafe {
            assert_eq!(code(&taken(wimm_core_call_v1(client.0, ptr::null()))), "invalid_request");
            assert_eq!(code(&taken(wimm_core_call_v1(ptr::null(), c"{}".as_ptr()))), "invalid_request");
            assert!(wimm_core_open_v1(ptr::null()).is_null());
            assert!(wimm_core_open_v1(c"relative/path".as_ptr()).is_null());
            wimm_core_free_v1(ptr::null_mut());
            wimm_core_close_v1(ptr::null_mut());
        }
    }

    #[test]
    fn the_extension_reads_what_the_app_wrote() {
        let (dir, _) = library(&[("a.md", "секрет у маяка"), ("b.md", "порт")]);
        let client = Client::open(dir.path());
        let op = |op: &str| json!({"op":op, "private":false});
        let search = |query: &str| json!({"op":"phone_search", "private":false, "query":query});
        assert_eq!(client.ok(op("phone_state")), json!({"ready":false}));
        assert_eq!(client.code(search("маяк")), "phone_snapshot_missing");
        let published = client.ok(op("phone_publish"));
        assert_eq!((&published["notes"], &published["written"]), (&json!(2), &json!(true)));
        assert_eq!(client.ok(op("phone_state")), json!({"ready":true}));

        // The relay may send several requests at once.
        std::thread::scope(|scope| {
            for _ in 0..6 {
                scope.spawn(|| {
                    let found = client.ok(search("маяк"));
                    assert_eq!((&found["count"], &found["snippets"]), (&json!(1), &json!(["секрет у маяка"])));
                    let items: Value = serde_json::from_str(found["text"].as_str().unwrap()).unwrap();
                    let note = client.ok(json!({"op":"phone_note", "private":false, "id":items[0]["id"]}));
                    assert!(note["text"].as_str().unwrap().contains("секрет у маяка"));
                    assert_eq!(client.ok(op("phone_recent"))["count"], 2);
                });
            }
        });
        assert!(lock(&client_core(&client).snapshots).open.is_empty());

        let mut unknown = search("маяк");
        unknown["секрет"] = json!(1);
        assert_eq!(client.code(unknown), "invalid_request");
        assert_eq!(client.code(search("?")), "invalid_request");
        fs::write(published["path"].as_str().unwrap(), "секрет").unwrap();
        let reply = client.raw(search("секрет").to_string().as_bytes());
        assert_eq!(code(&reply), "phone_snapshot_outdated");
        assert!(!reply.to_string().contains("секрет"));
    }

    #[test]
    fn the_extension_reads_the_document_the_app_synced() {
        use sha2::{Digest, Sha256};
        let (dir, _) = library(&[]);
        let client = Client::open(dir.path());
        let outline = json!({"op":"phone_outline", "private":false, "max_depth":2});
        assert_eq!(client.ok(outline.clone()), json!({"text":null, "count":0, "snippets":[]}));

        let folder = dir.path().join("PersonalDocument");
        fs::create_dir(&folder).unwrap();
        let document = "# Дела\n\nсекрет у маяка **[D3]**\n";
        fs::write(folder.join("snapshot.md"), document).unwrap();
        let digest: String = Sha256::digest(document).iter().map(|byte| format!("{byte:02x}")).collect();
        fs::write(folder.join("snapshot.json"), json!({"sha256":digest}).to_string()).unwrap();

        let section = |sections: Value| json!({"op":"phone_section", "private":false, "sections":sections, "limit_bytes":2000});
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| {
                    assert_eq!(client.ok(outline.clone())["snippets"], json!(["# Дела"]));
                    assert_eq!(client.ok(section(json!(["Дела"])))["count"], 2);
                    assert_eq!(client.ok(json!({"op":"phone_find", "private":false, "queries":["маяк"]}))["count"], 2);
                    assert_eq!(client.ok(json!({"op":"phone_open_items", "private":false, "offset":0}))["count"], 1);
                });
            }
        });
        assert_eq!(client.code(section(json!([]))), "invalid_request");
        assert_eq!(client.code(section(json!("Дела"))), "invalid_request");
        let mut private = outline;
        private["private"] = json!(true);
        assert_eq!(client.code(private), "private_mode");
    }

    #[test]
    fn the_extension_saves_notes_and_drafts() {
        let (dir, folder) = library(&[]);
        let client = Client::open(dir.path());
        let create = json!({"op":"phone_create", "private":false, "title":"Т", "markdown":"секрет", "utc_offset":3600});
        let saved = client.ok(create.clone());
        assert_eq!(fs::read_to_string(folder.join(saved["file"].as_str().unwrap())).unwrap(), "секрет");
        // Read before the app has written its file.
        let read = client.ok(json!({"op":"phone_note", "private":false, "id":saved["id"]}));
        assert_eq!((&read["count"], &read["snippets"]), (&json!(1), &json!(["секрет"])));
        let with = |mut request: Value, key: &str, value: Value| {
            request[key] = value;
            request
        };
        let draft = json!({"op":"phone_draft", "private":false, "text":"секрет", "client":null, "allowed":true, "test":true, "utc_offset":0});
        assert_eq!(client.ok(draft.clone())["repeated"], false);
        for (request, wanted) in [
            (with(draft.clone(), "allowed", json!(false)), "create_disabled"), (with(draft, "text", json!(" ")), "invalid_request"),
            (with(create.clone(), "utc_offset", json!(90_000)), "invalid_request"), (with(create, "private", json!(true)), "private_mode"),
        ] {
            assert_eq!(client.code(request), wanted);
        }
    }

    #[test]
    fn the_registry_is_read_in_private_mode_and_its_refusal_is_an_answer() {
        let dir = tempfile::tempdir().unwrap();
        let client = Client::open(dir.path());
        let document = dir.path().join("me.md");
        let request = json!({"op":"secretary_registry", "document":document, "references":["S1"], "query":null, "limit":1, "offset":0});
        let refused = client.ok(request.clone())["refused"].as_str().unwrap().to_string();
        assert!(refused.starts_with("registry: me.sources.json could not be read (") && !refused.contains(dir.path().to_str().unwrap()), "{refused}");
        fs::write(dir.path().join("me.sources.json"),
            r#"{"sources":[{"source_id":"S1","status":"applied","path":"a.meta.json"}],"source_count":1,"counts":{"applied":1}}"#).unwrap();
        let shown: Value = serde_json::from_str(client.ok(request.clone())["text"].as_str().unwrap()).unwrap();
        assert_eq!((&shown["matched"], &shown["sources"][0]["path"]), (&json!(1), &json!("a.meta.json")));
        let mut unknown = request;
        unknown["page"] = json!(1);
        assert_eq!(client.code(unknown), "invalid_request");
        assert_eq!(client.ok(json!({"op":"interface"})), json!({"secretary":SECRETARY_INTERFACE}));
    }

    #[test]
    fn what_waits_is_counted_and_unreadable_marks_are_refused_in_words() {
        let (dir, _folder) = library(&[("a.md", "раз"), ("b.md", "два!")]);
        let client = Client::open(dir.path());
        let ask = json!({"op":"secretary_waiting", "document":dir.path().join("me.md")});
        assert_eq!(client.ok(ask.clone()), json!({"scan":null}));
        let mut all = ask.clone();
        all["from_start"] = json!(true);
        let scan = client.ok(all)["scan"].clone();
        assert_eq!((&scan["boundary"], &scan["pending"], &scan["unmarked"], &scan["bytes"]), (&Value::Null, &json!(2), &json!(2), &json!(13)));
        assert!(scan["oldest"].is_i64());
        fs::create_dir_all(dir.path().join("AgentState")).unwrap();
        fs::write(dir.path().join("AgentState/marks.json"), "{").unwrap();
        assert!(client.ok(ask)["refused"].as_str().unwrap().starts_with("AgentState/marks.json cannot be read ("));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_pass_is_refused_in_private_mode_and_its_refusal_is_an_answer() {
        let (dir, folder) = library(&[("a.md", "Маяк покрасили.")]);
        let client = Client::open(dir.path());
        for folder in ["secretary/protocol", "docs"] {
            fs::create_dir_all(dir.path().join(folder)).unwrap();
        }
        fs::write(dir.path().join("secretary/protocol/packet.md"), "Правила.").unwrap();
        let document = dir.path().join("docs/me.md");
        let model = json!({"executor":"claude-code", "program":"/claude", "model":null, "effort":null, "budget":1.0, "prices":null});
        let ask = json!({"op":"ask_start", "private":false, "utc_offset":0, "about":{"pass":{
            "document":document, "source_kb":64, "seconds":60, "send":false, "model":model}}});
        let mut private = ask.clone();
        private["private"] = json!(true);
        assert_eq!(client.code(private), "private_mode");
        assert!(client.ok(ask.clone())["refused"].as_str().unwrap().contains("me.sources.json"));
        fs::write(dir.path().join("docs/me.sources.json"), r#"{"sources":[],"source_count":0,"counts":{}}"#).unwrap();
        fs::write(&document, "# Документ\n\nСводка.\n").unwrap();
        assert_eq!(client.ok(ask.clone())["nothing"], true, "a note without a sidecar has no version to answer for");
        fs::write(folder.join("a.meta.json"), r#"{"recordingId":"a"}"#).unwrap();
        let answer = client.ok(ask);
        assert_eq!((&answer["done"]["preview"]["sources"], &answer["done"]["preview"]["remaining"], answer.get("ask")), (&json!(["S1"]), &json!(0), None));
        assert!(!dir.path().join("secretary/runs").exists());
    }

    #[test]
    fn repairs_and_numbers_are_refused_in_private_mode_and_a_refusal_is_an_answer() {
        let (dir, _folder) = library(&[]);
        let client = Client::open(dir.path());
        let workspace = tempfile::tempdir().unwrap();
        for folder in ["secretary/runs", "docs"] {
            fs::create_dir_all(workspace.path().join(folder)).unwrap();
        }
        let document = workspace.path().join("docs/me.md");
        let text = "# Я\n\nФакт. **[D]**\n";
        fs::write(&document, text).unwrap();
        let repair = json!({"op":"secretary_reconcile", "private":false, "document":document, "apply":true, "relink":[], "utc_offset":0});
        let items = json!({"op":"secretary_items", "private":false, "document":document, "previous":null, "run":null, "utc_offset":0});
        for ask in [&repair, &items] {
            let mut private = ask.clone();
            private["private"] = json!(true);
            assert_eq!(client.code(private), "private_mode");
        }
        assert!(client.ok(repair.clone())["refused"].as_str().unwrap().contains("me.sources.json"));
        assert_eq!(fs::read_to_string(&document).unwrap(), text);
        assert_eq!(client.ok(items), json!({"numbered":{"opened":[1], "vanished":[]}}));
        fs::write(workspace.path().join("docs/me.sources.json"), r#"{"sources":[],"source_count":0,"counts":{}}"#).unwrap();
        assert_eq!(client.ok(repair)["bookkeeping"]["referencesAdded"], 0);
    }

    #[test]
    fn a_file_session_answers_through_the_abi_and_nothing_in_private_mode() {
        let (dir, _) = library(&[]);
        let client = Client::open(dir.path());
        for folder in ["docs", "secretary/protocol", "secretary/runs"] {
            fs::create_dir_all(dir.path().join(folder)).unwrap();
        }
        let document = dir.path().join("docs/me.md");
        fs::write(&document, "# Документ\n\nТекст.\n").unwrap();
        fs::write(dir.path().join("docs/me.sources.json"), r#"{"sources":[],"source_count":0,"counts":{},"batches":[]}"#).unwrap();
        fs::write(dir.path().join("secretary/protocol/packet.md"), "Правила.").unwrap();
        fs::write(dir.path().join("secretary/protocol/packet-edits.md"), "Правила.").unwrap();
        let prepare = json!({"op":"session_prepare", "private":false, "utc_offset":3600, "prepare":{
            "document":document, "cli":"/cli", "source_kb":64, "context_kb":96, "packet_only":false, "samples":[],
            "unread_pending":false, "excluded":[], "retry_unfinished":false, "max_sources":null, "admit_images":false}});
        let run = "20261225-000000-abcd";
        let model = json!({"executor":"claude-api", "program":null, "model":"claude-x", "effort":null, "budget":1.0, "prices":null});
        let asks = [
            prepare.clone(),
            json!({"op":"session_read", "private":false, "run":run, "operation":"outline", "query":"", "offset":0, "limit":9, "refresh":false, "tail":false}),
            json!({"op":"ask_start", "private":false, "utc_offset":0, "about":{"session":{"run":run, "send":true, "commit":true, "model":model}}}),
            json!({"op":"session_apply", "private":false, "utc_offset":0, "apply":{"run":run, "response":"{}", "dry_run":false}}),
            json!({"op":"session_snapshot", "private":false, "run":run, "checkpoint":null}),
        ];
        for ask in &asks {
            let mut private = ask.clone();
            private["private"] = json!(true);
            assert_eq!(client.code(private), "private_mode");
        }
        assert_eq!(client.code(json!({"op":"session_collect", "private":true})), "private_mode");
        assert_eq!(client.ok(prepare), json!({"nothing":true}));
        // No session of this name.
        for ask in &asks[1..] {
            assert!(client.ok(ask.clone())["refused"].is_string(), "{ask}");
        }
        assert!(!dir.path().join("secretary/runs/.lock").exists());
        assert_eq!(client.ok(json!({"op":"session_collect", "private":false})), json!({}));
        assert_eq!(client.code(json!({"op":"session_snapshot", "private":false, "run":null, "checkpoint":null})), "invalid_request");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_hold_is_refused_in_private_mode_and_its_refusal_is_an_answer() {
        let dir = tempfile::tempdir().unwrap();
        let client = Client::open(dir.path());
        fs::create_dir(dir.path().join("secretary")).unwrap();
        let (document, registry) = (dir.path().join("me.md"), dir.path().join("me.sources.json"));
        let text = r#"{"sources":[{"source_id":"S1","status":"applied","path":"../recordings/a.meta.json","note_file":"a.txt"}]}"#;
        fs::write(&registry, text).unwrap();
        let hold = json!({"op":"secretary_hold", "private":false, "document":document, "action":"hold", "files":["a.txt"], "reason":"потом", "apply":true, "utc_offset":3600});
        for (key, value, code) in [("private", json!(true), "private_mode"), ("utc_offset", json!(90_000), "invalid_request"), ("action", json!("drop"), "invalid_request")] {
            let mut wrong = hold.clone();
            wrong[key] = value;
            assert_eq!(client.code(wrong), code);
        }
        let mut wordless = hold.clone();
        wordless["reason"] = json!(" ");
        assert_eq!(client.ok(wordless), json!({"refused":"A hold needs a reason."}));
        assert_eq!(fs::read_to_string(&registry).unwrap(), text);
        assert_eq!(client.ok(hold)["report"]["held"], json!({"S1":"a.txt"}));
        assert!(fs::read_to_string(&registry).unwrap().contains("explicit_user_release"));
    }

    #[test]
    fn a_shared_file_becomes_a_note_in_private_mode_too() {
        let (dir, folder) = library(&[]);
        let client = Client::open(dir.path());
        let inbox = dir.path().join("ShareInbox");
        fs::create_dir(&inbox).unwrap();
        fs::write(inbox.join("a.txt"), "секрет").unwrap();
        let import = json!({"op":"share_import", "file":"a.txt", "now":"2026-12-09T15:54:14+01:00", "shared_at":null, "platform":"iPhone", "device":"iPhone15,2"});
        let saved = client.ok(import.clone());
        assert_eq!(fs::read_to_string(folder.join(saved["file"].as_str().unwrap())).unwrap(), "секрет");
        assert_eq!(client.ok(import.clone()), json!({"outcome":"taken"}));
        for (key, value) in [("file", json!("../a.txt")), ("now", json!(0)), ("private", json!(false))] {
            let mut wrong = import.clone();
            wrong[key] = value;
            assert_eq!(client.code(wrong), "invalid_request", "{key}");
        }
    }

    #[test]
    fn a_note_is_edited_in_private_mode_too() {
        let (dir, folder) = library(&[("a.md", "один")]);
        let client = Client::open(dir.path());
        let edit = json!({"op":"note_edit", "file":"a.md", "text":"два", "typed_was":"один", "title":"Два", "summary":"два",
                          "retitle":true, "edited_at":788270400.5});
        assert_eq!(client.ok(edit.clone()), json!({"is_file_behind":false}));
        assert_eq!(fs::read_to_string(folder.join("a.md")).unwrap(), "два");
        for (key, value, expected) in [
            ("text", json!("три"), "note_changed"), ("file", json!("../a.md"), "note_missing"),
            ("edited_at", json!("сейчас"), "invalid_request"), ("private", json!(false), "invalid_request"),
        ] {
            let mut wrong = edit.clone();
            wrong[key] = value;
            assert_eq!(client.code(wrong), expected, "{key}");
        }
    }

    fn client_core(client: &Client) -> &Core {
        unsafe { &*client.0 }
    }

    #[test]
    fn a_missing_library_is_not_an_empty_one() {
        let dir = tempfile::tempdir().unwrap();
        let client = Client::open(dir.path());
        let open = json!({"op":"snapshot", "private":false, "exclude":""});
        let recordings = Store::at(dir.path()).recordings_dir();
        assert_eq!(client.code(open.clone()), "library_missing");
        fs::create_dir_all(recordings.parent().unwrap()).unwrap();
        fs::write(&recordings, "a file, not a folder").unwrap();
        assert_eq!(client.code(open.clone()), "library_unreadable");
        fs::remove_file(&recordings).unwrap();
        fs::create_dir(&recordings).unwrap();
        assert_eq!(client.ok(open)["notes"], 0);
    }

    /// The note stays listed, is counted, and is read again once it can be.
    #[test]
    fn an_unreadable_file_is_counted_and_not_kept() {
        use std::os::unix::fs::PermissionsExt;
        let (dir, folder) = library(&[("a.md", "маяк"), ("b.md", "маяк")]);
        let client = Client::open(dir.path());
        let mode = |mode: u32| fs::set_permissions(folder.join("a.md"), fs::Permissions::from_mode(mode)).unwrap();
        mode(0o000);
        if fs::read(folder.join("a.md")).is_ok() {
            return; // root reads everything
        }
        let open = || client.ok(json!({"op":"snapshot", "private":false, "exclude":""}));
        for _ in 0..2 {
            let reply = open();
            assert_eq!((&reply["notes"], &reply["failed"]), (&json!(2), &json!(1)));
        }
        mode(0o600);
        let reply = open();
        assert_eq!(reply["failed"], 0);
        assert_eq!(client.ok(search(reply["snapshot"].as_u64().unwrap(), "маяк", 0, 10))["total"], 2);
    }

    #[test]
    fn threads_share_one_core() {
        let (dir, _) = library(&[("a.md", "маяк"), ("b.md", "маяк"), ("c.md", "порт")]);
        let client = Client::open(dir.path());
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| {
                    for _ in 0..20 {
                        let s = client.snapshot("a.md");
                        assert_eq!(client.ok(search(s, "маяк", 0, 10))["total"], 1);
                        client.ok(json!({"op":"release", "snapshot":s}));
                    }
                });
            }
        });
        client.snapshot(""); // still open when the core closes
    }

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
        let hits = notes.search("маяк", &Default::default(), 0, 10).unwrap();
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
        let search = |s: &SearchSnapshot, q: &str| s.search(q, &Default::default(), 0, 10).unwrap();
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

    #[test]
    fn listing_and_read_use_the_same_prior_notes() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let folder = store.recordings_dir();
        for (sec, suffix) in [(0, "A"), (1, "B"), (1, "C"), (2, "D")] {
            fs::write(
                folder.join(format!("Wimm_2026-01-02_00-00-0{sec}_{suffix}.md")),
                "маяк",
            )
            .unwrap();
        }
        let snapshot = StudioLibrary::new(store).snapshot("").unwrap();
        let all = snapshot.recent(&Default::default(), true, 0, 10);
        let until = all.items[0].date;
        let since = all.items[1].date;
        let w = recall::Window {
            since: Some(since),
            until: Some(until),
            ..Default::default()
        };
        let page = snapshot.recent(&w, true, 1, 1);
        assert_eq!(page.total, 2);
        assert_eq!(page.items[0].id, all.items[2].id);
        assert!(all.items[1].id < all.items[2].id);
        assert!(snapshot.read(Some(&all.items[0].id), until).is_none());
        assert_eq!(snapshot.read(None, until).unwrap().id, all.items[1].id);
        assert_eq!(
            snapshot
                .read(Some(&all.items[1].id[..12]), until)
                .unwrap()
                .text,
            "маяк"
        );
        assert!(snapshot.read(Some(""), until).is_none());
    }
}
