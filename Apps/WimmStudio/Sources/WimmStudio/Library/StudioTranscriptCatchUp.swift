import Foundation
import WimmDomain
import WimmInfrastructure
import WimmTranscription

/// Studio's file run for recordings left without text: a capture whose live
/// Parakeet text never came (model still loading, failed, app quit), or a
/// recording synced in without a transcript. They go into the same
/// `RetranscriptionQueue` agents use and Studio drains it in its own process,
/// under the worker lock `wimm-cli transcript drain-queue` takes too — so a
/// note is never run twice, and a quit mid-run is picked up at next launch.
@MainActor
final class StudioTranscriptCatchUp {
    /// Called with each note the queue finished, so the library can refresh it.
    var onNoteTranscribed: (@MainActor @Sendable (URL) -> Void)?

    private var draining = false
    private var drainAgain = false

    /// Studio has no hear-model setting; Parakeet keeps the audio on the Mac.
    nonisolated static let model = ParakeetModel.ultra

    /// Called at every note boundary. Under silence split the next note is starting at
    /// this very moment, so nothing here touches the queue file on the main actor.
    func transcriptMissing(_ file: URL) {
        enqueue([file], reason: "studio: local file run after recording")
    }

    /// Wait for discovery so the image sweep does not list the same folder
    /// concurrently. Queue writes and transcription still run independently.
    func sweep(excluding active: URL?) async {
        let files = await StudioCatchUps.notesWithoutText("transcripts", active: active)
        guard !Task.isCancelled else { return }
        enqueue(files, reason: "studio: recording without a transcript at launch")
    }

    /// Notes another device just sent through iCloud; a recording the iPhone
    /// already ran is not chosen.
    func synced(_ files: [URL]) {
        guard !files.isEmpty else { return }
        Task(priority: .utility) {
            enqueue(await StudioCatchUps.notesWithoutText("transcripts", among: files),
                    reason: "studio: recording synced in without a transcript")
        }
    }

    /// The core waits for the queue's lock and rewrites the file: off the main actor. The
    /// lock keeps two notes that close together in order.
    private func enqueue(_ files: [URL], reason: String) {
        guard !files.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            do {
                let queued = try RetranscriptionQueue.add(files, model: Self.model, reason: reason)
                log("[Transcribe] queued \(queued) of \(files.count) recording(s) without text (\(reason))")
            } catch {
                log("[Transcribe] could not queue \(files.count) recording(s): \(error.localizedDescription)")
            }
            await self?.drain()
        }
    }

    /// Works the queue off in the background; a call while it runs makes it
    /// look once more when done.
    func drain() {
        guard !draining else { drainAgain = true; return }
        draining = true
        let notify = onNoteTranscribed
        Task.detached(priority: .utility) { [weak self] in
            do {
                // Reading the queue file is part of the background work too.
                guard try RetranscriptionQueue.entries().contains(where: { $0.state == .queued }) else {
                    await self?.drainFinished()
                    return
                }
                let done = try await RetranscriptionWorker.drain { entry, outcome in
                    let name = URL(fileURLWithPath: entry.file).lastPathComponent
                    guard let outcome else { return log("[Transcribe] \(name) via \(entry.model)…") }
                    log("[Transcribe] \(name): \(outcome.failed ? "FAILED " : "")\(outcome.summary)")
                    let file = URL(fileURLWithPath: entry.parent_file ?? entry.file)
                    if let notify { Task { @MainActor in notify(file) } }
                }
                if done == nil { log("[Transcribe] another worker holds the queue; it will run the requests") }
            } catch {
                log("[Transcribe] queue failed: \(error.localizedDescription)")
            }
            await self?.drainFinished()
        }
    }

    private func drainFinished() {
        draining = false
        if drainAgain { drainAgain = false; drain() }
    }
}
