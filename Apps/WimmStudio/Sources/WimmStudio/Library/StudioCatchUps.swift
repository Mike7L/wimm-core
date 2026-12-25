import Foundation
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// Owns the launch sweeps and the recurring import in both Studio modes.
/// The delegate supplies live preferences and receives imported files.
@MainActor
final class StudioCatchUps {
    let transcripts = StudioTranscriptCatchUp()
    let images = StudioImageTextCatchUp()
    var liveTextPreloadRunning = false
    private var task: Task<Void, Never>?

    func stop() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }

    /// The first agent-chat import runs this long after launch: a chat is offered an hour
    /// after it went quiet, so nothing needs it in the minutes when recording starts.
    private static let firstSessionImportDelay: Duration = .seconds(5 * 60)
    private static let sessionImportInterval: Duration = .seconds(15 * 60)
    /// How soon the import looks again when a recording held it back.
    private static let sessionImportRetry: Duration = .seconds(60)
    /// The image sweep starts when live text is ready, or this long after launch when
    /// non-stop capture keeps the preload waiting.
    private static let imageSweepLatestDelay: Duration = .seconds(3 * 60)

    /// The launch catch-ups, one after another in one utility task: each lists the library
    /// folder once, and their listings overlap neither each other nor the first seconds.
    /// Every wait is counted from launch, so a slow step cannot hold back the next for long.
    func start(capture: CaptureSession, importsEnabled: @escaping @MainActor () -> Bool,
               onImported: @escaping @MainActor ([URL]) -> Void) {
        guard task == nil else { return }
        let launched = ContinuousClock.now
        task = Task(priority: .utility) { [weak self, weak capture] in
            // Requests left over from a quit mid-run, then recordings that never got text.
            self?.transcripts.drain()
            await self?.transcripts.sweep(excluding: capture?.recordingURL)
            guard !Task.isCancelled else { return }

            // Reading pictures compiles Vision's models for the Neural Engine, as the
            // Parakeet preload does for live text, and live text comes first.
            await StudioImageTextCatchUp.wait(while: { self?.liveTextPreloadRunning == true },
                                              until: launched + Self.imageSweepLatestDelay)
            guard !Task.isCancelled else { return }
            await self?.images.sweep()

            guard !Task.isCancelled, !StoragePaths.isTestProcess else { return }
            let importer = await Self.makeSessionImport()
            do { try await Task.sleep(until: launched + Self.firstSessionImportDelay) } catch { return }
            while !Task.isCancelled {
                guard let capture, self != nil else { return }
                let pause = await Self.importAgentSessions(with: importer, capture: capture,
                                                           enabled: importsEnabled(), onImported: onImported)
                do { try await Task.sleep(for: pause) } catch { break }
            }
        }
    }

    private struct Chosen: Decodable { let files: [String] }

    /// The notes that still lack their text, in the order to work on them: `what` is "transcripts" or "pictures",
    /// `active` the recording under way. Without `files` the last days of the library are looked through. Async, so
    /// that the core reads off the main actor.
    nonisolated static func notesWithoutText(_ what: String, among files: [URL]? = nil, active: URL? = nil) async -> [URL] {
        guard !Task.isCancelled, let core = RustCore.current else { return [] }
        var request: [String: Any] = ["what": what]
        request["files"] = files?.map(\.lastPathComponent)
        request["active"] = active?.lastPathComponent
        do {
            let chosen: Chosen = try core.ask("catch_up_choose", request)
            return chosen.files.map { FileStore.recordingsDirectory().appendingPathComponent($0) }
        } catch {
            log("[CatchUp] did not look for \(what): \(error.localizedDescription)")
            return []
        }
    }

    /// Async, so the importer reads its saved state off the main actor.
    private nonisolated static func makeSessionImport() async -> StudioSessionImport { StudioSessionImport() }

    /// One import pass; returns how long to wait for the next. Never beside a recording:
    /// it lists the library and parses whole chat logs.
    private static func importAgentSessions(with importer: StudioSessionImport, capture: CaptureSession,
                                            enabled: Bool, onImported: ([URL]) -> Void) async -> Duration {
        guard enabled else { return Self.sessionImportInterval }
        guard capture.phase == .idle else { return Self.sessionImportRetry }
        let files = await importer.run(isRecording: { @MainActor in
            capture.phase != .idle
        })
        if !files.isEmpty { onImported(files) }
        return Self.sessionImportInterval
    }
}
