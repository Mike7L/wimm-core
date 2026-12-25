//! Earlier texts of a note's body, in `NoteHistory/<file>.json`, oldest first.
//!
//! Outside the sidecar: that one is read for every note and uploaded, and an editor that
//! saves at every pause would grow it. The history is only on this device, but it is
//! also where synchronization keeps the text that another device's edit replaced.

use std::fs::{self, File};
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};

use chrono::{DateTime, Local, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::identity::iso8601;
use crate::letters::{nfc, swift_trim};
use crate::marking::lock;
use crate::sidecar::write_atomically;
use crate::Store;

/// An editor saves after a second of quiet. Saves this close together are one version.
const ONE_VERSION: i64 = 5 * 60;
const LIMIT: usize = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Origin {
    /// As it stood before an edit replaced it.
    Baseline,
    Manual,
    /// An earlier version or a transcript put back.
    Restored,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Version {
    #[serde(serialize_with = "as_swift", deserialize_with = "stored_id")]
    id: Uuid,
    #[serde(serialize_with = "whole", deserialize_with = "stored_date")]
    saved_at: DateTime<Utc>,
    source: Origin,
    pub(crate) text: String,
}

fn as_swift<S: serde::Serializer>(id: &Uuid, to: S) -> Result<S::Ok, S::Error> {
    to.serialize_str(&id.hyphenated().to_string().to_uppercase())
}

fn stored_id<'de, D: serde::Deserializer<'de>>(from: D) -> Result<Uuid, D::Error> {
    Uuid::parse_str(&String::deserialize(from)?).map_err(serde::de::Error::custom)
}

fn whole<S: serde::Serializer>(date: &DateTime<Utc>, to: S) -> Result<S::Ok, S::Error> {
    to.serialize_str(&iso8601(*date))
}

fn stored_date<'de, D: serde::Deserializer<'de>>(from: D) -> Result<DateTime<Utc>, D::Error> {
    let text = String::deserialize(from)?;
    crate::evidence::parse_whole(&text).map(|date| date.to_utc()).ok_or_else(|| serde::de::Error::custom("not a date"))
}

/// The versions of one note, which nobody else changes until this is dropped.
struct History {
    file: PathBuf,
    versions: Vec<Version>,
    _lock: File,
}

impl History {
    /// One that cannot be read is set aside, so that nothing is written over it.
    fn open(store: &Store, note: &str) -> io::Result<History> {
        let folder = store.base_dir().join("NoteHistory");
        fs::create_dir_all(&folder)?;
        let lock = lock(&folder, "history")?;
        let file = path(store, note)?;
        let versions = match read(&file) {
            Ok(versions) => versions,
            Err(_) => {
                let tag = Uuid::new_v4().simple().to_string().to_uppercase();
                let mut kept = file.clone().into_os_string();
                kept.push(format!(".unreadable-{}", &tag[..8]));
                fs::rename(&file, kept)?;
                Vec::new()
            }
        };
        Ok(History { file, versions, _lock: lock })
    }

    fn add(&mut self, text: &str, source: Origin, now: DateTime<Utc>) {
        self.versions.push(Version { id: Uuid::new_v4(), saved_at: now, source, text: text.into() });
    }

    fn save(&mut self) -> io::Result<()> {
        if self.versions.len() > LIMIT {
            // The oldest is the closest thing to the original.
            self.versions.drain(1..=self.versions.len() - LIMIT);
        }
        write_atomically(&self.file, &serde_json::to_vec_pretty(&self.versions)?, None)
    }
}

/// `note` is the name of its file.
fn path(store: &Store, note: &str) -> io::Result<PathBuf> {
    if note.is_empty() || Path::new(note).file_name() != Some(note.as_ref()) {
        return Err(io::Error::new(ErrorKind::InvalidInput, "not the name of a file"));
    }
    Ok(store.base_dir().join("NoteHistory").join(format!("{note}.json")))
}

fn read(file: &Path) -> io::Result<Vec<Version>> {
    match fs::read(file) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

/// For showing: a history that cannot be read looks like none.
pub(crate) fn versions(store: &Store, note: &str) -> Vec<Version> {
    path(store, note).and_then(|file| read(&file)).unwrap_or_default()
}

/// Keeps a text that is about to be replaced. Whoever is told that it could not be kept
/// replaces nothing.
pub(crate) fn keep(store: &Store, note: &str, text: &str, now: DateTime<Local>) -> io::Result<()> {
    if swift_trim(text).is_empty() {
        return Ok(());
    }
    let mut history = History::open(store, note)?;
    if history.versions.iter().any(|version| is_same(&version.text, text)) {
        return Ok(());
    }
    history.add(text, Origin::Baseline, now.to_utc());
    history.save()
}

/// The body changed from `previous` to `new`. `previous` is kept too where it is not the last
/// version, so a text that something else changed since can always be had again.
pub(crate) fn record(
    store: &Store, note: &str, previous: &str, new: &str, source: Origin, now: DateTime<Local>,
) -> io::Result<Vec<Version>> {
    if is_same(previous, new) {
        return Ok(versions(store, note));
    }
    let now = now.to_utc();
    let mut history = History::open(store, note)?;
    let is_last = |history: &History, text: &str| history.versions.last().is_some_and(|last| is_same(&last.text, text));
    let is_kept = swift_trim(previous).is_empty() || is_last(&history, previous);
    if !is_kept {
        history.add(previous, Origin::Baseline, now);
    }
    if is_last(&history, new) {
        return Ok(history.versions);
    }
    match history.versions.last_mut() {
        Some(last)
            if source == Origin::Manual
                && last.source == Origin::Manual
                && (now - last.saved_at).num_milliseconds() < ONE_VERSION * 1000 =>
        {
            last.text = new.into();
            last.saved_at = now;
        }
        _ => history.add(new, source, now),
    }
    history.save()?;
    Ok(history.versions)
}

fn is_same(a: &str, b: &str) -> bool {
    nfc(a) == nfc(b)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeDelta;

    const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4.md";

    fn texts(versions: &[Version]) -> Vec<(&str, Origin)> {
        versions.iter().map(|version| (version.text.as_str(), version.source)).collect()
    }

    #[test]
    fn saves_close_together_are_one_version() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let start = Local::now();
        let save = |previous: &str, new: &str, seconds: i64| {
            record(&store, NOTE, previous, new, Origin::Manual, start + TimeDelta::seconds(seconds)).unwrap()
        };
        assert_eq!(texts(&save("а", "б", 0)), [("а", Origin::Baseline), ("б", Origin::Manual)]);
        assert_eq!(texts(&save("б", "в", 299)), [("а", Origin::Baseline), ("в", Origin::Manual)]);
        assert_eq!(save("в", "г", 599).len(), 3);
        // Something else changed the text since: it is kept as well.
        let all = save("чужое", "д", 600);
        assert_eq!(texts(&all[3..]), [("чужое", Origin::Baseline), ("д", Origin::Manual)]);
        assert_eq!(texts(&versions(&store, NOTE)), texts(&all));
        assert!(record(&store, "../a", "1", "2", Origin::Manual, start).is_err());
    }

    #[test]
    fn a_replaced_text_is_kept_once_and_the_oldest_stays() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let now = Local::now();
        for text in ["мой", "мои\u{306}", " \n"] {
            keep(&store, NOTE, text, now).unwrap();
        }
        assert_eq!(texts(&versions(&store, NOTE)), [("мой", Origin::Baseline)]);
        for number in 0..LIMIT + 5 {
            keep(&store, NOTE, &number.to_string(), now).unwrap();
        }
        let all = versions(&store, NOTE);
        assert_eq!((all.len(), all[0].text.as_str(), all[1].text.as_str()), (LIMIT, "мой", "6"));
    }

    #[test]
    fn a_history_that_cannot_be_read_is_set_aside() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let folder = dir.path().join("NoteHistory");
        fs::create_dir(&folder).unwrap();
        fs::write(folder.join(format!("{NOTE}.json")), "[{").unwrap();
        keep(&store, NOTE, "текст", Local::now()).unwrap();
        assert_eq!(versions(&store, NOTE).len(), 1);
        let aside = fs::read_dir(&folder).unwrap().map(|entry| entry.unwrap().path());
        let aside: Vec<_> = aside.filter(|path| path.to_string_lossy().contains(".json.unreadable-")).collect();
        assert_eq!(fs::read_to_string(&aside[0]).unwrap(), "[{");
    }
}
