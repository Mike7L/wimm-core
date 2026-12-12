#if os(iOS)
import Foundation
import UIKit
import WimmDomain
import WimmInfrastructure

enum ProcessingJobKind: String, Codable {
    case transcribe, transcribeLocal, transcribeCloud
    case analyze  // Only for decoding older queues.
    case auto     // Only if there is still no file run.

    var selectedModel: String? {
        switch self {
        case .transcribe, .auto: Config.transcribeModel
        case .transcribeLocal: TranscriptKind.local.retranscriptionModel()
        case .transcribeCloud: TranscriptKind.cloud.retranscriptionModel()
        case .analyze: nil
        }
    }
}

enum ProcessingOutcome: Equatable {
    case done
    /// The note needed nothing (an `.auto` job on an already processed note).
    case skipped
}

struct ProcessingJob: Identifiable, Codable, Equatable {
    enum State: Codable, Equatable {
        case waiting, queued, running, done, skipped
        case failed(String)

        var isActive: Bool { self == .waiting || self == .queued || self == .running }
    }

    let id: UUID
    /// Library-relative, so a job survives the App Group container moving.
    let relativePath: String
    let kind: ProcessingJobKind
    var state: State
    /// Freeze the choice at confirmation. Old queue files have no model.
    fileprivate var model: String?

    init(url: URL, kind: ProcessingJobKind, model: String? = nil, state: State = .queued) {
        id = UUID()
        relativePath = FileStore.relativePath(for: url)
        self.kind = kind
        self.state = state
        self.model = model ?? kind.selectedModel
    }

    var transcriptionModel: String? {
        switch kind {
        case .transcribeLocal, .analyze: kind.selectedModel
        case .auto, .transcribe, .transcribeCloud: model ?? kind.selectedModel
        }
    }

    var url: URL { FileStore.resolveRelativePath(relativePath) }
}

@MainActor
protocol ProcessingPerformer: AnyObject {
    func perform(_ job: ProcessingJob) async throws -> ProcessingOutcome
    /// A note is being recorded: no next job starts until it stops.
    var isCapturing: Bool { get }
}

/// The phone's visible queue for local and cloud transcription.
///
/// One job at a time, owned by the app rather than a screen, persisted so a
/// queue cut short by iOS resumes on the next launch. Cloud jobs are enqueued
/// only when the user asks: each costs a model call. The one automatic job is
/// the on-device run after a recording (`transcribeAfterRecording`). When the app goes to
/// the background mid-queue it asks iOS for the usual extra half minute; if
/// that runs out the current job goes back to "queued", not "failed". While a note records
/// no next job starts: the running one finishes, the rest wait for the recording's end.
@MainActor
final class ProcessingQueue: ObservableObject {
    @Published private(set) var jobs: [ProcessingJob] = []
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false

    weak var performer: ProcessingPerformer?

    private let storeURL: URL?
    private var runTask: Task<Void, Never>?
    private var waiters: [UUID: [CheckedContinuation<ProcessingJob.State, Never>]] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// Finished (done/skipped) jobs kept as history; failed jobs are all kept.
    static let keptFinishedJobs = 50

    static var defaultStoreURL: URL {
        StoragePaths.baseDirectory().appendingPathComponent("processing_queue.json")
    }

    init(storeURL: URL?) {
        self.storeURL = storeURL
        load()
    }

    // MARK: - Reading

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }

    func activeJob(for url: URL) -> ProcessingJob? {
        let path = FileStore.relativePath(for: url)
        return jobs.first { $0.relativePath == path && $0.state.isActive }
    }

    // MARK: - Changing

    /// Adds a job unless the note already has an active one; returns that job's id.
    @discardableResult
    func enqueue(_ url: URL, kind: ProcessingJobKind, atFront: Bool = false) -> UUID {
        if let existing = activeJob(for: url) { return existing.id }
        let job = ProcessingJob(url: url, kind: kind)
        if atFront, let firstQueued = jobs.firstIndex(where: { $0.state == .queued }) {
            jobs.insert(job, at: firstQueued)
        } else {
            jobs.append(job)
        }
        persist()
        return job.id
    }

    /// One pass over active paths and one atomic save for the entire selection.
    func enqueue(_ urls: [URL], kind: ProcessingJobKind, model: String? = nil, startLater: Bool = false) {
        let selection = model ?? kind.selectedModel
        var paths = Set(jobs.lazy.filter { $0.state.isActive }.map(\.relativePath))
        let batch = urls.compactMap { url -> ProcessingJob? in
            let job = ProcessingJob(url: url, kind: kind, model: selection, state: startLater ? .waiting : .queued)
            return paths.insert(job.relativePath).inserted ? job : nil
        }
        guard !batch.isEmpty else { return }
        jobs.append(contentsOf: batch)
        persist()
    }

    /// The note menu's path: jump the queue, run, and report how it ended.
    func run(_ url: URL, kind: ProcessingJobKind) async -> ProcessingJob.State {
        if activeJob(for: url)?.state == .waiting { return .skipped }
        let id = enqueue(url, kind: kind, atFront: true)
        start()
        return await waitForEnd(of: id)
    }

    /// Only the queue's Start button releases jobs marked "start later".
    func start(includingWaiting: Bool = false) {
        if includingWaiting {
            jobs = jobs.map { job in
                var ready = job
                if ready.state == .waiting { ready.state = .queued }
                return ready
            }
        }
        if isPaused || includingWaiting {
            isPaused = false
            persist()
        }
        resumeIfNeeded()
    }

    func resumeIfNeeded() {
        guard !isPaused, runTask == nil, performer?.isCapturing == false,
              jobs.contains(where: { $0.state == .queued }) else { return }
        // Set here, not inside the task: the UI must not see "stopped"
        // between the tap and the task's first turn.
        isRunning = true
        runTask = Task { [weak self] in
            await self?.drain()
        }
    }

    /// Lets the running job finish, then stops.
    func pause() {
        isPaused = true
        persist()
    }

    func retry(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              case .failed = jobs[index].state, activeJob(for: jobs[index].url) == nil else { return }
        jobs[index].state = .queued
        persist()
        start()
    }

    func remove(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].state != .running else { return }
        jobs.remove(at: index)
        persist()
        waiters.removeValue(forKey: id)?.forEach { $0.resume(returning: .skipped) }
    }

    func clearFinished() {
        jobs.removeAll { !$0.state.isActive }
        persist()
    }

    // MARK: - Running

    private func drain() async {
        beginBackgroundTime()
        defer {
            isRunning = false
            runTask = nil
            endBackgroundTime()
            persist()
        }

        while !isPaused, !Task.isCancelled, let performer, !performer.isCapturing,
              let index = jobs.firstIndex(where: { $0.state == .queued }) {
            jobs[index].state = .running
            let job = jobs[index]
            persist()

            let end: ProcessingJob.State
            do {
                switch try await performer.perform(job) {
                case .done: end = .done
                case .skipped: end = .skipped
                }
            } catch is CancellationError {
                end = .queued
            } catch let error as NoteReprocessingError {
                end = .failed(error.localizedDescription)
                // Every later job would fail the same way.
                if case .missingKey = error { isPaused = true }
            } catch {
                end = .failed(error.localizedDescription)
            }
            // A completed run may already be durable when background time
            // expires. Only an actually cancelled operation goes back in line.
            setState(end, for: job.id)
            if end == .queued { break }
        }
    }

    private func setState(_ state: ProcessingJob.State, for id: UUID) {
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            jobs[index].state = state
        }
        persist()
        guard !state.isActive else { return }
        waiters.removeValue(forKey: id)?.forEach { $0.resume(returning: state) }
    }

    private func waitForEnd(of id: UUID) async -> ProcessingJob.State {
        if let job = jobs.first(where: { $0.id == id }), !job.state.isActive { return job.state }
        return await withCheckedContinuation { waiters[id, default: []].append($0) }
    }

    // MARK: - Background time

    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Wimm processing") { [weak self] in
            Task { @MainActor in
                self?.runTask?.cancel()
                self?.endBackgroundTime()
            }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var jobs: [ProcessingJob]
        var isPaused: Bool
    }

    private func load() {
        guard let storeURL, let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        // A job that was running when the app died never finished. Finished jobs are only
        // history: the newest `keptFinishedJobs` stay, failed ones all stay.
        var finishedLeft = Self.keptFinishedJobs
        var kept: [ProcessingJob] = []
        for var job in stored.jobs.reversed() {
            if job.state == .running { job.state = .queued }
            // Old batches did not distinguish "later" from "now". A generic
            // job could also change from local to paid after a Settings edit.
            if job.model == nil, job.state == .queued {
                job.model = job.kind.selectedModel
                if job.kind == .auto || job.kind == .transcribe { job.state = .waiting }
            }
            if job.state == .done || job.state == .skipped {
                guard finishedLeft > 0 else { continue }
                finishedLeft -= 1
            }
            kept.append(job)
        }
        jobs = kept.reversed()
        isPaused = stored.isPaused
    }

    private func persist() {
        guard let storeURL else { return }
        let stored = Stored(jobs: jobs, isPaused: isPaused)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
#endif
