//! Transcription through the Swift `wimm-cli`, which owns the Parakeet models.
//!
//! Two texts, named as the Swift apps name them:
//! - *live*: what Parakeet heard while recording. The recorder pipes its audio to
//!   `wimm-cli live` and stores the result under `transcription.localTranscript`.
//! - *local*: a Parakeet file run over the finished original
//!   (`wimm-cli transcript retranscribe … --model parakeet:ultra --apply`); the
//!   Swift side writes that run into the sidecar itself.
//!
//! Both stay on this Mac. Without the Swift CLI a recording is simply a note
//! with no text yet.

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use serde_json::{json, Map, Value};

use crate::sidecar;
use crate::store::{sidecar_path, Store, BASE_DIR_ENV};

/// Names the Swift CLI binary; otherwise `wimm-cli` on `PATH`, then `~/.local/bin/wimm-cli`.
pub const SWIFT_CLI_ENV: &str = "WIMM_SWIFT_CLI";
/// `WIMM_LIVE=0` records without live text.
pub const LIVE_ENV: &str = "WIMM_LIVE";
/// The on-device hear model. The prefix matters to the Swift router: anything
/// that is not `parakeet:` goes to the cloud.
pub const PARAKEET_MODEL: &str = "parakeet:ultra";

/// The Swift `wimm-cli`, if one is installed.
pub fn swift_cli() -> Option<PathBuf> {
    if let Some(raw) = std::env::var_os(SWIFT_CLI_ENV) {
        let path = PathBuf::from(raw);
        return path.is_file().then_some(path);
    }
    let on_path = std::env::var_os("PATH")
        .into_iter()
        .flat_map(|paths| std::env::split_paths(&paths).collect::<Vec<_>>())
        .map(|dir| dir.join("wimm-cli"));
    let home = std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/bin/wimm-cli"));
    on_path.chain(home).find(|candidate| candidate.is_file())
}

/// Whether a new recording should carry live text: not switched off, and the
/// Swift CLI is there to produce it.
pub fn live_wanted() -> bool {
    std::env::var(LIVE_ENV).map_or(true, |value| !matches!(value.trim(), "0" | "false" | "off" | "no"))
        && swift_cli().is_some()
}

// MARK: - Live text

#[derive(Default)]
struct LiveState {
    /// The whole live text so far.
    text: String,
    ready: bool,
    /// Set once: the final text, or why there is none.
    outcome: Option<Result<String, String>>,
}

struct LiveShared {
    state: Mutex<LiveState>,
    changed: Condvar,
}

impl LiveShared {
    fn lock(&self) -> std::sync::MutexGuard<'_, LiveState> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn settle(&self, outcome: Result<String, String>) {
        let mut state = self.lock();
        if state.outcome.is_none() {
            if let Ok(text) = &outcome {
                state.text = text.clone();
            }
            state.outcome = Some(outcome);
        }
        self.changed.notify_all();
    }
}

/// One `wimm-cli live` process: mono audio in, the growing text out. It serves
/// one recording.
///
/// Loading the model takes the helper ten seconds or more. Audio that arrives
/// meanwhile is not lost, the text just starts late; a caller that records often
/// starts the helper ahead of time and hands it to the recorder warm.
pub struct LiveTranscriber {
    child: Child,
    audio: Option<Sender<Vec<f32>>>,
    feeder: Option<JoinHandle<()>>,
    reader: Option<JoinHandle<()>>,
    shared: Arc<LiveShared>,
}

impl LiveTranscriber {
    /// Starts the helper; it loads the model and waits for `begin`.
    pub fn start() -> Result<LiveTranscriber> {
        let cli = swift_cli().ok_or_else(|| anyhow!("the Swift wimm-cli is not installed (set {SWIFT_CLI_ENV})"))?;
        LiveTranscriber::start_with(&cli)
    }

    pub fn start_with(cli: &Path) -> Result<LiveTranscriber> {
        let mut child = Command::new(cli)
            .arg("live")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("starting {}", cli.display()))?;
        let mut stdin = child.stdin.take().expect("stdin is piped");
        let stdout = child.stdout.take().expect("stdout is piped");
        let shared = Arc::new(LiveShared { state: Mutex::new(LiveState::default()), changed: Condvar::new() });

        let (audio, receiver) = mpsc::channel::<Vec<f32>>();
        let feeder = std::thread::Builder::new()
            .name("wimm-live-feed".into())
            .spawn(move || {
                let mut bytes = Vec::new();
                // Ends when every sender is gone; dropping `stdin` then tells the
                // helper the recording is over. A helper that died just drains.
                let mut alive = true;
                for samples in receiver {
                    if !alive {
                        continue;
                    }
                    bytes.clear();
                    bytes.extend(samples.iter().flat_map(|sample| sample.to_le_bytes()));
                    alive = stdin.write_all(&bytes).is_ok();
                }
            })
            .context("starting the live feed thread")?;

        let reader_shared = shared.clone();
        let reader = std::thread::Builder::new()
            .name("wimm-live-read".into())
            .spawn(move || {
                for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                    // Anything that is not one of the helper's JSON lines is a log line.
                    let Ok(Value::Object(message)) = serde_json::from_str::<Value>(&line) else { continue };
                    if let Some(text) = message.get("final").and_then(Value::as_str) {
                        reader_shared.settle(Ok(text.trim().to_string()));
                    } else if let Some(error) = message.get("error").and_then(Value::as_str) {
                        reader_shared.settle(Err(error.to_string()));
                    } else if let Some(text) = message.get("text").and_then(Value::as_str) {
                        reader_shared.lock().text = text.trim().to_string();
                    } else if message.get("ready").is_some() {
                        reader_shared.lock().ready = true;
                    }
                }
                // An older wimm-cli has no `live` and exits at once with its usage.
                reader_shared.settle(Err("the Swift wimm-cli ended without a live text (too old?)".to_string()));
            })
            .context("starting the live reader thread")?;

        Ok(LiveTranscriber { child, audio: Some(audio), feeder: Some(feeder), reader: Some(reader), shared })
    }

    /// Announces mono audio at `sample_rate` and returns the handle to send it
    /// through. Call once, before any audio.
    pub fn begin(&self, sample_rate: u32) -> Sender<Vec<f32>> {
        let audio = self.audio.clone().expect("the live transcriber is running");
        // The stream opens with its sample rate, as one float.
        let _ = audio.send(vec![sample_rate as f32]);
        audio
    }

    /// The live text so far.
    pub fn text(&self) -> String {
        self.shared.lock().text.clone()
    }

    /// Whether the model is loaded.
    pub fn is_ready(&self) -> bool {
        self.shared.lock().ready
    }

    /// Why live text stopped, once it did.
    pub fn failure(&self) -> Option<String> {
        self.shared.lock().outcome.as_ref().and_then(|outcome| outcome.clone().err())
    }

    /// Ends the audio and waits for the final text. The handle `begin` returned
    /// must be dropped first, or the helper keeps waiting for more. After `timeout` the
    /// helper is killed and whatever text had arrived is returned.
    pub fn finish(mut self, timeout: Duration) -> Result<String> {
        self.audio = None;
        let deadline = Instant::now() + timeout;
        let mut state = self.shared.lock();
        while state.outcome.is_none() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            state = self.shared.changed.wait_timeout(state, left).unwrap_or_else(|p| p.into_inner()).0;
        }
        let outcome = state.outcome.clone();
        let partial = state.text.clone();
        drop(state);
        match outcome {
            Some(Ok(text)) => Ok(text),
            Some(Err(error)) if partial.is_empty() => bail!("{error}"),
            // The helper is slow or broke mid-way: keep what was heard.
            Some(Err(_)) | None => Ok(partial),
        }
    }
}

impl Drop for LiveTranscriber {
    fn drop(&mut self) {
        self.audio = None;
        if self.shared.lock().outcome.is_none() {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
        for thread in [self.feeder.take(), self.reader.take()].into_iter().flatten() {
            let _ = thread.join();
        }
    }
}

/// Stores the text heard while recording, the way the Swift `FileStore.storeLiveText`
/// does: always as `localTranscript`, and as the transcript too until a file run
/// (`provider`) has written one. Empty text stores nothing. Returns whether the
/// sidecar was written.
pub fn store_live_text(recording: &Path, text: &str) -> Result<bool> {
    let text = text.trim();
    if text.is_empty() {
        return Ok(false);
    }
    sidecar::mutate(&sidecar_path(recording), |meta| {
        let mut transcription = match meta.get("transcription") {
            Some(Value::Object(existing)) => existing.clone(),
            // Old iPhone builds stored the live text as a plain string.
            Some(Value::String(old)) if !old.trim().is_empty() => {
                let old = old.trim();
                let mut map = Map::new();
                map.insert("transcript".into(), json!(old));
                map.insert("localTranscript".into(), json!(old));
                map.insert("speechStatus".into(), json!("speech"));
                map
            }
            _ => Map::new(),
        };
        transcription.insert("localTranscript".into(), json!(text));
        if !transcription.contains_key("provider") {
            transcription.insert("transcript".into(), json!(text));
            transcription.insert("speechStatus".into(), json!("speech"));
        }
        meta.insert("transcription".into(), Value::Object(transcription));
        true
    })
}

// MARK: - File run

/// Runs Parakeet over a finished recording of `store` and returns the Swift
/// CLI's one-line summary. The run is written into the sidecar by the Swift side
/// (`provider: parakeet`), which keeps the live text beside it. No cloud call:
/// the note analysis is off.
pub fn parakeet_file_run(store: &Store, recording: &Path) -> Result<String> {
    let (mut command, name) = file_run_command(store, recording)?;
    let output = command.output().with_context(|| format!("starting {:?}", command.get_program()))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let last_line = |text: &str| text.lines().rev().map(str::trim).find(|line| !line.is_empty()).map(str::to_string);
    if !output.status.success() {
        let reason = last_line(&stdout)
            .or_else(|| last_line(&String::from_utf8_lossy(&output.stderr)))
            .unwrap_or_else(|| output.status.to_string());
        bail!("Parakeet run failed for {name}: {reason}");
    }
    Ok(last_line(&stdout).unwrap_or_default())
}

/// Starts the same run without waiting and without reading its output, so it
/// finishes even when this process quits first (a HUD closed right after a
/// note). `wait` on the child tells whether it succeeded.
pub fn spawn_parakeet_file_run(store: &Store, recording: &Path) -> Result<Child> {
    let (mut command, _) = file_run_command(store, recording)?;
    // No pipes: one whose reader is gone would kill the run at its first line.
    command
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .with_context(|| format!("starting {:?}", command.get_program()))
}

fn file_run_command(store: &Store, recording: &Path) -> Result<(Command, String)> {
    let cli = swift_cli().ok_or_else(|| anyhow!("the Swift wimm-cli is not installed (set {SWIFT_CLI_ENV})"))?;
    let name = recording
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .ok_or_else(|| anyhow!("not a recording: {}", recording.display()))?;
    let mut command = Command::new(cli);
    command
        .args(["transcript", "retranscribe", &name, "--model", PARAKEET_MODEL, "--no-analyze", "--apply"])
        .env(BASE_DIR_ENV, store.base_dir())
        .stdin(Stdio::null());
    Ok((command, name))
}

// The helper is faked with a shell script.
#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    fn sidecar_of(recording: &Path) -> Map<String, Value> {
        sidecar::read(&sidecar_path(recording)).unwrap()
    }

    #[test]
    fn live_text_is_the_transcript_until_a_file_run() {
        let dir = tempfile::tempdir().unwrap();
        let recording = dir.path().join("Wimm_2026-11-29_10-00-00_AAAAAAAA.aac");
        fs::write(sidecar_path(&recording), r#"{"recordingId":"X"}"#).unwrap();

        assert!(!store_live_text(&recording, "  \n").unwrap());
        assert!(store_live_text(&recording, " купить молоко ").unwrap());
        let meta = sidecar_of(&recording);
        assert_eq!(meta["recordingId"], "X");
        assert_eq!(meta["transcription"]["localTranscript"], "купить молоко");
        assert_eq!(meta["transcription"]["transcript"], "купить молоко");
        assert_eq!(meta["transcription"]["speechStatus"], "speech");
    }

    #[test]
    fn live_text_never_replaces_a_file_run() {
        let dir = tempfile::tempdir().unwrap();
        let recording = dir.path().join("b.aac");
        fs::write(
            sidecar_path(&recording),
            r#"{"transcription":{"transcript":"Купить молоко.","provider":"parakeet","speechStatus":"speech"}}"#,
        )
        .unwrap();
        store_live_text(&recording, "купить молоко").unwrap();
        let meta = sidecar_of(&recording);
        assert_eq!(meta["transcription"]["transcript"], "Купить молоко.");
        assert_eq!(meta["transcription"]["localTranscript"], "купить молоко");
        assert_eq!(meta["transcription"]["provider"], "parakeet");
    }

    #[test]
    fn a_plain_string_transcription_becomes_a_dictionary() {
        let dir = tempfile::tempdir().unwrap();
        let recording = dir.path().join("c.aac");
        fs::write(sidecar_path(&recording), r#"{"transcription":"старый текст"}"#).unwrap();
        store_live_text(&recording, "новый текст").unwrap();
        let meta = sidecar_of(&recording);
        assert_eq!(meta["transcription"]["localTranscript"], "новый текст");
        assert_eq!(meta["transcription"]["transcript"], "новый текст");
    }

    /// A stand-in for `wimm-cli live`: a shell script speaking the same protocol.
    fn fake_cli(dir: &Path, body: &str) -> PathBuf {
        let path = dir.join("wimm-cli");
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    #[test]
    fn live_helper_protocol() {
        let dir = tempfile::tempdir().unwrap();
        // Log noise, then the protocol; the final line comes only after stdin closed.
        let cli = fake_cli(
            dir.path(),
            r#"echo "[Parakeet] loading"
echo '{"ready":true}'
echo '{"text":"раз два"}'
bytes=$(wc -c | tr -d ' ')
echo "{\"final\":\"раз два три $bytes\"}""#,
        );
        let live = LiveTranscriber::start_with(&cli).unwrap();
        let sender = live.begin(48_000);
        sender.send(vec![0.0; 100]).unwrap();
        sender.send(vec![0.5; 28]).unwrap();
        drop(sender);
        // The sample rate and 128 samples, 4 bytes each, reached the helper.
        assert_eq!(live.finish(Duration::from_secs(10)).unwrap(), "раз два три 516");
    }

    #[test]
    fn a_helper_without_live_is_an_error_not_a_hang() {
        let dir = tempfile::tempdir().unwrap();
        let cli = fake_cli(dir.path(), "echo 'Error: Unexpected argument' >&2; exit 64");
        let live = LiveTranscriber::start_with(&cli).unwrap();
        let _ = live.begin(16_000).send(vec![0.0; 16]);
        assert!(live.finish(Duration::from_secs(10)).is_err());
    }

    #[test]
    fn a_stuck_helper_is_cut_off_with_the_text_it_gave() {
        let dir = tempfile::tempdir().unwrap();
        let cli = fake_cli(dir.path(), r#"echo '{"text":"начало"}'; cat > /dev/null; exec sleep 30"#);
        let live = LiveTranscriber::start_with(&cli).unwrap();
        drop(live.begin(16_000));
        let started = Instant::now();
        // Give the reader a moment to see the partial text.
        while live.text().is_empty() && started.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(live.finish(Duration::from_millis(300)).unwrap(), "начало");
        assert!(started.elapsed() < Duration::from_secs(10));
    }
}
