//! Delivery between the Mac library and an always-online mirror (a Windows
//! machine over Tailscale, `Rust/docs/windows-mirror.md`): one pass takes in
//! what the mirror queued in its `Outbox/` and sends the Mac's sidecars, text
//! notes and personal document back. Studio runs a pass for each mirror it
//! knows (`wimm-worker mirror`); the same order of steps as the rclone branch
//! of `scripts/sync_mirror.sh`, which it replaces.
//!
//! The transport is `rclone` over SFTP, with the remote configured in rclone
//! and the key in `ssh-agent`. Nothing here opens a connection itself.
use crate::{outbox, trash, Store};
use anyhow::{bail, Context, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
    process::Command,
};

/// One mirror: the rclone remote and the folder that holds `Recordings/`
/// (`sofia:/C:/Users/User/WimmData`), and the document to send, if any.
pub struct Target {
    pub remote: String,
    pub document: Option<PathBuf>,
}

/// What a pass did. `ok` is false when a step failed; the next pass repeats it.
#[derive(Serialize, Default, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub ok: bool,
    /// Another pass to the same mirror still runs; this one did nothing.
    pub busy: bool,
    /// Messages found in the mirror's Outbox.
    pub fetched: usize,
    /// Messages now in this library (new, or delivered before and confirmed).
    pub delivered: usize,
    /// Messages that stay in the mirror's Outbox for now, delivered or not;
    /// none when the Outbox could not be read.
    pub waiting: Option<usize>,
    /// Messages refused with the reason (invalid, conflicting): they stay in the Outbox.
    pub retained: Vec<Retained>,
    /// Trash requests and cancels taken into Studio's queue.
    pub trash_requests: usize,
    /// The step that failed and what rclone or the import said.
    pub errors: Vec<String>,
}

#[derive(Serialize, Debug)]
pub struct Retained {
    pub file: String,
    pub reason: String,
}

/// `rclone` where Homebrew puts it: an app's PATH has neither folder.
pub fn find_rclone() -> Option<PathBuf> {
    ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].into_iter().map(PathBuf::from).find(|p| p.is_file())
}

pub fn run(store: &Store, target: &Target, rclone: &Path) -> Report {
    let mut report = Report::default();
    let lock = match lock(store, &target.remote) {
        Ok(Some(lock)) => lock,
        Ok(None) => {
            report.busy = true;
            report.ok = true;
            return report;
        }
        Err(e) => {
            report.errors.push(format!("блокировка: {e:#}"));
            return report;
        }
    };
    let batch = match batch_dir() {
        Ok(dir) => dir,
        Err(e) => {
            report.errors.push(format!("временная папка: {e:#}"));
            return report;
        }
    };
    pass(store, target, &Rclone { binary: rclone }, &batch, &mut report);
    let _ = fs::remove_dir_all(&batch);
    drop(lock);
    report.ok = report.errors.is_empty();
    report
}

fn pass(store: &Store, target: &Target, rclone: &Rclone, batch: &Path, report: &mut Report) {
    let remote = target.remote.trim_end_matches('/');
    let outbox = format!("{remote}/Outbox");
    let recordings = store.recordings_dir();

    // Messages first, audio second: a message is written after its audio is
    // whole, so every message in the batch has complete audio beside it.
    let mut ack = Vec::new();
    let pulled = rclone
        .run(&["copy", &outbox, path(batch), "--max-depth", "1", "--include", "*.json", "--max-size", "6100000"])
        .and_then(|_| {
            rclone.run(&["copy", &outbox, path(batch), "--max-depth", "1", "--include", "*.opus", "--max-size", "2G"])
        });
    match pulled {
        Ok(_) => {
            report.fetched = count_messages(batch);
            match outbox::import_reporting(store, batch) {
                Ok(imported) => {
                    report.delivered = imported.messages;
                    report.retained = imported
                        .retained
                        .into_iter()
                        .map(|(file, reason)| Retained { file, reason })
                        .collect();
                    ack = imported.ack;
                }
                Err(e) => report.errors.push(format!("импорт Outbox: {e:#}")),
            }
        }
        Err(e) => report.errors.push(format!("забор Outbox: {e:#}")),
    }
    if pulled_ok(&report.errors) {
        report.waiting = Some(report.fetched);
    }

    // Trash requests and cancels made on the mirror go to Studio's queue;
    // Studio alone moves notes. A failure here never holds back the notes above.
    let trash_dir = batch.join("trash");
    let mut trash_ack = Vec::new();
    let trash_remote = format!("{outbox}/trash");
    let listed = rclone
        .run(&["lsf", &trash_remote, "--max-depth", "1", "--include", "*.request", "--include", "*.cancel"])
        .unwrap_or_default();
    if !listed.trim().is_empty() {
        let taken = fs::create_dir_all(&trash_dir).map_err(anyhow::Error::from).and_then(|_| {
            rclone.run(&[
                "copy",
                &trash_remote,
                path(&trash_dir),
                "--max-depth",
                "1",
                "--include",
                "*.request",
                "--include",
                "*.cancel",
                "--max-size",
                "1000000",
            ])
        });
        match taken.and_then(|_| trash::import(store, &trash_dir)) {
            Ok(names) => {
                if !names.is_empty() {
                    trash::wake_studio();
                }
                report.trash_requests = names.len();
                trash_ack = names;
            }
            Err(e) => report.errors.push(format!("заявки в корзину: {e:#}")),
        }
    }

    let synced = rclone.run(&[
        "sync",
        path(&recordings),
        &format!("{remote}/Recordings"),
        "--transfers",
        "16",
        "--checkers",
        "32",
        "--filter",
        "- .*",
        "--filter",
        "+ *.meta.json",
        "--filter",
        "+ *.metadata.json",
        "--filter",
        "+ *.md",
        "--filter",
        "+ *.txt",
        "--filter",
        "+ *.markdown",
        "--filter",
        "- *",
    ]);
    if let Err(e) = &synced {
        report.errors.push(format!("отправка зеркала: {e:#}"));
    }
    // Keep delivered notes searchable on the mirror until the copy above has
    // brought them back: their Outbox files leave only after it succeeded.
    if synced.is_ok() && !ack.is_empty() {
        match move_acknowledged(rclone, batch, "ack", &ack, &outbox, &format!("{remote}/Sent")) {
            Ok(()) => report.waiting = Some(report.fetched.saturating_sub(report.delivered)),
            Err(e) => report.errors.push(format!("перенос в Sent: {e:#}")),
        }
    }
    if !trash_ack.is_empty() {
        if let Err(e) =
            move_acknowledged(rclone, batch, "trash-ack", &trash_ack, &trash_remote, &format!("{remote}/Sent/trash"))
        {
            report.errors.push(format!("перенос заявок в Sent: {e:#}"));
        }
    }
    // Studio's answers go back, so `wimm notes trash --pending` on the mirror shows them.
    let receipts = store.base_dir().join("Requests").join("trash");
    if receipts.is_dir() {
        if let Err(e) = rclone.run(&[
            "copy",
            path(&receipts),
            &format!("{remote}/Receipts/trash"),
            "--max-depth",
            "1",
            "--include",
            "*.receipt.json",
        ]) {
            report.errors.push(format!("ответы на заявки: {e:#}"));
        }
    }
    if let Some(document) = &target.document {
        let sent = match document.file_name().and_then(|n| n.to_str()) {
            Some(name) if document.is_file() => {
                rclone.run(&["copyto", path(document), &format!("{remote}/{name}")]).map(|_| ())
            }
            _ => Err(anyhow::anyhow!("нет файла {}", document.display())),
        };
        if let Err(e) = sent {
            report.errors.push(format!("документ: {e:#}"));
        }
    }
}

fn pulled_ok(errors: &[String]) -> bool {
    !errors.iter().any(|e| e.starts_with("забор Outbox"))
}

fn move_acknowledged(rclone: &Rclone, batch: &Path, list: &str, names: &[String], from: &str, to: &str) -> Result<()> {
    let file = batch.join(list);
    fs::write(&file, names.iter().map(|n| format!("{n}\n")).collect::<String>())?;
    rclone.run(&["move", from, to, "--files-from-raw", path(&file), "--no-traverse", "--immutable"])?;
    Ok(())
}

fn count_messages(dir: &Path) -> usize {
    fs::read_dir(dir)
        .map(|entries| {
            entries
                .filter_map(|e| e.ok())
                .filter(|e| {
                    let name = e.file_name();
                    let name = name.to_string_lossy();
                    name.strip_suffix(".json").is_some_and(|stem| uuid::Uuid::parse_str(stem).is_ok())
                })
                .count()
        })
        .unwrap_or(0)
}

/// Released by name: closing the file is not enough while a program that another thread is just
/// starting still holds a copy of it.
struct Lock(fs::File);

impl Drop for Lock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

/// One pass per mirror at a time, across processes: a second Studio, a test
/// or an old launchd job that runs the script holds no lock of this kind, so
/// `Import/receipts/.lock` still guards the import itself.
fn lock(store: &Store, remote: &str) -> Result<Option<Lock>> {
    let dir = store.base_dir().join("sync").join("mirror");
    fs::create_dir_all(&dir)?;
    let hash = Sha256::digest(remote.as_bytes());
    let name: String = hash.iter().take(6).map(|b| format!("{b:02x}")).collect();
    let file = fs::File::create(dir.join(format!("{name}.lock")))?;
    match file.try_lock() {
        Ok(()) => Ok(Some(Lock(file))),
        Err(fs::TryLockError::WouldBlock) => Ok(None),
        Err(fs::TryLockError::Error(e)) => Err(e.into()),
    }
}

/// A fresh, private batch per pass, so late arrivals and partial transfers
/// never reach the list of files to acknowledge.
fn batch_dir() -> Result<PathBuf> {
    let dir = std::env::temp_dir().join(format!("wimm-pull.{}", uuid::Uuid::new_v4()));
    fs::DirBuilder::new().mode(0o700).create(&dir)?;
    Ok(dir)
}

fn path(p: &Path) -> &str {
    p.to_str().unwrap_or_default()
}

struct Rclone<'a> {
    binary: &'a Path,
}

impl Rclone<'_> {
    /// Fails fast on a mirror that is offline: the next pass tries again.
    fn run(&self, args: &[&str]) -> Result<String> {
        let output = Command::new(self.binary)
            .args(args)
            .args(["--contimeout", "20s", "--timeout", "2m", "--retries", "1", "--low-level-retries", "3"])
            .output()
            .with_context(|| format!("rclone {}", args[0]))?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let last = stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim();
            let last: String = last.chars().take(300).collect();
            bail!("rclone {} завершился с кодом {}: {last}", args[0], output.status.code().unwrap_or(-1));
        }
        Ok(String::from_utf8_lossy(&output.stdout).into_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The mirror is a plain folder: rclone treats a local path as a remote.
    fn setup() -> Option<(tempfile::TempDir, Store, PathBuf, PathBuf)> {
        let rclone = find_rclone()?;
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path().join("Mac"));
        store.ensure_dirs().unwrap();
        let mirror = dir.path().join("Mirror");
        fs::create_dir_all(mirror.join("Outbox")).unwrap();
        Some((dir, store, mirror, rclone))
    }

    fn queue_text(mirror: &Path, id: &str, title: &str) {
        let message = json!({
            "version": 1, "id": id, "createdAt": "2026-12-20T23:31:26+01:00",
            "title": title, "markdown": format!("{title}\n"), "source": "cli"
        });
        fs::write(mirror.join("Outbox").join(format!("{id}.json")), message.to_string()).unwrap();
    }

    /// Notes, not sidecars: the title is in both.
    fn notes_containing(store: &Store, text: &str) -> usize {
        fs::read_dir(store.recordings_dir())
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.path().extension() == Some("md".as_ref()))
            .filter(|e| fs::read_to_string(e.path()).is_ok_and(|t| t.contains(text)))
            .count()
    }

    fn target(mirror: &Path, document: Option<PathBuf>) -> Target {
        Target { remote: mirror.to_str().unwrap().into(), document }
    }

    #[test]
    fn delivers_once_and_moves_to_sent() {
        let Some((dir, store, mirror, rclone)) = setup() else { return };
        let id = "11111111-2222-4333-8444-555555555555";
        queue_text(&mirror, id, "Тестовая заметка MIRRORTEST1");
        fs::write(store.recordings_dir().join("Wimm_2026-12-01_10-00-00_AAAAAAAA.md"), "старая").unwrap();
        let document = dir.path().join("doc.md");
        fs::write(&document, "# Документ\n").unwrap();

        let report = run(&store, &target(&mirror, Some(document)), &rclone);
        assert!(report.ok, "{report:?}");
        assert_eq!((report.fetched, report.delivered, report.waiting), (1, 1, Some(0)));
        assert_eq!(notes_containing(&store, "MIRRORTEST1"), 1);
        assert!(mirror.join("Sent").join(format!("{id}.json")).is_file());
        assert!(!mirror.join("Outbox").join(format!("{id}.json")).exists());
        assert!(mirror.join("Recordings").join("Wimm_2026-12-01_10-00-00_AAAAAAAA.md").is_file());
        assert!(mirror.join("doc.md").is_file());

        // A move that copied to Sent but never removed its source leaves the
        // same file in the Outbox: the replay makes no second note and the
        // move finishes. (A message re-queued with new bytes is refused by
        // `--immutable` and stays visible as an error: delivered messages are
        // never edited.)
        let sent = mirror.join("Sent").join(format!("{id}.json"));
        let left = mirror.join("Outbox").join(format!("{id}.json"));
        fs::copy(&sent, &left).unwrap();
        fs::File::options()
            .write(true)
            .open(&left)
            .unwrap()
            .set_modified(fs::metadata(&sent).unwrap().modified().unwrap())
            .unwrap();
        let again = run(&store, &target(&mirror, None), &rclone);
        assert!(again.ok, "{again:?}");
        assert_eq!((again.fetched, again.delivered, again.waiting), (1, 1, Some(0)));
        assert_eq!(notes_containing(&store, "MIRRORTEST1"), 1);
    }

    #[test]
    fn keeps_a_refused_message_in_the_outbox() {
        let Some((_dir, store, mirror, rclone)) = setup() else { return };
        let id = "22222222-2222-4333-8444-555555555555";
        fs::write(mirror.join("Outbox").join(format!("{id}.json")), "{\"version\": 9}").unwrap();
        let report = run(&store, &target(&mirror, None), &rclone);
        assert!(report.ok, "{report:?}");
        assert_eq!((report.fetched, report.delivered, report.waiting), (1, 0, Some(1)));
        assert_eq!(report.retained.len(), 1);
        assert!(mirror.join("Outbox").join(format!("{id}.json")).is_file());
    }

    #[test]
    fn unreachable_mirror_reports_and_keeps_nothing() {
        let Some((_dir, store, _mirror, rclone)) = setup() else { return };
        let report = run(&store, &Target { remote: "wimm-test-no-such-remote:".into(), document: None }, &rclone);
        assert!(!report.ok);
        assert!(report.errors.iter().any(|e| e.starts_with("забор Outbox")), "{report:?}");
        assert_eq!((report.delivered, report.waiting), (0, None));
    }

    #[test]
    fn a_second_pass_to_the_same_mirror_waits() {
        let Some((_dir, store, mirror, rclone)) = setup() else { return };
        let held = lock(&store, mirror.to_str().unwrap()).unwrap().unwrap();
        let report = run(&store, &target(&mirror, None), &rclone);
        assert!(report.busy && report.ok);
        drop(held);
        assert!(!run(&store, &target(&mirror, None), &rclone).busy);
    }
}
