import Foundation
import AVFoundation
import WimmDomain
import WimmInfrastructure

// Transcription service (network + retry + key rotation)
// Keeps Gemini-specific response parsing localized.

public enum TranscriptionFailureReason: Sendable { case network, decoding, empty, cancelled, tooLarge, rateLimited, badStatus, permissionDenied, notSupported, temporaryUnavailable, privateMode, unknown }
public enum TranscriptionResult: Sendable { case success(String); case failure(TranscriptionFailureReason, underlying: Error?) }

public struct TranscriptionService: Sendable {
    private let rotator: APIKeyRotator

    public init(rotator: APIKeyRotator = .shared) {
        self.rotator = rotator
    }

    private func whisperModelIdentifier(from model: String) -> String? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("whisper:") {
            let value = String(trimmed.dropFirst("whisper:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        if lower.hasPrefix("whisper/") {
            let value = String(trimmed.dropFirst("whisper/".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private func classifyTranscriptionError(_ error: Error) -> TranscriptionFailureReason {
        let base = TranscriptionSupport.classify(error)
        if base != .unknown { return base }

        let ns = error as NSError
        let message = ((ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? ns.localizedDescription).lowercased()

        switch ns.domain {
        case "GeminiTranscriptionAdapter":
            if ns.code == 401 || ns.code == 403 { return .permissionDenied }
            if ns.code == 413 { return .tooLarge }
            if ns.code == 415 { return .notSupported }
            if ns.code == 429 { return .rateLimited }
            if (500...599).contains(ns.code) { return .temporaryUnavailable }
        case "WhisperKitTranscriptionAdapter":
            if ns.code == 2 || ns.code == 3 { return .notSupported }
            if ns.code == 4 { return .empty }
        default:
            break
        }

        if message.contains("permission") || message.contains("denied") {
            return .permissionDenied
        }
        if message.contains("unsupported") || message.contains("not supported") || message.contains("unavailable") {
            return .notSupported
        }
        if message.contains("rate") || message.contains("quota") {
            return .rateLimited
        }
        if message.contains("too large") || message.contains("exceeds") {
            return .tooLarge
        }
        if message.contains("empty") {
            return .empty
        }

        return .unknown
    }

    private func shouldRotateForTranscriptionError(_ reason: TranscriptionFailureReason, error: Error) -> Bool {
        if TranscriptionSupport.shouldRotate(after: error, reason: reason) { return true }
        switch reason {
        case .permissionDenied, .rateLimited, .temporaryUnavailable, .badStatus:
            return true
        default:
            return false
        }
    }

    /// Saves a finished run and answers with its text. A save that fails is an
    /// answer too, never an error for the caller's `catch`: that would send the
    /// audio, and pay for it, again.
    private func saved(_ text: String, _ save: () throws -> RunOutcome) -> TranscriptionResult {
        do {
            // An empty answer that no one called silence says nothing about the recording.
            if case .empty = try save() { return .failure(.empty, underlying: nil) }
            return .success(text)
        } catch {
            log("transcript not saved: \(error)")
            return .failure(.unknown, underlying: error)
        }
    }

    /// Transcribes with `configuredModel`: Parakeet and Whisper on the device, everything else Gemini.
    public func transcribe(file: URL, model configuredModel: String, language: String = "Auto") async -> TranscriptionResult {
        let model = configuredModel.trimmingCharacters(in: .whitespacesAndNewlines)
        // Basic existence check before either the deterministic test adapter or
        // the production paths attempt to persist a result.
        if !FileManager.default.fileExists(atPath: file.path) {
            log("Skip transcription – file not found \(file.path)")
            return .failure(.unknown, underlying: NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSLocalizedDescriptionKey: "File not found"]))
        }
        if ProcessInfo.processInfo.environment["WIMM_TEST_MODE"] != nil {
            // The deterministic adapter obeys the same contract as every real
            // success path: TranscriptionService owns the single sidecar write.
            let started = Date()
            let text = "This is a mocked transcription for testing purposes."
            let duration = (try? await AVURLAsset(url: file).load(.duration))
                .map(CMTimeGetSeconds)
            return saved(text) {
                try recordRunSuccess(
                    file: file,
                    provider: "test",
                    model: model,
                    audioDuration: duration,
                    startedAt: started,
                    elapsedSeconds: Date().timeIntervalSince(started),
                    transcript: text,
                    speechStatus: .speech,
                    rawResponse: nil
                )
            }
        }
        
        if Task.isCancelled { return .failure(.cancelled, underlying: nil) }
        
        // Keep original for metadata persistence; engines that take a reduced file get a
        // throwaway temp copy (downsampled, silence-trimmed when the map finds gaps),
        // built only on the paths that use it and deleted when this run ends. Nothing
        // persistent is written next to the original; the original is the fallback.
        let originalFile = file
        var uploadFile = file
        var uploadCopy: URL?
        var uploadPrepared = false
        defer { if let uploadCopy { try? FileManager.default.removeItem(at: uploadCopy) } }
        func prepareUpload() {
            guard !uploadPrepared else { return }
            uploadPrepared = true
            if let copy = MicroAudio.makeUploadCopy(original: originalFile) {
                uploadCopy = copy
                uploadFile = copy
            }
        }
        // Use original duration for metadata/UI
        let durationSeconds: Double? = (try? await AVURLAsset(url: originalFile).load(.duration)).map { CMTimeGetSeconds($0) }
        if let whisperModel = whisperModelIdentifier(from: model) {
            let started = Date()
            do {
                prepareUpload()
                let whisper = WhisperKitTranscriptionAdapter(modelIdentifier: whisperModel)
                let text = try await whisper.transcribeFile(at: uploadFile)
                return saved(text) {
                    try recordRunSuccess(
                        file: originalFile,
                        provider: "whisperkit",
                        model: whisperModel,
                        audioDuration: durationSeconds,
                        startedAt: started,
                        elapsedSeconds: Date().timeIntervalSince(started),
                        transcript: text,
                        speechStatus: .speech,
                        rawResponse: nil
                    )
                }
            } catch {
                return .failure(classifyTranscriptionError(error), underlying: error)
            }
        }
        // On-device Parakeet. Runs before the private-mode refusal on purpose: no audio
        // leaves the machine. An empty result means the model heard no speech — record
        // that as noSpeech instead of a failure, so silence does not get retried.
        // It reads the ORIGINAL, not the micro: the micro only exists to shrink uploads,
        // and its spliced-together pauses make Parakeet invent text on a near-silent note
        // (Wimm_2026-08-16_00-49-12_560B19E3: original → nothing, micro → "1900, 8, 8, 8").
        if ParakeetModel.isParakeet(model) {
            let started = Date()
            do {
                let parakeet = ParakeetTranscriptionAdapter(modelIdentifier: model, language: language)
                let result = try await parakeet.transcribe(at: originalFile)
                // A low-confidence, nearly wordless result is noSpeech: recordRunSuccess never
                // lets it replace text the note already has. What Parakeet "heard" stays in `raw` for review.
                let outcome = saved(result.looksLikeSilence ? "" : result.text) {
                    try recordRunSuccess(
                        file: originalFile,
                        provider: "parakeet",
                        model: ParakeetModel.variant(from: model) ?? model,
                        audioDuration: durationSeconds,
                        startedAt: started,
                        elapsedSeconds: Date().timeIntervalSince(started),
                        transcript: result.text,
                        speechStatus: result.looksLikeSilence ? .noSpeech : .speech,
                        rawResponse: result.looksLikeSilence
                            ? String(format: "confidence=%.3f words=%d: %@", result.confidence, result.words, result.text)
                            : nil,
                        confidence: result.confidence,
                        timedWords: result.timedWords
                    )
                }
                if case .success = outcome, !result.looksLikeSilence {
                    // Detached: the note already has its text, and the split (a second model,
                    // tens of seconds on a first load) must not hold the job.
                    // On iOS it holds background time, so a split already computing is written
                    // rather than frozen with the app. It starts only while the iPhone's gate
                    // allows it (app in front, no recording); otherwise nothing is written and
                    // the catch-up (`SpeakerTurnsBackfill`) splits the note in the foreground.
                    Task.detached(priority: .utility) {
                        guard SpeakerTurnsBackfill.mayRunNow else {
                            log("[Diarization] \(originalFile.lastPathComponent) deferred: app not in front or recording")
                            return
                        }
                        await SpeakerTurnsBackfill.withBackgroundTime("Wimm speaker split") {
                            await Self.recordSpeakerTurns(for: originalFile, transcript: result)
                        }
                    }
                }
                return outcome
            } catch is CancellationError {
                // iOS ends a backgrounded job this way (seen during the first-run model download);
                // .cancelled lets the queue requeue it instead of marking the note failed.
                return .failure(.cancelled, underlying: nil)
            } catch {
                log("[Parakeet] failed file=\(file.lastPathComponent) error=\(error.localizedDescription)")
                return .failure(classifyTranscriptionError(error), underlying: error)
            }
        }
        // Every path below sends a reduced copy to the cloud.
        prepareUpload()

        // Private mode: audio never goes to a cloud engine. Say so explicitly instead of a generic failure.
        if PrivateMode.isEnabled {
            log("transcribe refused: private mode is on, model \(model) file=\(file.lastPathComponent)")
            return .failure(.privateMode, underlying: PrivateModeError.cloudRequestRefused("audio"))
        }
        // An id asked for by name is refused, not swapped for a paid run of another model.
        guard !ModelSelection.namesAnotherProvider(model) else {
            return .failure(.notSupported, underlying: NSError(domain: ErrorDomain.badStatus, code: 415, userInfo: [
                NSLocalizedDescriptionKey: "\(model) is not a Gemini or on-device model"]))
        }
        logDebug("transcribe engine=cloud(gemini) model=\(model) file=\(file.lastPathComponent)")
        // Try with all available keys, rotating on relevant failures.
        let keys = await rotator.allKeys().filter { !isPlaceholderAPIKey($0) }
        guard !keys.isEmpty else {
            return .failure(.permissionDenied, underlying: NSError(domain: ErrorDomain.badStatus, code: 401, userInfo: [
                NSLocalizedDescriptionKey: "No Gemini API key configured"]))
        }
        // Before the audio is sent and paid for.
        do { try NoteChange.writer(of: file) } catch { return .failure(.unknown, underlying: error) }
        var lastError: Error?
        for (attempt, key) in keys.enumerated() {
            if Task.isCancelled { return .failure(.cancelled, underlying: lastError) }
            let started = Date()
            do {
                let transcript = try await GeminiTranscriptionAdapter(apiKey: key, modelName: model).transcribeFile(at: uploadFile)
                logDebug(String(format: "transcribe attempt%u ok %.2fs", attempt + 1, Date().timeIntervalSince(started)))
                return saved(transcript.text) {
                    try recordRunSuccess(
                        file: originalFile,
                        provider: "gemini",
                        model: model,
                        audioDuration: durationSeconds,
                        startedAt: started,
                        elapsedSeconds: Date().timeIntervalSince(started),
                        transcript: transcript.text,
                        speechStatus: transcript.is_silence ? .noSpeech : .speech,
                        rawResponse: nil,
                        agentRecommendation: transcript.agent_recommendation,
                        agentReason: transcript.agent_reason
                    )
                }
            } catch {
                lastError = error
                if Task.isCancelled { return .failure(.cancelled, underlying: error) }
                // Another key does not help the core, and its answer would be paid for too.
                if error is NoteReadError { return .failure(.unknown, underlying: error) }
                let message = ((error as NSError).userInfo[NSLocalizedDescriptionKey] as? String
                    ?? error.localizedDescription).lowercased()
                if message.contains("api key not valid") {
                    await rotator.quarantine(key)
                }
                // The next key is tried either way, after a pause when the key was not the reason.
                let shouldRotate = shouldRotateForTranscriptionError(classifyTranscriptionError(error), error: error)
                logDebug(String(format: "attempt%u fail %.2fs rotate=%@ %@", attempt + 1, Date().timeIntervalSince(started), shouldRotate ? "yes" : "no", String(describing: error)))
                if !shouldRotate { try? await Task.sleep(nanoseconds: 250_000_000) }
            }
        }
        if let error = lastError {
            return .failure(classifyTranscriptionError(error), underlying: error)
        }
        return .failure(.unknown, underlying: nil)
    }

    /// Splits a Parakeet transcript by speaker with the on-device diarizer and stores it beside
    /// the transcript. Never fails the transcription: a missing split costs nothing, a failed
    /// note would be retried. Runs after the job has returned, so the split is written only while
    /// the transcript it was made for is still the current one — a newer run clears it. A split
    /// that never lands (process killed, diarizer failed) is caught up by `SpeakerTurnsBackfill`.
    static func recordSpeakerTurns(for file: URL, transcript: ParakeetTranscript) async {
        guard transcript.audioSeconds >= LocalSpeakerDiarizer.minimumAudioSeconds,
              !transcript.timedWords.isEmpty else { return }
        let started = Date()
        do {
            let record = try await LocalSpeakerDiarizer.record(for: file, words: transcript.timedWords)
            let took = Date().timeIntervalSince(started)
            let stored = SpeakerTurnsBackfill.store(record, for: file, ifTranscriptIs: transcript.text)
            log(String(format: "[Diarization] %@ speakers=%d turns=%d tagged=%d audio=%.1fs took=%.1fs%@",
                       file.lastPathComponent, record.speakers, record.turns.count,
                       record.voices.filter { $0.card != nil }.count, transcript.audioSeconds, took,
                       stored ? "" : " skipped=transcript-changed"))
        } catch {
            SpeakerTurnsBackfill.markFailedAttempt(file, transcript: transcript.text, error: error)
            log(String(format: "[Diarization] failed %@ after %.1fs error=%@",
                       file.lastPathComponent, Date().timeIntervalSince(started),
                       error.localizedDescription))
        }
    }
}
