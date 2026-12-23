//! What the MCP server leaves to the Swift `wimm-cli`: drawing a picture or a PDF page, the
//! transcription model chosen in Settings, the document open in Studio, and the worker that
//! transcribes. It is always told which
//! library this server serves, so it never falls back to the user's own.

use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use serde::Deserialize;

use crate::marks;
use crate::store::{Store, BASE_DIR_ENV};

/// A page of a large PDF is drawn in seconds.
const LIMIT: Duration = Duration::from_secs(60);

pub struct Helper {
    cli: PathBuf,
    limit: Duration,
}

/// One picture as Swift hands it to an agent.
#[derive(Debug, Deserialize)]
pub struct Picture {
    /// What was drawn from which version of the file, as JSON.
    pub receipt: String,
    /// JPEG in Base64.
    pub data: String,
}

impl Helper {
    /// Only on the Mac.
    pub fn installed() -> Option<Helper> {
        #[cfg(target_os = "macos")]
        return crate::transcribe::swift_cli().map(Helper::at);
        #[cfg(not(target_os = "macos"))]
        None
    }

    pub fn at(cli: PathBuf) -> Helper {
        Helper { cli, limit: LIMIT }
    }

    /// The transcription model chosen in Settings.
    pub fn hear_model(&self, store: &Store) -> Result<String, String> {
        #[derive(Deserialize)]
        struct Chosen {
            model: String,
        }
        let mut command = self.command(store);
        command.arg("hear-model");
        self.ask::<Chosen>(command).map(|chosen| chosen.model)
    }

    /// The personal document as the Swift server finds it: the one open in Studio, else the usual one.
    pub fn document(&self, store: &Store) -> Result<Option<PathBuf>, String> {
        #[derive(Deserialize)]
        struct Found {
            path: Option<PathBuf>,
        }
        let mut command = self.command(store);
        command.arg("document");
        self.ask::<Found>(command).map(|found| found.path)
    }

    /// `crop` is x, y, width and height, from the bottom left corner, as parts of the page.
    pub fn picture(&self, store: &Store, file: &Path, page: i64, crop: Option<[f64; 4]>) -> Result<Picture, String> {
        let mut command = self.command(store);
        command.arg("picture").arg(format!("--page={page}"));
        if let Some(crop) = crop {
            command.arg(format!("--crop={}", crop.map(|number| number.to_string()).join(",")));
        }
        command.arg("--").arg(file);
        self.ask(command)
    }

    /// Starts `transcript drain-queue` through a shell that ends at once, so the worker outlives
    /// this server and the agent's session. A second worker sees the lock of the first and ends.
    pub fn start_worker(&self, store: &Store) -> io::Result<()> {
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", r#"nohup "$0" transcript drain-queue </dev/null >>"$1" 2>&1 &"#])
            .arg(&self.cli)
            .arg(marks::directory(store).join("retranscription-worker.log"))
            .env(BASE_DIR_ENV, store.base_dir())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // Not in the agent's group, which a terminal stops as a whole.
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let ended = command.status()?;
        if ended.success() { Ok(()) } else { Err(io::Error::other(ended.to_string())) }
    }

    fn command(&self, store: &Store) -> Command {
        let mut command = Command::new(&self.cli);
        command.arg("mcp-helper").env(BASE_DIR_ENV, store.base_dir());
        command
    }

    /// The last line of stdout is the answer: what comes before it is a log.
    fn ask<T: for<'a> Deserialize<'a>>(&self, mut command: Command) -> Result<T, String> {
        let failed = |reason: String| format!("The Swift wimm-cli did not answer: {reason}");
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| failed(error.to_string()))?;
        let answer = collect(child.stdout.take().expect("stdout is piped"));
        let errors = collect(child.stderr.take().expect("stderr is piped"));
        let Ok(answer) = answer.recv_timeout(self.limit) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(failed(format!("it took longer than {} seconds", self.limit.as_secs())));
        };
        let ended = child.wait().map_err(|error| failed(error.to_string()))?;
        if !ended.success() {
            // The program has ended, so only one that it left behind can still hold the pipe.
            let said = errors.recv_timeout(Duration::from_secs(1)).unwrap_or_default();
            let said = String::from_utf8_lossy(&said).into_owned();
            let line = said.lines().map(str::trim).find(|line| !line.is_empty());
            return Err(failed(line.map_or(ended.to_string(), |line| line.trim_start_matches("Error: ").to_string())));
        }
        let last = answer.split(|byte| *byte == b'\n').rfind(|line| !line.trim_ascii().is_empty()).unwrap_or_default();
        serde_json::from_slice(last).map_err(|_| failed("its answer is not the expected one".into()))
    }
}

/// Reads to the end on its own thread, so that a full pipe never stops the program.
fn collect(mut pipe: impl Read + Send + 'static) -> mpsc::Receiver<Vec<u8>> {
    let (send, receive) = mpsc::channel();
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = pipe.read_to_end(&mut bytes);
        let _ = send.send(bytes);
    });
    receive
}

/// Shell scripts in place of `wimm-cli`.
#[cfg(all(test, unix))]
pub(crate) mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::time::Instant;

    pub(crate) fn script(dir: &Path, body: &str) -> Helper {
        let cli = dir.join("wimm-cli");
        fs::write(&cli, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
        Helper::at(cli)
    }

    #[test]
    fn the_answer_is_the_last_line_and_comes_from_this_library() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let helper = script(dir.path(), r#"echo "a log line"; echo "{\"model\":\"$1 $2 $WIMM_BASE_DIR\"}"; echo"#);
        let expected = format!("mcp-helper hear-model {}", store.base_dir().display());
        assert_eq!(helper.hear_model(&store).unwrap(), expected);

        let helper = script(dir.path(), r#"printf '{"receipt":"%s","data":"x"}' "$*""#);
        let picture = helper.picture(&store, Path::new("-a b.png"), 2, Some([0.0, 0.25, 1.0, 0.5])).unwrap();
        assert_eq!(picture.receipt, "mcp-helper picture --page=2 --crop=0,0.25,1,0.5 -- -a b.png");

        let helper = script(dir.path(), r#"echo "{\"path\":\"/$2.md\"}""#);
        assert_eq!(helper.document(&store).unwrap(), Some(PathBuf::from("/document.md")));
        assert_eq!(script(dir.path(), "echo '{}'").document(&store).unwrap(), None);
    }

    #[test]
    fn a_helper_that_fails_or_hangs_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        for (body, reason) in [
            ("echo >&2; echo 'Error: Unexpected argument' >&2; echo '{\"model\":\"m\"}'; exit 64", ": Unexpected argument"),
            ("exit 3", "exit status: 3"),
            ("echo hello", "not the expected one"),
            ("true", "not the expected one"),
        ] {
            let error = script(dir.path(), body).hear_model(&store).unwrap_err();
            assert!(error.starts_with("The Swift wimm-cli did not answer") && error.contains(reason), "{body}: {error}");
        }
        assert!(Helper::at(dir.path().join("missing")).hear_model(&store).is_err());

        let mut helper = script(dir.path(), "exec sleep 20");
        helper.limit = Duration::from_millis(300);
        let start = Instant::now();
        assert!(helper.hear_model(&store).unwrap_err().contains("longer than"));
        assert!(start.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn the_worker_runs_on_its_own_with_this_library() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("Die Bücher'\"");
        fs::create_dir_all(folder.join("AgentState")).unwrap();
        let helper = script(dir.path(), r#"sleep 1; echo "$* $WIMM_BASE_DIR""#);
        let start = Instant::now();
        let store = Store::at(&folder);
        helper.start_worker(&store).unwrap();
        assert!(start.elapsed() < Duration::from_millis(900), "the server does not wait for it");
        let log = folder.join("AgentState/retranscription-worker.log");
        let expected = format!("transcript drain-queue {}\n", store.base_dir().display());
        while fs::read_to_string(&log).unwrap_or_default() != expected {
            assert!(start.elapsed() < Duration::from_secs(20), "{:?}", fs::read_to_string(&log));
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}
