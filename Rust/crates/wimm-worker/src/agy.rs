use crate::{
    journal::Job,
    server::{read_line, Message},
};
use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::{
    io::{BufReader, Write},
    os::unix::process::CommandExt,
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc::SyncSender,
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

pub struct Run {
    pub id: String,
    child: Child,
    started: Instant,
    pub result: Option<(String, String)>,
    pub eof: bool,
}
impl Drop for Run {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            // The child is leader of a fresh process group. Its PID is still reserved.
            unsafe {
                libc::kill(-(self.child.id() as i32), libc::SIGKILL);
            }
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}
fn approved_directory(dir: &Path) -> Result<std::path::PathBuf> {
    let resolved = dir.canonicalize()?;
    // Foundation removes /private for the system /var and /tmp aliases.
    // Compare the entire suffix, so a redirected project is still refused.
    let system_alias = cfg!(target_os = "macos")
        && (dir.starts_with("/var") || dir.starts_with("/tmp"))
        && resolved.strip_prefix("/private").ok() == dir.strip_prefix("/").ok();
    ensure!(
        dir.is_dir() && (resolved == dir || system_alias),
        "workspace changed"
    );
    Ok(resolved)
}

impl Run {
    pub fn launch(job: &Job, binary: &Path, tx: SyncSender<Message>) -> Result<Self> {
        let dir = approved_directory(&job.path()?)?;
        ensure!(binary.is_absolute(), "invalid workspace or executable");
        let line = serde_json::to_vec(&json!({"event":"user","message":{"content":job.prompt}}))?;
        ensure!(line.len() < 16384, "request too large");
        let mut cmd = Command::new(binary);
        cmd.current_dir(dir)
            .process_group(0)
            .env_clear()
            .env(
                "PATH",
                "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            )
            .args([
                "--input-format",
                "stream-json",
                "--output-format",
                "stream-json",
                "--sandbox",
                "--disable-slash-commands",
                "--print-timeout",
                "15m",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        for name in ["HOME", "USER", "TMPDIR", "LANG"] {
            if let Some(value) = std::env::var_os(name) {
                cmd.env(name, value);
            }
        }
        if let Some(id) = &job.resume {
            cmd.args(["--conversation", id]);
        }
        let mut run = Self {
            id: job.id.clone(),
            child: cmd.spawn()?,
            started: Instant::now(),
            result: None,
            eof: false,
        };
        let mut stdin = run.child.stdin.take().context("stdin")?;
        let mut reader = BufReader::new(run.child.stdout.take().context("stdout")?);
        let id = job.id.clone();
        let writer_tx = tx.clone();
        thread::spawn(move || {
            let mut input = line;
            input.push(b'\n');
            if stdin.write_all(&input).is_err() {
                let _ = writer_tx.send(Message::Broken(id));
            }
        });
        let id = job.id.clone();
        thread::spawn(move || loop {
            match read_line(&mut reader, 8 * 1024 * 1024) {
                Ok(Some(bytes)) if bytes.iter().all(u8::is_ascii_whitespace) => continue,
                Ok(Some(bytes)) => {
                    if tx.send(Message::Output(id.clone(), bytes)).is_err() {
                        break;
                    }
                }
                Ok(None) => {
                    let _ = tx.send(Message::Eof(id));
                    break;
                }
                Err(_) => {
                    let _ = tx.send(Message::Broken(id));
                    break;
                }
            }
        });
        Ok(run)
    }
    pub fn event(&mut self, bytes: &[u8]) -> Result<Option<String>> {
        let v: Value = serde_json::from_slice(bytes)?;
        let kind = v["event"].as_str().context("event")?;
        let session = match kind {
            "init" if v.get("conversation_id").is_some() => {
                v["conversation_id"].as_str().context("session")?
            }
            "result" => {
                let result = &v["result"];
                let id = result["conversation_id"].as_str().context("session")?;
                let text = result["response"].as_str().context("response")?.trim();
                ensure!(
                    self.result.is_none()
                        && result["status"] == "SUCCESS"
                        && !text.is_empty()
                        && text.len() <= 256000,
                    "bad result"
                );
                self.result = Some((id.into(), text.into()));
                id
            }
            _ => return Ok(None),
        };
        Uuid::parse_str(session)?;
        Ok(Some(session.into()))
    }
    pub fn finished(&mut self) -> Result<bool> {
        ensure!(
            self.started.elapsed() < Duration::from_secs(930),
            "deadline"
        );
        if self.eof {
            if let Some(status) = self.child.try_wait()? {
                ensure!(status.success() && self.result.is_some(), "incomplete");
                return Ok(true);
            }
        }
        Ok(false)
    }
}

#[test]
fn rejects_redirected_directory() -> Result<()> {
    let base = std::env::temp_dir().join(format!("worker-path-{}", std::process::id()));
    std::fs::create_dir(&base)?;
    let dir = base.canonicalize()?;
    assert_eq!(approved_directory(&dir)?, dir);
    #[cfg(target_os = "macos")]
    if let Ok(relative) = dir.strip_prefix("/private/var") {
        assert_eq!(approved_directory(&Path::new("/var").join(relative))?, dir);
    }
    let link = dir.join("redirect");
    std::os::unix::fs::symlink(&dir, &link)?;
    assert!(approved_directory(&link).is_err());
    std::fs::remove_file(link)?;
    std::fs::remove_dir(dir)?;
    Ok(())
}
