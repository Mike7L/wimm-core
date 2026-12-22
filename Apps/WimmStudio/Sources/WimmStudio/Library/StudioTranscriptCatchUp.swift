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

    private let queue: RetranscriptionQueue
    private var draining = false
    private var drainAgain = false

    /// Studio has no hear-model setting; Parakeet keeps the audio on the Mac.
    nonisolated static let model = ParakeetModel.ultra
    /// Recordings older than this are not swept in at launch.
    nonisolated static let sweepDays = 14
    /// A recording this fresh may still be getting its live text.
    nonisolated static let minimumAge: TimeInterval = 3 * 60

    init(queue: RetranscriptionQueue = RetranscriptionQueue()) {
        self.queue = queue
    }

    /// Called at every note boundary. Under silence split the next note is starting at
    /// this very moment, so nothing here touches the queue file on the main actor.
    func transcriptMissing(_ file: URL) {
        enqueue([file], reason: "studio: local file run after recording")
    }

    /// Wait for discovery so the image sweep does not list the same folder
    /// concurrently. Queue writes and transcription still run independently.
    func sweep(excluding active: URL?) async {
        let files = await Self.launchCandidates(in: FileStore.recordingsDirectory(), excluding: active, queue: queue)
        guard !Task.isCancelled else { return }
        enqueue(files, reason: "studio: recording without a transcript at launch")
    }

    /// The launch task owns the scan and its cancellation. Keep directory
    /// enumeration and sidecar reads off the main actor.
    nonisolated static func launchCandidates(in directory: URL, excluding active: URL?,
                                             queue: RetranscriptionQueue, now: Date = Date()) async -> [URL] {
        guard !Task.isCancelled,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let audio = recentAudio(named: names, in: directory, now: now)
        guard !Task.isCancelled else { return [] }
        return needingRun(audio, excluding: active, queue: queue, minimumAge: minimumAge, now: now)
    }

    /// Notes another device just sent through iCloud. They arrive finished,
    /// so no minimum age; a recording the iPhone already ran is skipped by
    /// `needsFileRun`.
    func synced(_ files: [URL]) {
        guard !files.isEmpty else { return }
        let queue = self.queue
        Task.detached(priority: .utility) { [weak self] in
            let files = Self.needingRun(files, queue: queue, minimumAge: 0)
            await self?.enqueue(files, reason: "studio: recording synced in without a transcript")
        }
    }

    /// The audio files of a folder listing that the date in their name does not already
    /// rule out, as URLs. A coarse first cut by name alone: `needingRun` applies the exact
    /// rules to what is left. A name the cut cannot read is kept.
    nonisolated static func recentAudio(named names: [String], in directory: URL, now: Date = Date()) -> [URL] {
        // One day more than the window, so the exact check alone decides at its edge.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let oldestDay = formatter.string(from: now.addingTimeInterval(-Double(sweepDays + 1) * 86_400))
        let audioExtensions = FileStore.supportedAudioExtensions
        return names.compactMap { name in
            guard !name.hasPrefix("."),
                  audioExtensions.contains((name as NSString).pathExtension.lowercased())
            else { return nil }
            if name.hasPrefix("Wimm_") {
                let day = Array(name.utf8.dropFirst("Wimm_".utf8.count).prefix(10))
                if day.count == 10, day[4] == UInt8(ascii: "-"), day[7] == UInt8(ascii: "-"),
                   String(decoding: day, as: UTF8.self) < oldestDay { return nil }
            }
            return directory.appendingPathComponent(name)
        }
    }

    /// Recordings from the last `sweepDays` days, at least `minimumAge` old,
    /// that the queue has never seen and that still need a file run.
    ///
    /// Cheapest checks first: the name (an original audio file, in the date
    /// window), then the queue — read once, not once per file — and only for
    /// what is left the sidecar. `TranscriptRuns.needsFileRun` repeats the
    /// audio checks, so the result is the same as checking it alone.
    nonisolated static func needingRun(_ files: [URL], excluding active: URL? = nil,
                                       queue: RetranscriptionQueue,
                                       minimumAge: TimeInterval, now: Date = Date()) -> [URL] {
        let cutoff = now.addingTimeInterval(-Double(sweepDays) * 86_400)
        let candidates = files.filter { file in
            guard FileStore.isAudioFile(file), !FileStore.isDerivedAudioFile(file),
                  let date = FileStore.recordingDateFromFileName(file),
                  date >= cutoff, now.timeIntervalSince(date) >= minimumAge else { return false }
            return file.standardizedFileURL != active?.standardizedFileURL
        }
        guard !candidates.isEmpty else { return [] }
        let seen: Set<String>
        do { seen = Set(try queue.entries().map(\.file)) }
        catch {
            // What ran before is unknown, and no request could be stored.
            log("[Transcribe] did not look for recordings without text: \(error.localizedDescription)")
            return []
        }
        return candidates.filter { file in
            !seen.contains(file.path)
                && TranscriptRuns.needsFileRun(file: file, sidecar: sidecar(of: file))
        }
    }

    nonisolated static func sidecar(of file: URL) -> [String: Any] {
        (try? Data(contentsOf: FileStore.metadataURL(forRecordingURL: file)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    /// The queue's file transaction (lock, read, rewrite) runs off the main actor; the
    /// queue's own lock keeps two notes that close together in order.
    private func enqueue(_ files: [URL], reason: String) {
        guard !files.isEmpty else { return }
        let queue = self.queue
        Task.detached(priority: .utility) { [weak self] in
            Self.request(files, reason: reason, in: queue)
            await self?.drain()
        }
    }

    private nonisolated static func request(_ files: [URL], reason: String, in queue: RetranscriptionQueue) {
        let now = Date()
        let requests = files.map { file in
            RetranscriptionQueue.Entry(
                file: file.path,
                noteId: file.stableUUID.uuidString,
                model: Self.model, analyze: false, reason: reason, requestedAt: now)
        }
        do {
            let results = try queue.enqueue(requests)
            let queued = results.filter { $0 == .queued }.count
            log("[Transcribe] queued \(queued) of \(files.count) recording(s) without text (\(reason))")
        } catch {
            log("[Transcribe] could not queue \(files.count) recording(s): \(error.localizedDescription)")
        }
    }

    /// Works the queue off in the background; a call while it runs makes it
    /// look once more when done.
    func drain() {
        guard !draining else { drainAgain = true; return }
        draining = true
        let queue = self.queue, notify = onNoteTranscribed
        Task.detached(priority: .utility) { [weak self] in
            do {
                // Reading the queue file is part of the background work too.
                guard try queue.hasQueued else {
                    await self?.drainFinished()
                    return
                }
                let done = try await RetranscriptionWorker.drain(
                    queue: queue, origin: "WimmStudio.TranscriptCatchUp",
                    defaultReason: "Studio local file run", allowsAnalysis: false
                ) { entry, outcome in
                    let name = URL(fileURLWithPath: entry.file).lastPathComponent
                    guard let outcome else { return log("[Transcribe] \(name) via \(entry.model)…") }
                    log("[Transcribe] \(name): \(outcome.failed ? "FAILED " : "")\(outcome.summary)")
                    let file = URL(fileURLWithPath: entry.parentFile ?? entry.file)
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
