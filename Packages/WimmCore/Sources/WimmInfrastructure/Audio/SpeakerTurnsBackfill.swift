import CryptoKit
import Foundation
import WimmDomain
#if canImport(FluidAudio)
@preconcurrency import FluidAudio
#endif

/// Catches up the speaker split a Parakeet note should have but does not.
///
/// The split after a Parakeet run is detached and best-effort: the process can be killed in the
/// middle (iOS in the background, the app quit), or the diarizer can fail, and nothing retries it.
/// A note is a candidate when its current transcript is a Parakeet run of at least
/// `LocalSpeakerDiarizer.minimumAudioSeconds` with speech and no `speakerTurns`.
///
/// Word timings are not stored, so the backfill reads the original again with the same Parakeet
/// variant and uses the timings only when that read gives exactly the stored text. The split is
/// written only while the stored transcript is still that text — never over a newer transcript.
/// A note that cannot be split for its current text (a different re-read, too short, failed
/// `maxFailedAttempts` times, interrupted `maxInterruptedAttempts` times) gets a
/// `speakerTurnsSkipped` marker keyed by the transcript's hash, so a rerun does not pay for it
/// again; a new transcript makes it a candidate again.
///
/// An interrupted split (iOS took the background time back, the app left the foreground) is
/// counted apart from failures: each retry re-reads the whole original with Parakeet and runs the
/// diarizer again, which on a multi-hour note is minutes of every core — repeated on every launch
/// it heated the phone. A killed process still counts nothing (it cannot write).
///
/// On the iPhone the split runs only while `runGate` allows it (the app in front, no note
/// recording): a step that would start while it does not is an interruption, never a failure.
public enum SpeakerTurnsBackfill {
    public static let skipKey = "speakerTurnsSkipped"
    public static let maxFailedAttempts = 3
    public static let maxInterruptedAttempts = 3

    public struct Candidate: Sendable, Equatable {
        /// The original audio the sidecar belongs to — Parakeet never reads the `_micro`.
        public let audio: URL
        public let transcript: String
        /// The full hear-model id, e.g. `parakeet:ultra`.
        public let model: String
        public let audioSeconds: Double?
    }

    public enum Outcome: Sendable, Equatable {
        case stored(speakers: Int)
        /// Dry run: what would have been stored.
        case wouldStore(speakers: Int)
        /// The note got a new transcript while it was being split; nothing was written.
        case transcriptChanged
        /// Parakeet read the file into a different text than the stored one.
        case textMismatch
        case tooShort
        case failed(String)
        /// Cancelled before it finished (background time ran out); counted, retried later.
        case interrupted
    }

    public typealias Transcribe = @Sendable (_ audio: URL, _ model: String, _ language: String) async throws -> ParakeetTranscript
    public typealias Diarize = @Sendable (_ audio: URL, _ words: [SpeakerTurns.Word]) async throws -> SpeakerTurnsRecord

    // MARK: - Candidates

    /// Every candidate among the originals in `directory`, in filename (= capture) order.
    public static func candidates(in directory: URL = FileStore.recordingsDirectory()) -> [Candidate] {
        let audioExtensions = DefaultFileStore.shared.supportedAudioExtensions
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { audioExtensions.contains($0.pathExtension.lowercased()) && !FileStore.isDerivedAudioFile($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap(candidate(for:))
    }

    public static func candidate(for audio: URL) -> Candidate? {
        let metaURL = FileStore.metadataURL(forRecordingURL: audio)
        // Only a Parakeet run can be a candidate: a sidecar without one is not parsed at all.
        guard let data = try? Data(contentsOf: metaURL),
              data.range(of: parakeetProviderBytes) != nil,
              let sidecar = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let transcription = sidecar["transcription"] as? [String: Any] else { return nil }
        return candidate(audio: audio, transcription: transcription)
    }

    /// `"provider": "parakeet"` as it appears in the sidecar's bytes.
    private static let parakeetProviderBytes = Data("\"parakeet\"".utf8)

    static func candidate(audio: URL, transcription t: [String: Any]) -> Candidate? {
        guard (t["provider"] as? String) == "parakeet",
              t[SpeakerTurnsRecord.sidecarKey] == nil,
              (t["speechStatus"] as? String) != TranscriptionSpeechStatus.noSpeech.rawValue,
              let text = normalized(t["transcript"] as? String),
              !text.contains("[[NO_SPEECH]]") else { return nil }
        let audioSeconds = (t["audioDurationSec"] as? NSNumber)?.doubleValue
        if let audioSeconds, audioSeconds < LocalSpeakerDiarizer.minimumAudioSeconds { return nil }
        if let skip = t[skipKey] as? [String: Any], (skip["transcriptSHA256"] as? String) == sha256(text) {
            let reason = skip["reason"] as? String
            guard reason == "failed" || reason == interruptedReason else { return nil }
            let attempts = (skip["attempts"] as? NSNumber)?.intValue ?? (reason == "failed" ? maxFailedAttempts : 0)
            let interrupted = (skip["interrupted"] as? NSNumber)?.intValue ?? 0
            if attempts >= maxFailedAttempts || interrupted >= maxInterruptedAttempts { return nil }
        }
        let variant = (t["model"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() } ?? "ultra"
        let model = ParakeetModel.isParakeet(variant) ? variant : ParakeetModel.prefix + variant
        return Candidate(audio: audio, transcript: text, model: model, audioSeconds: audioSeconds)
    }

    // MARK: - Run

    /// Splits one candidate. `languages` are tried in order until a read reproduces the stored
    /// text (the language only picks Parakeet's alphabet, and the run's language is not stored).
    /// With `apply == false` nothing is written, not even a skip marker.
    public static func run(
        _ candidate: Candidate,
        languages: [String],
        apply: Bool,
        transcribe: Transcribe,
        diarize: Diarize
    ) async -> Outcome {
        let file = candidate.audio
        var matched: ParakeetTranscript?
        var tried = Set<String>()
        do {
            for language in languages + ["Auto"] where tried.insert(language.lowercased()).inserted {
                try checkMayRun()
                let read = try await transcribe(file, candidate.model, language)
                if normalized(read.text) == candidate.transcript { matched = read; break }
            }
        } catch {
            let interruption = isInterruption(error)
            if apply { markFailedAttempt(file, transcript: candidate.transcript, error: error, interruption: interruption) }
            return interruption ? .interrupted : .failed(error.localizedDescription)
        }
        guard let matched else {
            if apply { markSkipped(file, transcript: candidate.transcript, reason: "text-mismatch") }
            return .textMismatch
        }
        guard matched.audioSeconds >= LocalSpeakerDiarizer.minimumAudioSeconds, !matched.timedWords.isEmpty else {
            if apply { markSkipped(file, transcript: candidate.transcript, reason: "too-short") }
            return .tooShort
        }
        let record: SpeakerTurnsRecord
        do {
            try checkMayRun()
            record = try await diarize(file, matched.timedWords)
        } catch {
            let interruption = isInterruption(error)
            if apply { markFailedAttempt(file, transcript: candidate.transcript, error: error, interruption: interruption) }
            return interruption ? .interrupted : .failed(error.localizedDescription)
        }
        guard apply else { return .wouldStore(speakers: record.speakers) }
        return store(record, for: file, ifTranscriptIs: candidate.transcript)
            ? .stored(speakers: record.speakers) : .transcriptChanged
    }

    // MARK: - Writes (all through `mutateTranscription`)

    /// Stores the split only while the note's transcript is still `text`; clears a skip marker.
    @discardableResult
    public static func store(_ record: SpeakerTurnsRecord, for file: URL, ifTranscriptIs text: String) -> Bool {
        var stored = false
        FileStore.mutateTranscription(for: file) { transcription in
            guard normalized(transcription["transcript"] as? String) == normalized(text) else { return false }
            transcription[SpeakerTurnsRecord.sidecarKey] = record.sidecarValue
            transcription.removeValue(forKey: AudioSpeechClassification.key)
            transcription.removeValue(forKey: skipKey)
            stored = true
            return true
        }
        return stored
    }

    static let interruptedReason = "interrupted"

    /// A cancelled split: the error itself, any error thrown once the task was cancelled
    /// (a model cut off mid-prediction reports its own error), or any error thrown while
    /// `runGate` says no (the iPhone left the foreground or started a recording: the diarizer
    /// fails there, and that says nothing about the note).
    static func isInterruption(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled || !mayRunNow
    }

    /// Throws `CancellationError` when the task is cancelled or `runGate` says no, so the next
    /// model step never starts there.
    static func checkMayRun() throws {
        try Task.checkCancellation()
        if !mayRunNow { throw CancellationError() }
    }

    /// Counts a failed or interrupted split of the current transcript; after `maxFailedAttempts`
    /// failures or `maxInterruptedAttempts` interruptions the backfill stops trying until the
    /// transcript changes. A killed process counts nothing. Written on every attempt: the
    /// marker is the only count that bounds the retries across launches.
    public static func markFailedAttempt(_ file: URL, transcript text: String, error: Error) {
        markFailedAttempt(file, transcript: text, error: error, interruption: isInterruption(error))
    }

    static func markFailedAttempt(_ file: URL, transcript text: String, error: Error, interruption: Bool) {
        // A refusal by the iPhone's gate (app left the front, a recording started) says nothing
        // about the note: it spends no attempt, and the next foreground run tries again.
        guard mayRunNow else { return }
        let hash = sha256(normalized(text) ?? "")
        FileStore.mutateTranscription(for: file) { transcription in
            guard normalized(transcription["transcript"] as? String) == normalized(text),
                  transcription[SpeakerTurnsRecord.sidecarKey] == nil else { return false }
            let previous = transcription[skipKey] as? [String: Any]
            let same = (previous?["transcriptSHA256"] as? String) == hash
            var attempts = same ? ((previous?["attempts"] as? NSNumber)?.intValue ?? 0) : 0
            var interrupted = same ? ((previous?["interrupted"] as? NSNumber)?.intValue ?? 0) : 0
            if interruption { interrupted += 1 } else { attempts += 1 }
            var value = marker(hash: hash, reason: attempts > 0 ? "failed" : interruptedReason,
                               attempts: attempts, error: interruption ? nil : error.localizedDescription)
            if interrupted > 0 { value["interrupted"] = interrupted }
            transcription[skipKey] = value
            return true
        }
    }

    static func markSkipped(_ file: URL, transcript text: String, reason: String) {
        let hash = sha256(normalized(text) ?? "")
        FileStore.mutateTranscription(for: file) { transcription in
            guard normalized(transcription["transcript"] as? String) == normalized(text),
                  transcription[SpeakerTurnsRecord.sidecarKey] == nil else { return false }
            transcription[skipKey] = marker(hash: hash, reason: reason, attempts: nil, error: nil)
            return true
        }
    }

    private static func marker(hash: String, reason: String, attempts: Int?, error: String?) -> [String: Any] {
        var value: [String: Any] = [
            "transcriptSHA256": hash,
            "reason": reason,
            "at": ISO8601DateFormatter().string(from: Date()),
        ]
        if let attempts { value["attempts"] = attempts }
        if let error { value["error"] = String(error.prefix(300)) }
        return value
    }

    // MARK: - Background time

    /// Begins background time named `name` and returns the closure that ends it; `expired` is
    /// called when the OS takes the time back. Installed by the iOS app
    /// (`UIApplication.beginBackgroundTask`); nil on the Mac, where nothing suspends the work.
    public typealias BackgroundTimeHolder = @Sendable (
        _ name: String, _ expired: @escaping @Sendable () -> Void
    ) async -> @Sendable () async -> Void

    private static let holder = LockedBox<BackgroundTimeHolder?>(nil)

    public static var backgroundTimeHolder: BackgroundTimeHolder? {
        get { holder.value }
        set { holder.value = newValue }
    }

    // MARK: - When the split may run

    /// Says whether heavy split work (a Parakeet re-read, the diarizer) may run now. Installed
    /// by the iOS app: only in front and while no note records — in the background the
    /// diarizer failed after all its work, and beside a recording it took every core. Nil on
    /// the Mac, where the split always may run. Read off the main actor: it must not block.
    public typealias RunGate = @Sendable () -> Bool

    private static let gate = LockedBox<RunGate?>(nil)

    public static var runGate: RunGate? {
        get { gate.value }
        set { gate.value = newValue }
    }

    /// True unless an installed `runGate` says no.
    public static var mayRunNow: Bool { runGate?() ?? true }

    /// Runs a split while holding background time, so a split that is already computing is
    /// written instead of being frozen with the app. When the time runs out the work is
    /// cancelled: the diarizer may still finish (its result is then stored), and a split that
    /// does not finish counts no failed attempt and is caught up later.
    public static func withBackgroundTime(_ name: String, _ work: @escaping @Sendable () async -> Void) async {
        guard let hold = backgroundTimeHolder else { return await work() }
        let task = Task { await work() }
        let end = await hold(name) { task.cancel() }
        await task.value
        await end()
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

#if canImport(FluidAudio)
extension SpeakerTurnsBackfill {
    /// The real models: Parakeet for the timings, the offline diarizer for the spans.
    public static let onDeviceTranscribe: Transcribe = { audio, model, language in
        try await ParakeetTranscriptionAdapter(modelIdentifier: model, language: language).transcribeForSpeakerBackfill(at: audio)
    }
    public static let onDeviceDiarize: Diarize = { audio, words in
        try await LocalSpeakerDiarizer.record(for: audio, words: words)
    }

    /// Splits every candidate in the library, one at a time. Returns how many were stored.
    /// Stops after an interrupted split (the time is gone; the next candidate would be cut off
    /// too), after a failed one (the next would most likely fail the same way; a failure of
    /// that note alone still reaches `maxFailedAttempts` over later passes) and before each
    /// candidate for which `mayContinue` says no (the iPhone: hot, in Low Power Mode, in the
    /// background or recording).
    @discardableResult
    public static func runPending(languages: [String], mayContinue: @Sendable () -> Bool = { true }) async -> Int {
        let pending = candidates()
        guard !pending.isEmpty else { return 0 }
        log("[Diarization] backfill: \(pending.count) note(s) without a speaker split")
        var stored = 0
        for candidate in pending {
            if Task.isCancelled { break }
            guard mayContinue() else {
                log("[Diarization] backfill paused: device is hot, in Low Power Mode, in the background or recording")
                break
            }
            let box = OutcomeBox()
            let started = Date()
            await withBackgroundTime("Wimm speaker split") {
                box.value = await run(candidate, languages: languages, apply: true,
                                      transcribe: onDeviceTranscribe,
                                      diarize: { audio, words in
                                          let record = try await onDeviceDiarize(audio, words)
                                          box.record = record
                                          return record
                                      })
            }
            guard let outcome = box.value else { continue }
            if case .stored = outcome { stored += 1 }
            var line = "[Diarization] backfill \(candidate.audio.lastPathComponent) → \(outcome)"
            if let record = box.record {
                line += " speakers=\(record.speakers) turns=\(record.turns.count)"
                    + " tagged=\(record.voices.filter { $0.card != nil }.count)"
            }
            log(line + String(format: " took=%.1fs", Date().timeIntervalSince(started)))
            if case .interrupted = outcome { break }
            if case .failed = outcome { break }
        }
        log("[Diarization] backfill done: stored=\(stored) of \(pending.count)")
        return stored
    }

    private final class OutcomeBox: @unchecked Sendable {
        var value: Outcome?
        var record: SpeakerTurnsRecord?
    }
}
#endif
