# Capture, transcription and speech

## Preserve the original and the start of speech

- Keep crash-readable AAC. Studio targets 96 kbps without persistent PCM.
  On iPhone `IOSAudioRecorder.fileExtension` must select ADTS `.aac`.
  `AVAudioRecorder` finalizes an MP4/`.m4a` index only at stop.
- Map silence with `AudioSilenceMap`. Trim only disposable uploads via
  `MicroAudio.makeUploadCopy`. No new persistent `_micro.m4a`.
  `FileStore.isDerivedAudioFile` recognizes `_micro` and legacy `_mini`.
  `clean derived` keeps orphans. Never restore `clean originals`.
- Both platforms use `SilenceSplitter` after speech. Keep
  `captureSilenceSplitSeconds` (default 10, zero disables), fixed buffer RMS
  around −54 dBFS and no settings UI. Preserve quiet audio, never send a
  silent-only note, and immediately continue in a new file.
- Studio hotkeys must add no main-actor work or sidecar lock wait. Write the
  identity sidecar alongside microphone startup and await it before creating
  the file. Flush `SilenceGate` pre-roll from engine start on attachment.
  Exclude pre-roll from split detection.
- A closed MacBook lid cuts the built-in microphone off in hardware: it stays
  listed and gives exact zeros. `AudioInputRouting.closedLidReplacement` then
  records from a headset or wired microphone. Without one the HUD says so.
- After Studio capture changes check `[Capture] start timing` for
  `mic_request_ms`, `engine_ms`, `file_ms`, `sidecar_ms`, `preroll_ms` and
  `transport`. Check `[Capture] first live text` for `ms`, `ready_ms`, `origin`.

## iPhone recording

- Configure `AVAudioSession` only in `RecordingAudioSession`, including the
  AirPods/HFP vs iPhone mic setting. Use `AppState.sendRecording` for button,
  AirPods and silence. In `IOSAudioRecorder.splitToNextFile` **start the new
  file before stopping the old one**. Keep the session active. If start fails,
  continue the old file. Stopping first can lose the background microphone.
- Only `IOSAudioRecorder.readSilence` samples every 0.5 s in the background.
  Other metering and speech detection require the visible recording screen
  in foreground. Start no next processing job while `ProcessingPerformer.isCapturing`.
  Create the live transcriber after launch or after file recording starts.
  Keep per-partial logging behind `debug.battery.verboseLiveLog`.
- On call interruption close the note and show the call screen. Never pause
  AAC or call `setActive(false)` here. `AudioInterruptionPolicy` starts a
  fresh note only if iOS allows it and the user didn't tap «Не начинать».
  Keep pause out of the recording screen.

## Transcripts

| Term | Source and handling |
| --- | --- |
| Live | During recording, saved by `FileStore.storeLiveText` in `transcription.localTranscript`. Live alone never counts as a file run: the rule is `needs_file_run` (`runs.rs`), and a list row carries `needs_run`. |
| Local | On-device Parakeet over the original, never `_micro`. Studio requests it after every recording (`onTranscriptMissing`), iPhone when installed (`transcribeAfterRecording`). |
| Cloud | Gemini file run only on request. |

- Dispatch `parakeet:` (including `parakeet:ultra`) **on device** by prefix
  (`ParakeetModel.isParakeet`), before the private-mode check, and count it as
  local in `TranscriptKind.ofModel`. On Mac keep it loaded under critical pressure
  (`LocalModelResources.releaseUnderPressure`). Never switch live recognition
  to `SlidingWindowAsrManager`.
- Keep `provider: parakeet` for local runs in `transcription.transcript` and
  `previousRuns`. Derive run kinds by provider (`runs.rs`). Accept legacy iPhone
  string `transcription`. `recordRunSuccess` moves old text to
  `transcription.previousRuns` and throws when the text was not saved. Report
  that as a failure and never retry the audio within that run. A failed manual run or `[[NO_SPEECH]]` must
  preserve good run text. Record no-speech over a promoted live copy
  (`is_realtime_copy` in `runs.rs`). Clearing a hallucination requires explicit
  `wimm-cli transcript clear-no-speech --apply`.

## Voices and TTS

- Split speakers detached after the job. Write only against an unchanged
  transcript. Rust counts failures and interruptions and picks what can still
  be split (`speakers_waiting`). The failure marker is the only retry counter.
  On iPhone require foreground, no recording, a cool device and Low Power
  Mode off (`runGate` / `SpeakerSplitGate`). Defer refusals and errors while
  closed to catch-up without spending attempts. Mac has no gate. Use
  `.cpuAndNeuralEngine` for iPhone offline diarization, default on Mac.
- Build profiles only from audio the user labeled by ear. Keep vectors in
  `VoiceProfile/people/`, never sidecars, CloudKit or packets. Store only
  voice card ID and score in `speakerTurns.voices`. Print `[P003]:` turns in
  reads and packets. This identifies a voice, never the subject of a note.
- Keep `WimmTeraRuntime` independent of apps and third parties to preserve
  the helper's ANE cache. Use `.cpuAndNeuralEngine` for all four TTS models,
  lazy `.cpuOnly` for `nn_omograph_int8` and `nn_accent`.
  See [Tera warmup](../Tera_TTS_Warmup_And_Memory.md).
