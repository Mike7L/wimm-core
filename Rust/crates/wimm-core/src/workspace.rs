//! The folder an outside agent works in: a document, its registry and `secretary/`. Swift's
//! `SecretaryWorkspace` and `SecretaryRunLock` name and lock the same files.
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Datelike, FixedOffset, NaiveDate, SecondsFormat, TimeDelta, Weekday};
use serde_json::{json, Value};

use crate::sidecar::write_atomically;

pub(crate) struct Workspace {
    pub(crate) root: PathBuf,
}

impl Workspace {
    /// The nearest folder above the document with a `secretary/`.
    pub(crate) fn of(document: &Path) -> Result<Workspace, String> {
        let root = document.ancestors().skip(1).take(4).find(|folder| folder.join("secretary").is_dir());
        let root = root.ok_or_else(|| format!("{} is not inside a workspace with a secretary/ folder.", document.display()))?;
        Ok(Workspace { root: root.to_path_buf() })
    }

    pub(crate) fn runs(&self) -> PathBuf {
        self.root.join("secretary/runs")
    }
}

/// One writer at a time in a workspace: `secretary/runs/.lock`, made new. The lock of a process
/// that is gone is taken over.
pub(crate) struct RunLock(PathBuf);

impl RunLock {
    pub(crate) fn acquire(runs: &Path, run: &str) -> Result<RunLock, String> {
        let failed = |error: io::Error| format!("The secretary's run lock cannot be made ({error}).");
        fs::create_dir_all(runs).map_err(failed)?;
        let path = runs.join(".lock");
        for _ in 0..2 {
            match OpenOptions::new().write(true).create_new(true).mode(0o644).open(&path) {
                Ok(mut file) => {
                    let lock = RunLock(path);
                    writeln!(file, "{}", json!({"pid":std::process::id(), "run":run})).map_err(failed)?;
                    return Ok(lock);
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(failed(error)),
            }
            let holder: Value = fs::read(&path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
            let process = holder["pid"].as_i64().and_then(|pid| i32::try_from(pid).ok());
            if !process.is_some_and(is_gone) {
                return Err(busy(holder["run"].as_str().unwrap_or("unknown")));
            }
            let _ = fs::remove_file(&path);
        }
        Err(busy("unknown"))
    }
}

/// Whether some run holds the workspace. The lock of a process that is gone holds nothing.
pub(crate) fn is_busy(runs: &Path) -> bool {
    let Ok(bytes) = fs::read(runs.join(".lock")) else { return false };
    let holder = serde_json::from_slice::<Value>(&bytes).ok().and_then(|holder| i32::try_from(holder["pid"].as_i64()?).ok());
    !holder.is_some_and(is_gone)
}

/// Whether this process holds the lock for `run`: Swift takes it before it asks a model.
pub(crate) fn is_locked_for(runs: &Path, run: &str) -> bool {
    let holder = fs::read(runs.join(".lock")).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    holder.is_some_and(|holder| holder["pid"] == std::process::id() && holder["run"] == run)
}

impl Drop for RunLock {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn busy(run: &str) -> String {
    format!("Another secretary run is in progress ({run}).")
}

fn is_gone(process: i32) -> bool {
    // SAFETY: signal 0 only asks whether the process is there.
    unsafe { libc::kill(process, 0) != 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) }
}

/// A copy of the document before it changes, `.backups/me.2026-12-25-101500-before-secretary.md` beside it: Studio
/// reads the time from the name. A second one in the same second gets a number. Nobody may read the copy who may
/// not read the document. Returns its path from `root` on.
pub(crate) fn back_up(document: &Path, text: &[u8], root: &Path, now: DateTime<FixedOffset>) -> io::Result<String> {
    let folder = document.parent().unwrap_or(Path::new("/")).join(".backups");
    fs::create_dir_all(&folder)?;
    let mode = fs::metadata(document)?.permissions();
    let part = |part: Option<&std::ffi::OsStr>| part.unwrap_or_default().to_string_lossy().into_owned();
    let name = format!("{}.{}-before-secretary", part(document.file_stem()), now.format("%Y-%m-%d-%H%M%S"));
    let ending = part(document.extension());
    let mut number = 1;
    loop {
        let copy = folder.join(if number == 1 { format!("{name}.{ending}") } else { format!("{name}_{number}.{ending}") });
        match OpenOptions::new().write(true).create_new(true).mode(0o600).open(&copy) {
            Ok(mut file) => {
                file.set_permissions(mode)?;
                file.write_all(text)?;
                file.sync_all()?;
                return Ok(copy.strip_prefix(root).unwrap_or(&copy).to_string_lossy().into_owned());
            }
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => number += 1,
            Err(error) => return Err(error),
        }
    }
}

/// Keeps the file's mode, and a link stays a link.
pub(crate) fn replace(path: &Path, text: &[u8]) -> io::Result<()> {
    let path = fs::canonicalize(path).unwrap_or_else(|_| path.into());
    let mode = fs::metadata(&path).ok().map(|now| now.permissions());
    write_atomically(&path, text, mode)
}

/// `20261025-183012-3fa9` by the clock on the wall: sortable, and `tag` tells two of one second apart.
pub(crate) fn run_id(now: DateTime<FixedOffset>, tag: &str) -> String {
    format!("{}-{tag}", now.format("%Y%m%d-%H%M%S"))
}

/// Whether a folder of `runs` has such a name.
pub(crate) fn is_run_id(name: &str) -> bool {
    let is = |part: Option<&str>, size: usize, fits: fn(&u8) -> bool| part.is_some_and(|part| part.len() == size && part.bytes().all(|byte| fits(&byte)));
    let mut parts = name.split('-');
    let is_hex = |byte: &u8| byte.is_ascii_digit() || (b'a'..=b'f').contains(byte);
    is(parts.next(), 8, u8::is_ascii_digit) && is(parts.next(), 6, u8::is_ascii_digit) && is(parts.next(), 4, is_hex) && parts.next().is_none()
}

pub(crate) fn stamp(now: DateTime<FixedOffset>) -> String {
    now.to_rfc3339_opts(SecondsFormat::Secs, true)
}

/// The registry's days are Berlin's wherever the Mac is.
pub(crate) fn berlin_day(now: DateTime<FixedOffset>) -> String {
    let utc = now.naive_utc();
    // Summer time lasts from 01:00 UTC on the last Sunday of March to that of October.
    let turn = |month| {
        let last = NaiveDate::from_ymd_opt(utc.year(), month, 31).expect("both months have 31 days");
        last.week(Weekday::Sun).first_day().and_hms_opt(1, 0, 0).expect("a time of day")
    };
    let is_summer = (turn(3)..turn(10)).contains(&utc);
    (utc + TimeDelta::hours(if is_summer { 2 } else { 1 })).format("%Y-%m-%d").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_lock_is_refused_while_its_process_runs_and_taken_over_afterwards() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(".lock");
        let mine = RunLock::acquire(dir.path(), "first").unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), format!("{{\"pid\":{},\"run\":\"first\"}}\n", std::process::id()));
        assert_eq!(RunLock::acquire(dir.path(), "second").err().unwrap(), "Another secretary run is in progress (first).");
        drop(mine);
        assert!(!path.exists());

        let mut gone = std::process::Command::new("true").spawn().unwrap();
        gone.wait().unwrap();
        fs::write(&path, format!("{{\"pid\":{},\"run\":\"dead\"}}", gone.id())).unwrap();
        drop(RunLock::acquire(dir.path(), "third").unwrap());
        // Another program may be about to write its name into it.
        fs::write(&path, "").unwrap();
        assert_eq!(RunLock::acquire(dir.path(), "fourth").err().unwrap(), "Another secretary run is in progress (unknown).");
        assert!(path.exists());
    }

    #[test]
    fn a_workspace_is_looked_for_in_four_folders() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("secretary")).unwrap();
        assert_eq!(Workspace::of(&dir.path().join("a/b/c/me.md")).unwrap().root, dir.path());
        assert!(Workspace::of(&dir.path().join("a/b/c/d/me.md")).is_err());
    }
}
