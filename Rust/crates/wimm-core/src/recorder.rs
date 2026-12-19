//! One recording: microphone → AAC/ADTS or Ogg Opus in the library, with the
//! sidecar the Swift apps expect (`recordingId`/`createdAt` before capture, then
//! `origin`, `audioInput` and `duration`). The result is an ordinary library note.
//! With live text on, the same audio also goes to Parakeet (`transcribe`) and
//! what it heard is stored when the recording stops.

use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")]
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat, SizedSample};
use serde_json::json;

#[cfg(target_os = "macos")]
use crate::audio::AacWriter;
use crate::audio::{self, OpusWriter, AAC_FILE_EXTENSION, OPUS_FILE_EXTENSION};
use crate::identity::RecordingIdentity;
use crate::library::stable_id;
use crate::outbox;
use crate::sidecar::{self, Sidecar};
use crate::store::{sidecar_path, Store};
use crate::transcribe::{self, LiveTranscriber};

/// How long `stop` waits for the final live text once the model is loaded…
const LIVE_FINISH_PATIENCE: Duration = Duration::from_secs(20);
/// …and when it is still loading (a first load after an update takes over a minute).
const LIVE_LOAD_PATIENCE: Duration = Duration::from_secs(120);

/// Whether a recording carries live text.
pub enum LiveMode {
    Off,
    /// Start a helper now; text begins once its model is loaded.
    On,
    /// A helper started ahead of time (`LiveTranscriber::start`).
    Warm(LiveTranscriber),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputDevice {
    pub name: String,
    /// CoreAudio device UID.
    pub uid: String,
    /// `builtIn`, `bluetooth`, `usb` or `other`.
    pub transport: String,
    pub is_default: bool,
}

/// Every device that can record, the system default marked.
pub fn input_devices() -> Result<Vec<InputDevice>> {
    let host = cpal::default_host();
    let default_uid = host.default_input_device().and_then(|d| d.id().ok()).map(|id| id.id().to_string());
    let mut devices = Vec::new();
    for device in host.input_devices().context("listing input devices")? {
        let Ok(description) = device.description() else { continue };
        let uid = device.id().map(|id| id.id().to_string()).unwrap_or_default();
        devices.push(InputDevice {
            name: description.name().to_string(),
            transport: audio::transport_of_device(&uid).to_string(),
            is_default: default_uid.as_deref() == Some(uid.as_str()),
            uid,
        });
    }
    Ok(devices)
}

/// What the capture callback and the writer thread share with the owner.
struct Shared {
    /// RMS of the latest buffer, as `f32` bits.
    rms: AtomicU32,
    /// Loudest sample since the start, as `f32` bits.
    peak: AtomicU32,
    frames_captured: AtomicU64,
    stopping: AtomicBool,
    stream_error: Mutex<Option<String>>,
}

/// Audio format written by the recorder. AAC/ADTS stays the default on the Mac;
/// Windows writes Opus only (AAC is AudioToolbox's).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecordFormat {
    Aac,
    Opus,
}

impl Default for RecordFormat {
    fn default() -> Self {
        if cfg!(target_os = "macos") {
            RecordFormat::Aac
        } else {
            RecordFormat::Opus
        }
    }
}

impl RecordFormat {
    pub fn name(self) -> &'static str {
        match self {
            RecordFormat::Aac => "aac",
            RecordFormat::Opus => "opus",
        }
    }

    pub fn extension(self) -> &'static str {
        match self {
            RecordFormat::Aac => AAC_FILE_EXTENSION,
            RecordFormat::Opus => OPUS_FILE_EXTENSION,
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "aac" => Some(RecordFormat::Aac),
            "opus" => Some(RecordFormat::Opus),
            _ => None,
        }
    }

    pub fn from_env() -> Self {
        std::env::var("WIMM_RECORD_FORMAT")
            .ok()
            .and_then(|v| Self::parse(&v))
            .unwrap_or_default()
    }
}

enum Writer {
    #[cfg(target_os = "macos")]
    Aac(AacWriter),
    Opus(OpusWriter),
}

impl Writer {
    #[cfg(target_os = "macos")]
    fn create(path: &Path, format: RecordFormat, sample_rate: u32, channels: usize) -> Result<Writer> {
        match format {
            RecordFormat::Aac => AacWriter::create(path, f64::from(sample_rate), channels as u32).map(Writer::Aac),
            RecordFormat::Opus => OpusWriter::create(path, f64::from(sample_rate), 1).map(Writer::Opus),
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn create(path: &Path, _format: RecordFormat, sample_rate: u32, _channels: usize) -> Result<Writer> {
        OpusWriter::create(path, f64::from(sample_rate), 1).map(Writer::Opus)
    }

    fn frames_written(&self) -> u64 {
        match self {
            #[cfg(target_os = "macos")]
            Writer::Aac(w) => w.frames_written(),
            Writer::Opus(w) => w.frames_written(),
        }
    }

    fn finish(self) -> Result<u64> {
        match self {
            #[cfg(target_os = "macos")]
            Writer::Aac(w) => w.finish(),
            Writer::Opus(w) => w.finish(),
        }
    }
}

pub struct Recorder;

impl Recorder {
    /// Starts recording from the named input (exact name, else a case-insensitive
    /// part of it), or from the system default. Live text is on when the Swift
    /// CLI is installed and `WIMM_LIVE` does not switch it off.
    pub fn start(store: &Store, device_name: Option<&str>) -> Result<Recording> {
        let live = if transcribe::live_wanted() { LiveMode::On } else { LiveMode::Off };
        Recorder::start_with_format(store, device_name, live, RecordFormat::from_env())
    }

    /// As `start`, with the live text chosen by the caller. Live text never
    /// stops a recording: when its helper cannot start, the note is recorded without.
    pub fn start_with(store: &Store, device_name: Option<&str>, live: LiveMode) -> Result<Recording> {
        Recorder::start_with_format(store, device_name, live, RecordFormat::from_env())
    }

    /// As `start_with`, with an explicit audio output format.
    pub fn start_with_format(
        store: &Store,
        device_name: Option<&str>,
        live: LiveMode,
        format: RecordFormat,
    ) -> Result<Recording> {
        if format == RecordFormat::Aac && !cfg!(target_os = "macos") {
            bail!("AAC is written on the Mac only; record Opus here");
        }
        // In a mirror the note is queued beside the Outbox messages: only the Mac publishes.
        let queue = outbox::audio_queue(store)?;
        if queue.is_some() {
            // A recording a crash left unannounced is sent with the next one.
            if let Err(error) = outbox::recover_audio(store) {
                eprintln!("[wimm] could not check the Outbox for unsent recordings: {error:#}");
            }
        }
        let directory = match &queue {
            Some(queue) => {
                std::fs::create_dir_all(queue).context("creating the Outbox")?;
                queue.clone()
            }
            None => {
                store.ensure_dirs().context("creating the library directories")?;
                store.recordings_dir()
            }
        };
        let host = cpal::default_host();
        let device = pick_device(&host, device_name)?;
        let name = device.description().map(|d| d.name().to_string()).unwrap_or_else(|_| "input".into());
        let uid = device.id().map(|id| id.id().to_string()).unwrap_or_default();
        let config = device
            .default_input_config()
            .with_context(|| format!("«{name}» has no usable input format"))?;
        let sample_format = config.sample_format();
        let sample_rate = config.sample_rate();
        let input_channels = config.channels() as usize;
        if input_channels == 0 || sample_rate == 0 {
            bail!("«{name}» reports no input channels");
        }
        let channels = input_channels.min(2);

        let identity = RecordingIdentity::new();
        let path = identity.new_file_path(&directory, format.extension());
        // The identity is on disk before any audio is.
        identity.persist(&path)?;
        let discard = |path: &Path| {
            audio::remove_if_empty(path);
            if !path.exists() {
                let _ = std::fs::remove_file(sidecar_path(path));
            }
        };

        let writer = match Writer::create(&path, format, sample_rate, channels) {
            Ok(writer) => writer,
            Err(error) => {
                discard(&path);
                return Err(error);
            }
        };

        let shared = Arc::new(Shared {
            rms: AtomicU32::new(0),
            peak: AtomicU32::new(0),
            frames_captured: AtomicU64::new(0),
            stopping: AtomicBool::new(false),
            stream_error: Mutex::new(None),
        });
        let live = match live {
            LiveMode::Off => None,
            LiveMode::Warm(helper) if helper.failure().is_none() => Some(helper),
            LiveMode::On | LiveMode::Warm(_) => LiveTranscriber::start()
                .map_err(|error| eprintln!("[wimm] recording without live text: {error:#}"))
                .ok(),
        };
        let live_audio = live.as_ref().map(|live| live.begin(sample_rate));

        let (sender, receiver) = mpsc::channel::<Vec<f32>>();
        let writer_shared = shared.clone();
        let writer_thread = std::thread::Builder::new()
            .name("wimm-audio-writer".into())
            .spawn(move || write_loop(writer, receiver, &writer_shared, live_audio, channels))
            .context("starting the writer thread")?;

        let stream = match build_stream(&device, config.into(), sample_format, input_channels, channels, sender, &shared)
            .and_then(|stream| {
                stream.play().map_err(|e| anyhow!("could not start «{name}»: {e}"))?;
                Ok(stream)
            }) {
            Ok(stream) => stream,
            Err(error) => {
                shared.stopping.store(true, Ordering::SeqCst);
                let _ = writer_thread.join();
                discard(&path);
                return Err(error);
            }
        };

        let mut stamp = Sidecar::new();
        stamp.insert("origin".into(), json!({ "platform": PLATFORM, "device": computer_name() }));
        stamp.insert(
            "audioInput".into(),
            json!({ "name": name, "transport": audio::transport_of_device(&uid) }),
        );
        if let Err(error) = sidecar::upsert(&sidecar_path(&path), stamp) {
            eprintln!("[wimm] could not stamp the recording's origin: {error:#}");
        }

        Ok(Recording {
            store: store.clone(),
            path,
            identity,
            queued: queue.is_some(),
            device_name: name,
            sample_rate,
            shared,
            stream: Some(stream),
            writer: Some(writer_thread),
            live,
        })
    }
}

fn pick_device(host: &cpal::Host, wanted: Option<&str>) -> Result<cpal::Device> {
    let Some(wanted) = wanted.map(str::trim).filter(|w| !w.is_empty()) else {
        return host.default_input_device().ok_or_else(|| anyhow!("no input device is available"));
    };
    let devices: Vec<(String, cpal::Device)> = host
        .input_devices()
        .context("listing input devices")?
        .filter_map(|device| Some((device.description().ok()?.name().to_string(), device)))
        .collect();
    if let Some(index) = devices.iter().position(|(name, _)| name == wanted) {
        return Ok(devices.into_iter().nth(index).unwrap().1);
    }
    let lower = wanted.to_lowercase();
    let partial: Vec<usize> = devices
        .iter()
        .enumerate()
        .filter(|(_, (name, _))| name.to_lowercase().contains(&lower))
        .map(|(index, _)| index)
        .collect();
    match partial.as_slice() {
        [index] => Ok(devices.into_iter().nth(*index).unwrap().1),
        [] => bail!(
            "no input device named «{wanted}» (available: {})",
            devices.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>().join(", ")
        ),
        many => bail!(
            "«{wanted}» matches several inputs: {}",
            many.iter().map(|i| devices[*i].0.as_str()).collect::<Vec<_>>().join(", ")
        ),
    }
}

fn build_stream(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    format: SampleFormat,
    input_channels: usize,
    channels: usize,
    sender: mpsc::Sender<Vec<f32>>,
    shared: &Arc<Shared>,
) -> Result<cpal::Stream> {
    fn build<T>(
        device: &cpal::Device,
        config: cpal::StreamConfig,
        input_channels: usize,
        channels: usize,
        sender: mpsc::Sender<Vec<f32>>,
        shared: &Arc<Shared>,
    ) -> Result<cpal::Stream>
    where
        T: SizedSample,
        f32: FromSample<T>,
    {
        let data_shared = shared.clone();
        let error_shared = shared.clone();
        device
            .build_input_stream(
                config,
                move |data: &[T], _: &cpal::InputCallbackInfo| {
                    capture(data, input_channels, channels, &sender, &data_shared)
                },
                move |error| {
                    let mut slot = error_shared.stream_error.lock().unwrap_or_else(|p| p.into_inner());
                    slot.get_or_insert_with(|| error.to_string());
                },
                None,
            )
            .map_err(|e| anyhow!("could not open the microphone: {e}"))
    }

    match format {
        SampleFormat::F32 => build::<f32>(device, config, input_channels, channels, sender, shared),
        SampleFormat::I16 => build::<i16>(device, config, input_channels, channels, sender, shared),
        SampleFormat::I32 => build::<i32>(device, config, input_channels, channels, sender, shared),
        SampleFormat::U16 => build::<u16>(device, config, input_channels, channels, sender, shared),
        SampleFormat::I8 => build::<i8>(device, config, input_channels, channels, sender, shared),
        other => bail!("the microphone delivers {other} samples, which are not supported"),
    }
}

/// The audio callback: keep the first `channels` channels as `f32`, measure the
/// level, hand the buffer to the writer thread.
fn capture<T>(data: &[T], input_channels: usize, channels: usize, sender: &mpsc::Sender<Vec<f32>>, shared: &Shared)
where
    T: SizedSample,
    f32: FromSample<T>,
{
    if shared.stopping.load(Ordering::Relaxed) || data.is_empty() {
        return;
    }
    let frames = data.len() / input_channels;
    let mut samples = Vec::with_capacity(frames * channels);
    let mut sum = 0.0f64;
    let mut peak = 0.0f32;
    for frame in data.chunks_exact(input_channels) {
        for sample in &frame[..channels] {
            let value = f32::from_sample(*sample);
            sum += f64::from(value) * f64::from(value);
            peak = peak.max(value.abs());
            samples.push(value);
        }
    }
    if samples.is_empty() {
        return;
    }
    let rms = (sum / samples.len() as f64).sqrt() as f32;
    shared.rms.store(rms.to_bits(), Ordering::Relaxed);
    if peak > f32::from_bits(shared.peak.load(Ordering::Relaxed)) {
        shared.peak.store(peak.to_bits(), Ordering::Relaxed);
    }
    shared.frames_captured.fetch_add(frames as u64, Ordering::Relaxed);
    let _ = sender.send(samples);
}

/// Frames that reached the file, and what went wrong on the way, if anything.
type Written = (u64, Option<anyhow::Error>);

/// Drains captured buffers into the file until the owner stops and the queue is
/// empty, then closes the file. The same audio, mixed to mono, goes to the live
/// transcriber; returning drops `live`, which is how it learns the audio ended.
fn write_loop(
    mut writer: Writer,
    receiver: mpsc::Receiver<Vec<f32>>,
    shared: &Shared,
    live: Option<mpsc::Sender<Vec<f32>>>,
    channels: usize,
) -> Written {
    let mut failure = None;
    loop {
        match receiver.recv_timeout(Duration::from_millis(50)) {
            Ok(samples) => match &mut writer {
                #[cfg(target_os = "macos")]
                Writer::Aac(w) => {
                    if failure.is_none() {
                        failure = w.write(&samples).err();
                    }
                    if let Some(live) = &live {
                        let _ = live.send(mono(samples, channels));
                    }
                }
                Writer::Opus(w) => {
                    let mono_samples = mono(samples, channels);
                    if failure.is_none() {
                        failure = w.write(&mono_samples).err();
                    }
                    if let Some(live) = &live {
                        let _ = live.send(mono_samples);
                    }
                }
            },
            Err(RecvTimeoutError::Timeout) => {
                if shared.stopping.load(Ordering::SeqCst) {
                    break;
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    let frames = writer.frames_written();
    let closed = writer.finish().err();
    (frames, failure.or(closed))
}

/// Interleaved frames averaged down to one channel.
fn mono(samples: Vec<f32>, channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return samples;
    }
    samples.chunks_exact(channels).map(|frame| frame.iter().sum::<f32>() / channels as f32).collect()
}

/// A recording in progress. Dropping it without `stop` still closes the file and
/// keeps the note.
pub struct Recording {
    store: Store,
    path: PathBuf,
    identity: RecordingIdentity,
    /// Recorded into a mirror's Outbox, for the Mac to import.
    queued: bool,
    device_name: String,
    sample_rate: u32,
    shared: Arc<Shared>,
    stream: Option<cpal::Stream>,
    writer: Option<JoinHandle<Written>>,
    live: Option<LiveTranscriber>,
}

#[derive(Debug, Clone)]
pub struct FinishedRecording {
    pub path: PathBuf,
    /// The note waits in a mirror's Outbox until the Mac imports it.
    pub queued: bool,
    pub note_id: String,
    pub duration_seconds: f64,
    pub bytes: u64,
    pub device_name: String,
    /// The microphone delivered only zeros — usually a missing permission.
    pub silent: bool,
    /// What Parakeet heard while recording, already stored in the sidecar; empty
    /// when it heard nothing, `None` when live text was off or failed.
    pub live_text: Option<String>,
}

impl Recording {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn device_name(&self) -> &str {
        &self.device_name
    }

    /// Audio captured so far.
    pub fn elapsed(&self) -> Duration {
        Duration::from_secs_f64(
            self.shared.frames_captured.load(Ordering::Relaxed) as f64 / f64::from(self.sample_rate),
        )
    }

    /// Loudness of the latest buffer in dBFS (−∞ for digital silence).
    pub fn level_db(&self) -> f32 {
        20.0 * f32::from_bits(self.shared.rms.load(Ordering::Relaxed)).log10()
    }

    /// The same on a 0…1 meter scale: −60 dBFS and below is 0, full scale is 1.
    pub fn level(&self) -> f32 {
        ((self.level_db() + 60.0) / 60.0).clamp(0.0, 1.0)
    }

    /// The text heard so far; `None` when this recording has no live text.
    /// Empty until the model is loaded and the first words are read.
    pub fn live_text(&self) -> Option<String> {
        self.live.as_ref().filter(|live| live.failure().is_none()).map(LiveTranscriber::text)
    }

    /// A device error reported while recording (unplugged, format change).
    pub fn stream_error(&self) -> Option<String> {
        self.shared.stream_error.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    /// Stops capture, closes the file and completes the sidecar.
    ///
    /// A recording that captured no audio leaves nothing behind and is an error.
    /// One that failed part-way keeps the audio it has — a file holding sound is
    /// never deleted — and the error names the file.
    pub fn stop(mut self) -> Result<FinishedRecording> {
        self.finish()
    }

    /// Stops the stream and waits for the writer. `None` when already closed.
    fn close(&mut self) -> Option<Written> {
        let writer = self.writer.take()?;
        self.shared.stopping.store(true, Ordering::SeqCst);
        // Dropping the stream stops the audio unit and its callback.
        self.stream = None;
        Some(writer.join().unwrap_or_else(|_| (0, Some(anyhow!("the audio writer thread panicked")))))
    }

    fn finish(&mut self) -> Result<FinishedRecording> {
        let (frames, failure) = self.close().ok_or_else(|| anyhow!("the recording is already stopped"))?;
        let bytes = std::fs::metadata(&self.path).map(|m| m.len()).unwrap_or(0);
        if bytes == 0 {
            // No audio reached the file: it is not a note.
            self.live = None;
            let _ = std::fs::remove_file(&self.path);
            let _ = std::fs::remove_file(sidecar_path(&self.path));
            let reason = match (failure, self.stream_error()) {
                (Some(error), _) => format!("{error:#}"),
                (None, Some(error)) => error,
                (None, None) => "the microphone delivered no audio".to_string(),
            };
            bail!("nothing was recorded: {reason}");
        }
        let duration_seconds = frames as f64 / f64::from(self.sample_rate);
        let mut updates = Sidecar::new();
        updates.insert("duration".into(), json!((duration_seconds * 1000.0).round() / 1000.0));
        let stamped = sidecar::upsert(&sidecar_path(&self.path), updates);
        // The writer thread is gone, so the live helper has all the audio.
        let live_text = self.live.take().and_then(|live| {
            let patience = if live.is_ready() { LIVE_FINISH_PATIENCE } else { LIVE_LOAD_PATIENCE };
            match live.finish(patience) {
                Ok(text) => {
                    if let Err(error) = transcribe::store_live_text(&self.path, &text) {
                        eprintln!("[wimm] could not store the live text: {error:#}");
                    }
                    Some(text)
                }
                Err(error) => {
                    eprintln!("[wimm] no live text for {}: {error:#}", self.path.display());
                    None
                }
            }
        });
        // The message goes last: its presence tells the Mac the audio is whole.
        // Audio that stopped early is a note too.
        let published = if self.queued {
            outbox::announce_audio(&self.store, &self.path, &self.identity)
        } else {
            Ok(self.path.clone())
        };
        if let Some(error) = failure {
            bail!(
                "the recording stopped early ({error:#}); {duration_seconds:.1} s were kept in {}",
                self.path.display()
            );
        }
        stamped?;
        let published = published?;
        Ok(FinishedRecording {
            note_id: stable_id(&self.store, &published),
            path: self.path.clone(),
            queued: self.queued,
            duration_seconds,
            bytes,
            device_name: self.device_name.clone(),
            silent: f32::from_bits(self.shared.peak.load(Ordering::Relaxed)) == 0.0,
            live_text,
        })
    }
}

impl Drop for Recording {
    fn drop(&mut self) {
        if self.writer.is_some() {
            let _ = self.finish();
        }
    }
}

#[cfg(target_os = "macos")]
const PLATFORM: &str = "macOS";
#[cfg(windows)]
const PLATFORM: &str = "Windows";

#[cfg(windows)]
fn computer_name() -> String {
    std::env::var("COMPUTERNAME").ok().filter(|name| !name.trim().is_empty()).unwrap_or_else(|| "PC".to_string())
}

/// The Mac's name as Finder shows it (`Host.current().localizedName`).
#[cfg(target_os = "macos")]
fn computer_name() -> String {
    Command::new("/usr/sbin/scutil")
        .args(["--get", "ComputerName"])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_string())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "Mac".to_string())
}
