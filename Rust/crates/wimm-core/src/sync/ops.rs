//! The operations that Swift calls, each with what it is asked.

use std::path::{Path, PathBuf};

use chrono::{DateTime, Local};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Map, Value};

use super::{download, from_millis, handoff, ledger, meta, scan, upload, CloudError, Summary, Time};
use crate::trash_files::{self, Refusal};
use crate::{device_logs, Store};

pub(crate) enum Failure {
    /// No such operation, or not with these fields.
    Invalid,
    /// The ledger cannot be used now. One that merely could not be opened may be usable at the next call.
    Ledger,
    /// In words, for the log.
    Refused(String),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Nothing {}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    file: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Window {
    full: bool,
    recent: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WindowDone {
    started: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Summaries {
    summaries: Vec<Summary>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Received {
    summary: Summary,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Files {
    summary: Summary,
    head: upload::Head,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Arrived {
    receipt: String,
    assets: Vec<download::Asset>,
    tag: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DownloadFailed {
    id: Option<String>,
    error: CloudError,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ready {
    id: String,
    capturing: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Next {
    id: String,
    head: Option<upload::Head>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Sent {
    receipt: String,
    tag: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    receipt: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UploadFailed {
    id: String,
    step: upload::Step,
    error: CloudError,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct States {
    unless: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Prune {
    apply: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SharePlan {
    file: String,
    head: Option<upload::Head>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ShareSent {
    receipt: String,
    tag: Option<String>,
    /// The extension that sent it, for the log.
    origin: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ShareFailed {
    error: CloudError,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LogsSent {
    receipt: String,
    is_done: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LogDevices {
    known: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LogArrived {
    receipt: String,
    path: PathBuf,
}

fn fields<T: DeserializeOwned>(request: Map<String, Value>) -> Result<T, Failure> {
    serde_json::from_value(Value::Object(request)).map_err(|_| Failure::Invalid)
}

/// A note of `Recordings/` by its name.
fn note(store: &Store, name: &str) -> Result<PathBuf, Failure> {
    let plain = Path::new(name);
    if plain.file_name() != Some(plain.as_os_str()) {
        return Err(Failure::Invalid);
    }
    Ok(store.recordings_dir().join(plain))
}

// MARK: - Trash

// The files move and the ledger hears of it in one call: a program that ends in between must not leave a note that is in
// the Trash here and comes back from iCloud, or the other way round.

/// While another program holds the ledger nobody could be told of the move, and the note would stay on the other devices:
/// it is refused, and works a moment later. A damaged ledger must not keep the user from deleting: that note is in the
/// Trash here only.
fn is_heard(store: &Store, name: &str, in_cloud: bool) -> Result<(), Refusal> {
    if in_cloud && ledger::is_held_elsewhere(store) {
        return Err(Refusal::Stuck(name.into()));
    }
    Ok(())
}

/// `{"file":…,"id":…,"cloud":"queued|local|failed"}`: `file` is its name in `Trash/`, `id` the deletion that waits.
pub(crate) fn to_trash(store: &Store, name: &str, in_cloud: bool, now: DateTime<Local>) -> Result<Value, Refusal> {
    is_heard(store, name, in_cloud)?;
    let trashed = trash_files::to_trash(store, name, now)?;
    if !in_cloud {
        return Ok(json!({"file":trashed}));
    }
    let original = store.relative_path(&store.recordings_dir().join(name));
    Ok(match upload::trashed(store, &trashed, &original, now.to_utc()) {
        Ok(true) => json!({"file":trashed, "id":meta::id_of(&store.trash_dir().join(&trashed)), "cloud":"queued"}),
        Ok(false) => json!({"file":trashed, "cloud":"local"}),
        Err(_) => json!({"file":trashed, "cloud":"failed"}),
    })
}

/// The same the other way: `file` is its name in `Recordings/`.
pub(crate) fn restore(store: &Store, name: &str, in_cloud: bool, now: DateTime<Local>) -> Result<Value, Refusal> {
    is_heard(store, name, in_cloud)?;
    let restored = trash_files::restore(store, name)?;
    if !in_cloud {
        return Ok(json!({"file":restored}));
    }
    let cloud = match upload::restored(store, &restored, now.to_utc()) {
        Ok(true) => "queued",
        Ok(false) => "local",
        Err(_) => "failed",
    };
    Ok(json!({"file":restored, "cloud":cloud}))
}

pub(crate) fn answer(store: &Store, op: &str, request: Map<String, Value>, now: Time) -> Result<Value, Failure> {
    let said = match op {
        "sync_add" => {
            let q: File = fields(request)?;
            scan::add(store, &note(store, &q.file)?, now)
        }
        "sync_queue" => scan::queue(store, &fields(request)?, now),
        "sync_window" => {
            let q: Window = fields(request)?;
            download::window(store, q.full, q.recent, now)
        }
        "sync_window_done" => {
            let q: WindowDone = fields(request)?;
            download::window_done(store, from_millis(q.started))
        }
        "sync_unseen" => {
            let q: Summaries = fields(request)?;
            download::unseen(store, q.summaries, now)
        }
        "sync_receive" => {
            let q: Received = fields(request)?;
            download::receive(store, &q.summary, now)
        }
        "sync_files" => {
            let q: Files = fields(request)?;
            download::files(store, &q.summary, &q.head)
        }
        "sync_arrived" => {
            let q: Arrived = fields(request)?;
            download::arrived(store, &q.receipt, &q.assets, q.tag.as_deref(), now)
        }
        "sync_download_failed" => {
            let q: DownloadFailed = fields(request)?;
            download::failed(store, q.id.as_deref(), &q.error, now)
        }
        "sync_outbox" => {
            let Nothing {} = fields(request)?;
            upload::outbox(store, now)
        }
        "sync_ready" => {
            let q: Ready = fields(request)?;
            upload::ready(store, &q.id, &q.capturing)
        }
        "sync_plan" => {
            let q: Next = fields(request)?;
            upload::plan(store, &q.id, q.head.as_ref(), now)
        }
        "sync_sent" => {
            let q: Sent = fields(request)?;
            upload::sent(store, &q.receipt, q.tag.as_deref(), now)
        }
        "sync_delete_plan" => {
            let q: Next = fields(request)?;
            upload::delete_plan(store, &q.id, q.head.as_ref(), now)
        }
        "sync_delete_sent" => {
            let q: Receipt = fields(request)?;
            upload::delete_sent(store, &q.receipt)
        }
        "sync_failed" => {
            let q: UploadFailed = fields(request)?;
            upload::failed(store, &q.id, q.step, &q.error, now)
        }
        "sync_states" => {
            let q: States = fields(request)?;
            ledger::states(store, q.unless).map_err(String::from)
        }
        "sync_check" => {
            let Nothing {} = fields(request)?;
            ledger::check(store).map(|()| json!({})).map_err(String::from)
        }
        "sync_device" => {
            let Nothing {} = fields(request)?;
            Ok(json!({"id":meta::device_id(store)}))
        }
        "sync_prune" => {
            let q: Prune = fields(request)?;
            ledger::prune(store, q.apply).map_err(String::from)
        }
        "share_leave" => {
            let q: File = fields(request)?;
            handoff::leave(store, &note(store, &q.file)?)
        }
        "share_plan" => {
            let q: SharePlan = fields(request)?;
            handoff::plan(store, &note(store, &q.file)?, q.head.as_ref(), now)
        }
        "share_sent" => {
            let q: ShareSent = fields(request)?;
            handoff::sent(store, &q.receipt, q.tag.as_deref(), &q.origin, now)
        }
        "share_failed" => {
            let q: ShareFailed = fields(request)?;
            handoff::failed(store, &q.error, now);
            Ok(json!({}))
        }
        "logs_upload" => device_logs::upload_plan(store, &fields(request)?, now),
        "logs_uploaded" => {
            let q: LogsSent = fields(request)?;
            device_logs::uploaded(store, &q.receipt, q.is_done)
        }
        "logs_register" => {
            let q: LogDevices = fields(request)?;
            device_logs::register(store, q.known.as_deref(), now)
        }
        "logs_collect" => device_logs::collect_plan(store, &fields(request)?, now),
        "logs_collected" => {
            let q: LogArrived = fields(request)?;
            device_logs::collected(store, &q.receipt, &q.path)
        }
        _ => return Err(Failure::Invalid),
    };
    // A ledger that broke fails every call from now on: Swift must know that from one note that could not be handled.
    said.map_err(|reason| if ledger::check(store).is_err() { Failure::Ledger } else { Failure::Refused(reason) })
}
