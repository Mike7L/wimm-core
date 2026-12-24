//! A note's durable identity, allocated before capture starts, and the file
//! name derived from it: `Wimm_yyyy-MM-dd_HH-mm-ss_<id prefix>.<ext>`.

use std::path::{Path, PathBuf};

use anyhow::Result;
use chrono::{DateTime, Local, LocalResult, NaiveDateTime, SecondsFormat, TimeZone, Utc};
use serde_json::json;
use uuid::Uuid;

use crate::sidecar::{self, Sidecar};
use crate::store::{extension_lowercased, file_base, sidecar_path};

pub const RECORDING_ID_KEY: &str = "recordingId";
pub const CREATED_AT_KEY: &str = "createdAt";
pub const FILE_EXTENSION_KEY: &str = "fileExtension";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordingIdentity {
    pub id: Uuid,
    pub created_at: DateTime<Local>,
}

impl RecordingIdentity {
    pub fn new() -> Self {
        Self::at(Local::now())
    }

    pub fn at(created_at: DateTime<Local>) -> Self {
        RecordingIdentity { id: Uuid::new_v4(), created_at }
    }

    /// 32 uppercase hex digits.
    pub fn compact_id(&self) -> String {
        self.id.simple().to_string().to_uppercase()
    }

    /// `36`-character uppercase form, as Foundation prints a UUID.
    pub fn uuid_string(&self) -> String {
        self.id.hyphenated().to_string().to_uppercase()
    }

    /// The stamp carries seconds on purpose: the library is ordered by file name.
    pub fn file_name(&self, extension: &str, id_length: usize) -> String {
        file_name(self.id, self.created_at, extension, id_length)
    }

    /// A path in `directory` that neither a file nor a sidecar occupies. On a
    /// short-id collision inside one second the visible id grows.
    pub fn new_file_path(&self, directory: &Path, extension: &str) -> PathBuf {
        let free = |candidate: &Path| !candidate.exists() && !sidecar_path(candidate).exists();
        for length in [8, 12, 32] {
            let candidate = directory.join(self.file_name(extension, length));
            if free(&candidate) {
                return candidate;
            }
        }
        let base = self.file_name("", 32);
        let extension = extension.trim_matches('.');
        let mut index = 2;
        loop {
            let candidate = directory.join(format!("{base}_{index}.{extension}"));
            if free(&candidate) {
                return candidate;
            }
            index += 1;
        }
    }

    /// Seeds the sidecar before capture begins; later writes merge with it.
    pub fn persist(&self, file: &Path) -> Result<()> {
        let mut updates = Sidecar::new();
        updates.insert(RECORDING_ID_KEY.into(), json!(self.uuid_string()));
        updates.insert(CREATED_AT_KEY.into(), json!(iso8601(self.created_at)));
        let ext = extension_lowercased(file);
        if !ext.is_empty() && ext != "json" {
            updates.insert(FILE_EXTENSION_KEY.into(), json!(ext));
        }
        sidecar::upsert(&sidecar_path(file), updates)
    }
}

/// With the wall clock of `at`'s zone.
pub(crate) fn file_name<Tz: TimeZone>(id: Uuid, at: DateTime<Tz>, extension: &str, id_length: usize) -> String {
    let compact = id.simple().to_string().to_uppercase();
    let length = id_length.clamp(8, compact.len());
    let base = format!("Wimm_{}_{}", at.naive_local().format("%Y-%m-%d_%H-%M-%S"), &compact[..length]);
    let extension = extension.trim_matches('.');
    if extension.is_empty() { base } else { format!("{base}.{extension}") }
}

impl Default for RecordingIdentity {
    fn default() -> Self {
        Self::new()
    }
}

/// `2026-11-29T00:19:25Z`
pub fn iso8601<Tz: TimeZone>(date: DateTime<Tz>) -> String {
    date.with_timezone(&Utc).to_rfc3339_opts(SecondsFormat::Secs, true)
}

/// The capture moment encoded in a file name. Three shapes are live on disk:
/// second precision, the minute-truncated variant, and `Wimm_Stream_` segments.
pub fn date_from_file_name(path: &Path) -> Option<DateTime<Local>> {
    let base = file_base(path);
    // The hour that repeats when summer time ends is read as its second pass, like Swift's
    // DateFormatter does. chrono does not always return the two in time order, so
    // `earliest` and `latest` cannot be relied on here.
    let local = |naive: NaiveDateTime| match Local.from_local_datetime(&naive) {
        LocalResult::Ambiguous(one, other) => Some(one.max(other)),
        clear => clear.single(),
    };
    if let Some(stamp) = base.strip_prefix("recording_") {
        let stamp: String = stamp.chars().take(20).collect();
        for format in ["%Y-%m-%dT%H-%M-%SZ", "%Y-%m-%dT%H:%M:%SZ"] {
            if let Ok(naive) = NaiveDateTime::parse_from_str(&stamp, format) {
                return Some(Utc.from_utc_datetime(&naive).with_timezone(&Local));
            }
        }
    }
    if let Some(stamp) = base.strip_prefix("Wimm_Stream_") {
        let stamp: String = stamp.chars().take(15).collect();
        return NaiveDateTime::parse_from_str(&stamp, "%Y%m%d_%H%M%S").ok().and_then(local);
    }
    let stamp = base.strip_prefix("Wimm_")?;
    let seconds: String = stamp.chars().take(19).collect();
    if let Ok(naive) = NaiveDateTime::parse_from_str(&seconds, "%Y-%m-%d_%H-%M-%S") {
        return local(naive);
    }
    let minutes: String = stamp.chars().take(16).collect();
    NaiveDateTime::parse_from_str(&format!("{minutes}-00"), "%Y-%m-%d_%H-%M-%S")
        .ok()
        .and_then(local)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{Datelike, Timelike};

    fn identity() -> RecordingIdentity {
        RecordingIdentity {
            id: Uuid::parse_str("61db96d3-2560-4fd8-aed3-d051f614ae10").unwrap(),
            created_at: Local.with_ymd_and_hms(2026, 11, 29, 1, 19, 21).unwrap(),
        }
    }

    #[test]
    fn file_name_matches_the_swift_shape() {
        let identity = identity();
        assert_eq!(identity.file_name("aac", 8), "Wimm_2026-11-29_01-19-21_61DB96D3.aac");
        assert_eq!(identity.file_name("", 4), "Wimm_2026-11-29_01-19-21_61DB96D3");
        assert_eq!(
            identity.file_name(".md", 32),
            "Wimm_2026-11-29_01-19-21_61DB96D325604FD8AED3D051F614AE10.md"
        );
        assert_eq!(identity.uuid_string(), "61DB96D3-2560-4FD8-AED3-D051F614AE10");
    }

    #[test]
    fn collision_grows_the_visible_id() {
        let dir = tempfile::tempdir().unwrap();
        let identity = identity();
        let first = identity.new_file_path(dir.path(), "aac");
        assert!(first.ends_with("Wimm_2026-11-29_01-19-21_61DB96D3.aac"));
        std::fs::write(&first, b"x").unwrap();
        let second = identity.new_file_path(dir.path(), "aac");
        assert!(second.ends_with("Wimm_2026-11-29_01-19-21_61DB96D32560.aac"));
        // A sidecar alone also occupies the name.
        std::fs::write(dir.path().join("Wimm_2026-11-29_01-19-21_61DB96D32560.meta.json"), b"{}").unwrap();
        let third = identity.new_file_path(dir.path(), "aac");
        assert!(third.ends_with("Wimm_2026-11-29_01-19-21_61DB96D325604FD8AED3D051F614AE10.aac"));
    }

    /// Runs its check only in a time zone with summer time, not in UTC.
    #[test]
    fn the_repeated_hour_is_its_second_pass() {
        for day in 1..=365 {
            let morning = Local.with_ymd_and_hms(2026, 1, 1, 12, 0, 0).unwrap().date_naive() + chrono::Days::new(day);
            let naive = morning.and_hms_opt(2, 30, 0).unwrap();
            let LocalResult::Ambiguous(first, second) = Local.from_local_datetime(&naive) else { continue };
            let name = format!("Wimm_{}_AAAAAAAA.aac", naive.format("%Y-%m-%d_%H-%M-%S"));
            let read = date_from_file_name(Path::new(&name)).unwrap();
            assert_eq!(read, first.max(second));
            assert_ne!(read, first.min(second));
        }
    }

    #[test]
    fn parses_all_three_name_shapes() {
        let seconds = date_from_file_name(Path::new("Wimm_2026-11-29_01-19-21_61DB96D3.aac")).unwrap();
        assert_eq!((seconds.day(), seconds.hour(), seconds.second()), (29, 1, 21));
        let minutes = date_from_file_name(Path::new("Wimm_2026-07-28_14-05_ABCDEF12.m4a")).unwrap();
        assert_eq!((minutes.hour(), minutes.minute(), minutes.second()), (14, 5, 0));
        let stream = date_from_file_name(Path::new("Wimm_Stream_20260102_030405_1.m4a")).unwrap();
        assert_eq!((stream.month(), stream.day(), stream.second()), (1, 2, 5));
        let legacy = date_from_file_name(Path::new("recording_2026-07-22T22-19-11Z.m4a")).unwrap();
        assert_eq!(legacy.with_timezone(&Utc), Utc.with_ymd_and_hms(2026, 7, 22, 22, 19, 11).unwrap());
        assert!(date_from_file_name(Path::new("Требования - 2015-09-18.txt")).is_none());
    }

    #[test]
    fn persist_writes_identity_keys() {
        let dir = tempfile::tempdir().unwrap();
        let identity = identity();
        let file = identity.new_file_path(dir.path(), "aac");
        identity.persist(&file).unwrap();
        let stored = sidecar::read(&sidecar_path(&file)).unwrap();
        assert_eq!(stored[RECORDING_ID_KEY], "61DB96D3-2560-4FD8-AED3-D051F614AE10");
        assert!(stored[CREATED_AT_KEY].as_str().unwrap().ends_with('Z'));
    }
}
