//! iCloud synchronization of notes. Swift holds the CloudKit calls, when a pass runs and what is told on the screen
//! (`CloudRecordingSyncService`); everything that is decided is decided here.
//!
//! A note is one record: its files, and a manifest that names them. `sync/state.json` with its journal (`ledger`) says
//! for every note which version of the record this device has, and whether the note waits to be sent or deleted there.
//! Nothing is ever saved over a version of the record that this device has not taken in.

mod bundle;
mod download;
mod handoff;
mod install;
mod ledger;
mod merge;
mod meta;
mod ops;
mod scan;
mod upload;

use std::path::Path;

use chrono::{DateTime, Local, TimeZone, Utc};
use serde::{Deserialize, Serialize};

pub(crate) use ledger::{Entry, Ledger, Status};
pub(crate) use meta::known_device_id;
pub(crate) use ops::{answer, restore, to_trash, Failure};

/// With the fraction of a second that the file system or CloudKit gave. On disk there are whole seconds.
pub(crate) type Time = DateTime<Utc>;

/// Whole seconds are compared: the ledger and the manifest keep no more.
pub(crate) fn is_newer(one: Time, than: Time) -> bool {
    one.timestamp() > than.timestamp()
}

/// `2026-12-25T01:02:03Z`, the way Swift's `.iso8601` strategy writes and reads dates.
pub(crate) mod whole_seconds {
    use super::*;

    pub(crate) fn serialize<S: serde::Serializer>(time: &Time, to: S) -> Result<S::Ok, S::Error> {
        to.serialize_str(&crate::identity::iso8601(*time))
    }

    pub(crate) fn deserialize<'de, D: serde::Deserializer<'de>>(from: D) -> Result<Time, D::Error> {
        read(&String::deserialize(from)?).ok_or_else(|| serde::de::Error::custom("not a date"))
    }

    /// Swift's decoder takes a fraction as well: one such date must not shut a whole ledger.
    fn read(text: &str) -> Option<Time> {
        let date = (!text.contains([' ', 't', 'z'])).then(|| DateTime::parse_from_rfc3339(text).ok()).flatten()?;
        // chrono takes second 60 in any minute.
        (date.timestamp_subsec_nanos() < 1_000_000_000).then(|| date.to_utc())
    }

    pub(crate) mod optional {
        use super::*;

        pub(crate) fn serialize<S: serde::Serializer>(time: &Option<Time>, to: S) -> Result<S::Ok, S::Error> {
            match time {
                Some(time) => super::serialize(time, to),
                None => to.serialize_none(),
            }
        }

        pub(crate) fn deserialize<'de, D: serde::Deserializer<'de>>(from: D) -> Result<Option<Time>, D::Error> {
            let Some(text) = Option::<String>::deserialize(from)? else { return Ok(None) };
            super::read(&text).map(Some).ok_or_else(|| serde::de::Error::custom("not a date"))
        }
    }
}

/// Milliseconds since 1970: how times come from Swift and go there.
pub(crate) fn from_millis(millis: i64) -> Time {
    Utc.timestamp_millis_opt(millis).single().unwrap_or_default()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Role {
    Primary,
    Metadata,
    /// Of older builds, which kept several media in one note. No longer made.
    Attachment,
    Screenshot,
    Mini,
    Other,
}

/// A file of a note, as the manifest lists it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Listed {
    pub(crate) role: Role,
    pub(crate) relative_path: String,
    pub(crate) file_name: String,
    pub(crate) byte_size: u64,
    #[serde(with = "whole_seconds")]
    pub(crate) modified_at: Time,
}

/// Travels in the record's `manifestJSON`. Older builds read it: its shape is fixed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Manifest {
    pub(crate) sync_id: String,
    pub(crate) filename_prefix: String,
    #[serde(with = "whole_seconds")]
    pub(crate) created_at: Time,
    #[serde(with = "whole_seconds")]
    pub(crate) updated_at: Time,
    pub(crate) origin_device_id: String,
    pub(crate) schema_version: i64,
    pub(crate) files: Vec<Listed>,
    pub(crate) is_deleted: bool,
}

/// What a record is and which version of it, without its files.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Summary {
    pub(crate) id: String,
    /// Milliseconds.
    pub(crate) updated_at: i64,
    pub(crate) is_deleted: bool,
    /// CloudKit's change tag.
    pub(crate) tag: Option<String>,
}

impl Summary {
    pub(crate) fn time(&self) -> Time {
        from_millis(self.updated_at)
    }

    /// Whether the files here hold this very version.
    pub(crate) fn is_seen(&self, entry: Option<&Entry>) -> bool {
        match entry {
            None => false,
            Some(Entry { cloud_change_tag: Some(tag), .. }) => self.tag.as_ref() == Some(tag),
            // Older builds kept no tag for a download, only the record's time.
            Some(entry) => self.time().timestamp() == entry.updated_at.timestamp(),
        }
    }
}

/// What CloudKit answered instead of what it was asked for.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudError {
    /// `CKError.Code`; `None` for any other error.
    pub(crate) code: Option<i64>,
    /// Seconds.
    pub(crate) retry_after: Option<f64>,
    pub(crate) text: String,
}

/// `CKError.Code`, held against Swift's by `SyncErrorCodeTests`.
pub(crate) mod code {
    pub(crate) const NETWORK_UNAVAILABLE: i64 = 3;
    pub(crate) const NETWORK_FAILURE: i64 = 4;
    pub(crate) const SERVICE_UNAVAILABLE: i64 = 6;
    pub(crate) const REQUEST_RATE_LIMITED: i64 = 7;
    pub(crate) const ZONE_BUSY: i64 = 23;
    pub(crate) const QUOTA_EXCEEDED: i64 = 25;
}

impl CloudError {
    /// The next request would fail too.
    pub(crate) fn stops_the_pass(&self) -> bool {
        use code::*;
        matches!(self.code, Some(REQUEST_RATE_LIMITED | SERVICE_UNAVAILABLE | ZONE_BUSY)) || self.is_network_loss()
    }

    /// A network that comes back mends it.
    pub(crate) fn is_network_loss(&self) -> bool {
        matches!(self.code, Some(code::NETWORK_FAILURE | code::NETWORK_UNAVAILABLE))
    }

    /// How long CloudKit asked to wait, an hour at most.
    pub(crate) fn wait(&self) -> Option<f64> {
        self.retry_after.filter(|seconds| self.code.is_some() && *seconds > 0.0).map(|seconds| seconds.min(3600.0))
    }
}

/// The newest of a note's file and its sidecar: every edit lands in one of them. A link counts as its target.
pub(crate) fn local_version(file: &Path) -> Option<Time> {
    let modified = |path: &Path| std::fs::metadata(path).and_then(|entry| entry.modified()).ok().map(Time::from);
    modified(file).max(modified(&crate::store::sidecar_path(file)))
}

/// The file that a path of the ledger or of a hand-off names. Older ledgers hold absolute paths and URLs.
pub(crate) fn file_at(store: &crate::Store, relative: &str) -> std::path::PathBuf {
    meta::resolve_stored_path(store, relative)
}

#[allow(unused)]
pub(crate) fn local(time: Time) -> DateTime<Local> {
    time.with_timezone(&Local)
}
