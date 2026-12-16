//! Recording off the UI thread. Opening a microphone can take a second or two
//! (a Bluetooth headset switches profile), and the audio stream must stay on
//! the thread that opened it, so one worker thread owns the recorder and the
//! HUD only sends commands and reads snapshots.
//!
//! The same thread keeps one live-text helper warm (its model takes ten seconds
//! or more to load), so text appears from the first words of a note, and asks for
//! a Parakeet run over every finished recording.

use std::path::PathBuf;
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use wimm_core::{transcribe, FinishedRecording, LiveMode, LiveTranscriber, RecordFormat, Recorder, Recording, Store};

#[derive(Debug, Clone, PartialEq)]
pub enum Phase {
    Idle,
    Starting,
    Recording { device: String, path: PathBuf },
    Saving,
}

#[derive(Debug, Clone)]
pub struct Snapshot {
    pub phase: Phase,
    pub elapsed: Duration,
    /// 0…1 on the meter scale.
    pub level: f32,
    /// How the latest recording ended.
    pub last: Option<Result<FinishedRecording, String>>,
    /// Counts finished recordings (saved or failed), so the UI reacts once to each.
    pub finished: u64,
    /// What Parakeet heard so far in the running recording; `None` without live text.
    pub live_text: Option<String>,
    /// Parakeet file runs in flight.
    pub transcribing: u32,
    /// Counts finished file runs, so the UI rereads the library after each.
    pub transcribed: u64,
}

enum Command {
    Start { device: Option<String>, format: RecordFormat },
    Stop,
    Quit,
}

pub struct Capture {
    commands: Sender<Command>,
    state: Arc<Mutex<Snapshot>>,
    worker: Option<JoinHandle<()>>,
}

impl Capture {
    pub fn new(store: Store) -> Capture {
        let state = Arc::new(Mutex::new(Snapshot {
            phase: Phase::Idle,
            elapsed: Duration::ZERO,
            level: 0.0,
            last: None,
            finished: 0,
            live_text: None,
            transcribing: 0,
            transcribed: 0,
        }));
        let (commands, receiver) = mpsc::channel();
        let worker_state = state.clone();
        let worker = std::thread::Builder::new()
            .name("wimm-hud-capture".into())
            .spawn(move || run(store, receiver, worker_state))
            .expect("starting the capture thread");
        Capture { commands, state, worker: Some(worker) }
    }

    pub fn snapshot(&self) -> Snapshot {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).clone()
    }

    pub fn start(&self, device: Option<String>, format: RecordFormat) {
        let _ = self.commands.send(Command::Start { device, format });
    }

    pub fn stop(&self) {
        let _ = self.commands.send(Command::Stop);
    }

    /// Saves a recording in progress and ends the worker. Blocks until the file
    /// is closed, so quitting never loses the tail of a note.
    pub fn shutdown(&mut self) {
        let _ = self.commands.send(Command::Quit);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn run(store: Store, commands: mpsc::Receiver<Command>, state: Arc<Mutex<Snapshot>>) {
    let set = |change: &dyn Fn(&mut Snapshot)| {
        change(&mut state.lock().unwrap_or_else(|poisoned| poisoned.into_inner()));
    };
    let finish = |recording: Recording| {
        set(&|s| s.phase = Phase::Saving);
        let outcome = recording.stop().map_err(|error| format!("{error:#}"));
        set(&|s| {
            s.phase = Phase::Idle;
            s.level = 0.0;
            s.live_text = None;
            s.last = Some(outcome.clone());
            s.finished += 1;
        });
        if let Ok(done) = &outcome {
            if !done.silent {
                file_run(store.clone(), done.path.clone(), state.clone());
            }
        }
    };
    // Loads the model for the next note. `None` when live text is off.
    let warm_up = || {
        transcribe::live_wanted()
            .then(|| LiveTranscriber::start().map_err(|error| eprintln!("[wimm-hud] no live text: {error:#}")).ok())
            .flatten()
    };

    let mut warm = warm_up();
    let mut recording: Option<Recording> = None;
    loop {
        match commands.recv_timeout(Duration::from_millis(40)) {
            Ok(Command::Start { device, format }) => {
                if recording.is_some() {
                    continue;
                }
                set(&|s| {
                    s.phase = Phase::Starting;
                    s.elapsed = Duration::ZERO;
                    s.level = 0.0;
                });
                let live = match warm.take() {
                    Some(helper) => LiveMode::Warm(helper),
                    None if transcribe::live_wanted() => LiveMode::On,
                    None => LiveMode::Off,
                };
                match Recorder::start_with_format(&store, device.as_deref(), live, format) {
                    Ok(started) => {
                        let phase = Phase::Recording {
                            device: started.device_name().to_string(),
                            path: started.path().to_path_buf(),
                        };
                        set(&|s| s.phase = phase.clone());
                        recording = Some(started);
                    }
                    Err(error) => {
                        // The failed start used up the warm helper.
                        warm = warm_up();
                        let message = format!("{error:#}");
                        set(&|s| {
                            s.phase = Phase::Idle;
                            s.last = Some(Err(message.clone()));
                            s.finished += 1;
                        });
                    }
                }
            }
            Ok(Command::Stop) => {
                if let Some(recording) = recording.take() {
                    finish(recording);
                    warm = warm_up();
                }
            }
            Ok(Command::Quit) | Err(RecvTimeoutError::Disconnected) => {
                if let Some(recording) = recording.take() {
                    finish(recording);
                }
                return;
            }
            Err(RecvTimeoutError::Timeout) => {}
        }

        if let Some(active) = &recording {
            // An unplugged microphone ends the note instead of recording nothing.
            if active.stream_error().is_some() {
                if let Some(recording) = recording.take() {
                    finish(recording);
                    warm = warm_up();
                }
                continue;
            }
            let (elapsed, level, live_text) = (active.elapsed(), active.level(), active.live_text());
            set(&|s| {
                s.elapsed = elapsed;
                s.level = level;
                if s.live_text != live_text {
                    s.live_text = live_text.clone();
                }
            });
        }
    }
}

/// Parakeet over the finished file, in a process of its own: the next note can
/// start meanwhile, and a HUD closed right after a note does not take the run
/// with it. The Swift CLI writes the run into the sidecar; the HUD rereads the
/// library when `transcribed` moves.
fn file_run(store: Store, path: PathBuf, state: Arc<Mutex<Snapshot>>) {
    if transcribe::swift_cli().is_none() {
        return;
    }
    let mut child = match transcribe::spawn_parakeet_file_run(&store, &path) {
        Ok(child) => child,
        Err(error) => return eprintln!("[wimm-hud] {error:#}"),
    };
    let set = move |change: &dyn Fn(&mut Snapshot)| {
        change(&mut state.lock().unwrap_or_else(|poisoned| poisoned.into_inner()));
    };
    set(&|s| s.transcribing += 1);
    let watcher = {
        let set = set.clone();
        move || {
            if !child.wait().is_ok_and(|status| status.success()) {
                eprintln!("[wimm-hud] the Parakeet run failed for {}", path.display());
            }
            set(&|s| {
                s.transcribing -= 1;
                s.transcribed += 1;
            });
        }
    };
    if std::thread::Builder::new().name("wimm-hud-parakeet".into()).spawn(watcher).is_err() {
        set(&|s| s.transcribing -= 1);
    }
}
