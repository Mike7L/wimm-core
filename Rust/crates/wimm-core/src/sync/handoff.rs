//! Notes that an iPhone extension made and sends itself, so that the Mac has them within seconds and not when the app is
//! opened next: a shared file, or a note that an assistant saved through the relay.
//!
//! An extension never writes the ledger: that has one writer, the app. For every note it leaves a file here instead,
//! before the upload ("queue it") and again after it, now with the change tag ("it is in iCloud"). The app takes these
//! over at the start of every pass. Beside them lies the time until which CloudKit asked this device to send nothing.
//!
//! An extension has 24 MB: no file of a note but its sidecar is read here.

use std::fs;
use std::path::{Path, PathBuf};

use chrono::TimeDelta;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::ledger::Fault;
use super::merge::is_plain_name;
use super::scan::in_words;
use super::upload::{self, Head, Planned, Receipt};
use super::{file_at, meta, whole_seconds, CloudError, Entry, Ledger, Status, Time};
use crate::letters::swift_trim;
use crate::sidecar::write_atomically;
use crate::Store;

/// CloudKit's waits are cut to an hour. A time that is further ahead is not believed.
const LONGEST_WAIT: TimeDelta = TimeDelta::seconds(3660);

// MARK: - The time to wait

fn throttle_file(store: &Store) -> PathBuf {
    store.base_dir().join("sync/upload_retry_after")
}

pub(crate) fn throttled_until(store: &Store, now: Time) -> Option<Time> {
    let text = fs::read_to_string(throttle_file(store)).ok()?;
    let seconds: f64 = swift_trim(&text).parse().ok()?;
    let until = Time::from_timestamp_millis((seconds * 1000.0) as i64)?;
    (until > now && until - now <= LONGEST_WAIT).then_some(until)
}

/// For every program that sends notes of this library, now and after a restart.
pub(crate) fn note_throttle(store: &Store, until: Time) {
    let file = throttle_file(store);
    let seconds = until.timestamp() + i64::from(until.timestamp_subsec_nanos() > 0);
    // Without it the next request is refused again, and says so again.
    let _ = file.parent().map_or(Ok(()), fs::create_dir_all).and_then(|()| write_atomically(&file, seconds.to_string().as_bytes(), None));
}

// MARK: - The hand-offs

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Handoff {
    sync_id: String,
    relative_path: String,
    /// Once the record is in iCloud.
    #[serde(skip_serializing_if = "Option::is_none")]
    change_tag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "whole_seconds::optional")]
    uploaded_at: Option<Time>,
    /// The version of the files that went up.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "whole_seconds::optional")]
    local_modified_at: Option<Time>,
}

fn folder(store: &Store) -> PathBuf {
    store.base_dir().join("sync/share_handoff")
}

/// `None` for an id that would lead out of the folder.
fn path(store: &Store, id: &str) -> Option<PathBuf> {
    is_plain_name(id).then(|| folder(store).join(format!("{id}.json")))
}

impl Handoff {
    fn new(id: &str, relative: String) -> Handoff {
        Handoff { sync_id: id.into(), relative_path: relative, change_tag: None, uploaded_at: None, local_modified_at: None }
    }

    fn write(&self, store: &Store) -> Result<(), String> {
        let file = path(store, &self.sync_id).ok_or("The note's id cannot be a file name.")?;
        let written = serde_json::to_vec(self).map_err(Into::into).and_then(|text| {
            fs::create_dir_all(folder(store))?;
            write_atomically(&file, &text, None)
        });
        written.map_err(|error| format!("The hand-off to the app was not written ({error})."))
    }
}

/// Whether the app has yet to take this note over. iCloud may have it already.
pub(crate) fn waits_for(store: &Store, id: &str) -> bool {
    path(store, id).is_some_and(|file| file.exists())
}

fn is_sent(store: &Store, id: &str) -> bool {
    let text = path(store, id).and_then(|file| fs::read(file).ok());
    text.and_then(|text| serde_json::from_slice::<Handoff>(&text).ok()).is_some_and(|handoff| handoff.change_tag.is_some())
}

/// Takes over what the extensions left, and says how many notes were new to the ledger. A note that it holds already
/// stays as it is: its record came back first, or it was deleted.
pub(crate) fn adopt(store: &Store) -> Result<usize, Fault> {
    let Ok(listed) = fs::read_dir(folder(store)) else { return Ok(0) };
    let mut files: Vec<PathBuf> = listed.filter_map(|entry| Some(entry.ok()?.path())).collect();
    files.retain(|file| file.extension().is_some_and(|ending| ending == "json"));
    files.sort();
    let mut adopted = 0;
    for file in files {
        // An iPhone that was not unlocked yet cannot read it: the next pass does.
        let Ok(text) = fs::read(&file) else { continue };
        if let Ok(handoff) = serde_json::from_slice::<Handoff>(&text) {
            // After a fault the file stays for the next pass.
            adopted += usize::from(take_over(store, handoff)?);
        }
        let _ = fs::remove_file(&file);
    }
    Ok(adopted)
}

fn take_over(store: &Store, handoff: Handoff) -> Result<bool, Fault> {
    let file = file_at(store, &handoff.relative_path);
    let Ok(modified) = fs::metadata(&file).and_then(|entry| entry.modified()) else { return Ok(false) };
    // Not the time of now: that would count as a restore after a deletion elsewhere.
    let updated_at = handoff.uploaded_at.unwrap_or(modified.into());
    let relative = store.relative_path(&file);
    Ledger::with(store, |ledger| {
        if ledger.entry(&handoff.sync_id).is_some() {
            return Ok(false);
        }
        match handoff.change_tag {
            None => ledger.enqueue(&[(handoff.sync_id, relative, updated_at)], &[])?,
            tag => ledger.downloaded(Entry {
                cloud_change_tag: tag,
                local_modified_at: handoff.local_modified_at,
                ..Entry::new(&handoff.sync_id, &relative, Status::Uploaded, updated_at)
            })?,
        }
        Ok(true)
    })
}

// MARK: - What an extension does

/// For the app's next pass, once for each note: a repeated save leaves the note of a finished upload as it is.
/// `{"id":…,"is_sent":bool}`; without an id there is no such note, and nothing is left.
pub(crate) fn leave(store: &Store, file: &Path) -> Result<Value, String> {
    // `recordingId` is an id too: the sidecar is not written.
    let id = meta::id_of(file).filter(|_| file.is_file());
    if let Some(id) = id.as_ref().filter(|id| !waits_for(store, id)) {
        Handoff::new(id, store.relative_path(file)).write(store)?;
    }
    Ok(json!({"is_sent": id.as_ref().is_some_and(|id| is_sent(store, id)), "id": id}))
}

/// How an extension sends its note now: `save`, or `wait` for so many seconds, or `changed` when iCloud has a record under
/// this id. After each of these the app has the note to send, until `sent` is told of the save. `sent` is the answer when
/// that happened before.
pub(crate) fn plan(store: &Store, file: &Path, head: Option<&Head>, now: Time) -> Result<Value, String> {
    if meta::id_of(file).is_some_and(|id| is_sent(store, &id)) {
        return Ok(json!({"sent": true}));
    }
    let planned = upload::save_plan(store, file, None, head, now).map_err(|unbuilt| in_words(&unbuilt))?;
    let id = meta::id_of(file).ok_or("The note has no id.")?;
    // iOS may end the extension at any moment from here on.
    Handoff::new(&id, store.relative_path(file)).write(store)?;
    if let Some(until) = throttled_until(store, now) {
        return Ok(json!({"wait": (until - now).as_seconds_f64().ceil() as i64}));
    }
    Ok(match planned {
        Planned::Save(plan) => json!({"save": plan}),
        // The app compares the two.
        Planned::Changed(_) => json!({"changed": true}),
    })
}

/// `tag` is that of the saved record, `origin` names the extension in the log.
pub(crate) fn sent(store: &Store, receipt: &str, tag: Option<&str>, origin: &str, now: Time) -> Result<Value, String> {
    let receipt = Receipt::read(receipt)?;
    let handoff = Handoff {
        change_tag: tag.map(String::from),
        uploaded_at: Some(receipt.updated_at()),
        local_modified_at: receipt.version(),
        ..Handoff::new(&receipt.id, receipt.relative.clone())
    };
    handoff.write(store)?;
    Ok(json!({"log": [receipt.line(Some(&format!("new from={origin}")), now)]}))
}

/// The hand-off stays, so the app sends the note.
pub(crate) fn failed(store: &Store, error: &CloudError, now: Time) {
    if let Some(seconds) = error.wait() {
        note_throttle(store, now + TimeDelta::milliseconds((seconds * 1000.0).ceil() as i64));
    }
}

#[cfg(test)]
mod tests;
