#if os(iOS)
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmTranscription

/// Why a manual re-run on the phone did not start or did not finish.
enum NoteReprocessingError: LocalizedError, Equatable {
    case missingKey
    case notAudio
    case transcriptionFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingKey: return L10n.iOS.Reprocess.missingGeminiKey
        case .notAudio: return L10n.iOS.Reprocess.notAudio
        case .transcriptionFailed(let reason): return L10n.iOS.Reprocess.transcriptionFailed(reason)
        }
    }

    /// Provider errors arrive as whole JSON bodies; an alert needs the one
    /// human sentence inside (`"message": "API key not valid…"`).
    static func providerMessage(from raw: String) -> String {
        if let range = raw.range(of: #""message"\s*:\s*"((?:[^"\\]|\\.)*)""#, options: .regularExpression) {
            let match = String(raw[range])
            if let start = match.range(of: #":\s*""#, options: .regularExpression) {
                return String(match[start.upperBound...].dropLast())
                    .replacingOccurrences(of: #"\""#, with: "\"")
            }
        }
        let flat = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 200 ? String(flat.prefix(200)) + "…" : flat
    }
}

/// Whether a real key is configured. The rotator never comes back empty:
/// with nothing configured `loadAPIKeys` returns its `REPLACE_WITH_…`
/// placeholder, which would otherwise count as a key and reach the provider
/// as "API key not valid".
enum ConfiguredKeys {
    static func gemini() async -> Bool {
        await APIKeyRotator.shared.reload()
        return containsRealKey(await APIKeyRotator.shared.allKeys())
    }

    static func containsRealKey(_ keys: [String]) -> Bool {
        keys.contains { !isPlaceholderAPIKey($0) }
    }
}

/// The queue owns scheduling and deduplication. AppState runs one job and
/// publishes its result even when the user has left the note screen.
extension AppState {
    /// Like Studio, every finished recording gets an on-device file run
    /// (Parakeet over the original; the live text stays as `localTranscript`).
    /// Only when the model is already on the phone: the ~600 MB download
    /// stays a user decision (Settings or a manual on-device run); without
    /// it Studio's launch sweep runs the note on the Mac. While a recording
    /// goes on the job waits in the queue and starts once capture stops.
    func transcribeAfterRecording(_ url: URL) {
        guard FileStore.isAudioFile(url), !FileStore.isDerivedAudioFile(url) else { return }
        guard ParakeetTranscriptionAdapter.isInstalled() else {
            print("[Transcribe] \(url.lastPathComponent): Parakeet not on this iPhone, left for Studio")
            return
        }
        processingQueue.enqueue(url, kind: .transcribeLocal)
        processingQueue.resumeIfNeeded()
    }

    /// `ProcessingPerformer`: the queue starts no next job while a note records.
    var isCapturing: Bool { audioRecorder.isRecording }

    // MARK: - Queue

    func perform(_ job: ProcessingJob) async throws -> ProcessingOutcome {
        guard let model = job.transcriptionModel else { return .skipped }
        let url = job.url
        // Another device may have finished it since the user queued the batch.
        if job.kind == .auto, !(try await needsTranscription(for: url)) { return .skipped }
        guard FileStore.isAudioFile(url) else { throw NoteReprocessingError.notAudio }
        if TranscriptKind.ofModel(model) == .cloud, PrivateMode.isEnabled {
            throw NoteReprocessingError.transcriptionFailed(L10n.PrivateMode.transcriptionRefused)
        }
        try await requireKey(for: model)
        try Task.checkCancellation()
        // The microphone may have opened during the file and key checks.
        if isCapturing { throw CancellationError() }
        _ = try await runTranscription(of: url, model: model)
        await recordingList.publish(at: [url])
        scheduleRecordingSync(for: url)
        return .done
    }

    /// The same rule as the list's untranscribed filter, including archived
    /// runs, live-only text, silence and derived audio.
    func needsTranscription(for url: URL) async throws -> Bool {
        guard FileStore.isAudioFile(url), !CaptureInProgress.contains(url),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        return try await recordingList.needsRun(url)
    }

    /// In the whole library, even when only the first page is visible. The
    /// queue checks active paths again on insertion.
    func unprocessedNotes() async throws -> [URL] {
        let active = Set(processingQueue.jobs.lazy.filter { $0.state.isActive }.map(\.relativePath))
        return try await recordingList.untranscribed().map(\.fileURL).filter {
            !CaptureInProgress.contains($0) && !active.contains(FileStore.relativePath(for: $0))
        }
    }

    private func requireKey(for model: String) async throws {
        guard await hasKey(for: model) else { throw NoteReprocessingError.missingKey }
    }
}
#endif
