import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmiOSApp

@MainActor
final class ProcessingQueueTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func note(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func testRunsJobsOneAtATimeInOrder() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.txt")], kind: .auto)

        queue.start()
        await performer.waitForCalls(2)
        await waitUntilIdle(queue)

        XCTAssertEqual(performer.calls, ["a.m4a", "b.txt"])
        XCTAssertEqual(performer.maxConcurrent, 1)
        XCTAssertEqual(queue.jobs.map(\.state), [.done, .done])
    }

    func testSameNoteIsNotQueuedTwice() {
        let queue = ProcessingQueue(storeURL: nil)
        let first = queue.enqueue(note("a.m4a"), kind: .auto)
        let second = queue.enqueue(note("a.m4a"), kind: .transcribe)
        XCTAssertEqual(first, second)
        XCTAssertEqual(queue.jobs.count, 1)
    }

    func testFailureIsRecordedAndTheQueueMovesOn() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.errors["a.m4a"] = NoteReprocessingError.transcriptionFailed("test failure")
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)

        queue.start()
        await waitUntilIdle(queue)

        XCTAssertEqual(queue.jobs.map(\.state), [.failed(NoteReprocessingError.transcriptionFailed("test failure").localizedDescription), .done])
    }

    func testMissingKeyPausesInsteadOfFailingEveryJob() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.errors["a.m4a"] = NoteReprocessingError.missingKey
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)

        queue.start()
        await waitUntilIdle(queue)

        XCTAssertTrue(queue.isPaused)
        XCTAssertEqual(performer.calls, ["a.m4a"])
        XCTAssertEqual(queue.jobs.last?.state, .queued)
    }

    func testPauseLetsTheCurrentJobFinish() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.holdNext = true
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)

        queue.start()
        await performer.waitForCalls(1)
        queue.pause()
        performer.release()
        await waitUntilIdle(queue)

        XCTAssertEqual(queue.jobs.map(\.state), [.done, .queued])
        queue.start()
        await waitUntilIdle(queue)
        XCTAssertEqual(queue.jobs.map(\.state), [.done, .done])
    }

    func testMenuRunJumpsTheQueueAndReportsTheEnd() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.outcomes["c.m4a"] = .skipped
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)
        queue.pause()

        let end = await queue.run(note("c.m4a"), kind: .analyze)

        XCTAssertEqual(end, .skipped)
        XCTAssertEqual(performer.calls.first, "c.m4a")
        XCTAssertEqual(performer.kinds.first, .analyze)
        await waitUntilIdle(queue)
    }

    func testQueueSurvivesARelaunchAndARunningJobComesBackQueued() throws {
        let store = directory.appendingPathComponent("queue.json")
        let queue = ProcessingQueue(storeURL: store)
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)
        queue.pause()
        // Simulate the app dying mid-job.
        var stored = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [String: Any]
        var jobs = stored["jobs"] as! [[String: Any]]
        jobs[0]["state"] = ["running": [String: Any]()]
        stored["jobs"] = jobs
        try JSONSerialization.data(withJSONObject: stored).write(to: store)

        let relaunched = ProcessingQueue(storeURL: store)

        XCTAssertEqual(relaunched.jobs.map(\.state), [.queued, .queued])
        XCTAssertEqual(relaunched.jobs.map { $0.url.lastPathComponent }, ["a.m4a", "b.m4a"])
        XCTAssertTrue(relaunched.isPaused)
    }

    /// A recording that starts mid-queue: the running job finishes, the next waits for its end.
    func testNoNextJobStartsWhileANoteRecords() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.holdNext = true
        queue.performer = performer
        queue.enqueue([note("a.m4a"), note("b.m4a")], kind: .auto)

        queue.start()
        await performer.waitForCalls(1)
        performer.isCapturing = true
        performer.release()
        await waitUntilIdle(queue)

        XCTAssertEqual(performer.calls, ["a.m4a"])
        XCTAssertEqual(queue.jobs.map(\.state), [.done, .queued])
        performer.isCapturing = false
        queue.start()
        await waitUntilIdle(queue)
        XCTAssertEqual(queue.jobs.map(\.state), [.done, .done])
    }

    func testRelaunchKeepsOnlyTheNewestFinishedJobsAndEveryFailedOne() throws {
        let store = directory.appendingPathComponent("queue.json")
        let finished = ProcessingQueue.keptFinishedJobs + 5
        var jobs: [[String: Any]] = (0..<finished).map { index in
            ["id": UUID().uuidString, "relativePath": "Recordings/n\(index).m4a", "kind": "auto",
             "state": [(index.isMultiple(of: 2) ? "done" : "skipped"): [String: Any]()]]
        }
        jobs.insert(["id": UUID().uuidString, "relativePath": "Recordings/failed.m4a", "kind": "auto",
                     "state": ["failed": ["_0": "boom"]]], at: 0)
        jobs.append(["id": UUID().uuidString, "relativePath": "Recordings/queued.m4a", "kind": "auto",
                     "state": ["queued": [String: Any]()]])
        try JSONSerialization.data(withJSONObject: ["jobs": jobs, "isPaused": false]).write(to: store)

        let queue = ProcessingQueue(storeURL: store)

        let names = queue.jobs.map { $0.url.lastPathComponent }
        XCTAssertEqual(queue.jobs.count, ProcessingQueue.keptFinishedJobs + 2)
        XCTAssertEqual(names.first, "failed.m4a", "failed jobs stay")
        XCTAssertEqual(names.last, "queued.m4a")
        XCTAssertFalse(names.contains("n0.m4a"), "the oldest finished jobs go")
        XCTAssertTrue(names.contains("n\(finished - 1).m4a"))
    }

    func testLegacyUnspecifiedModelWaitsForStartButLocalJobsCanResume() throws {
        let store = note("queue.json")
        let jobs: [[String: Any]] = ["auto", "transcribe", "transcribeLocal"].map { kind in
            ["id": UUID().uuidString, "relativePath": "Recordings/\(kind).aac", "kind": kind,
             "state": ["queued": [String: Any]()]]
        }
        try JSONSerialization.data(withJSONObject: ["jobs": jobs, "isPaused": false]).write(to: store)
        let queue = ProcessingQueue(storeURL: store)
        XCTAssertEqual(queue.jobs.map(\.state), [.waiting, .waiting, .queued])
        XCTAssertEqual(queue.jobs.last?.transcriptionModel, ParakeetModel.ultra)
        queue.start(includingWaiting: true)
        let relaunched = ProcessingQueue(storeURL: store)
        XCTAssertEqual(relaunched.jobs.map(\.state), [.queued, .queued, .queued])
    }

    func testScanAgreesWithListAndSkipsExistingRunsAndUnfinishedFiles() async throws {
        let state = AppState(core: try openTestLibrary(), startServices: false)
        func note(_ name: String) -> URL { FileStore.recordingsDirectory().appendingPathComponent(name) }
        let fixtures: [(String, [String: Any], Bool)] = [
            ("new.aac", [:], true),
            ("legacy.aac", ["transcription": "live"], true),
            ("live.aac", ["transcription": ["localTranscript": "live", "transcript": "live"]], true),
            ("native.aac", ["transcription": ["provider": "native", "transcript": "complete"]], false),
            ("local.aac", ["transcription": ["provider": "parakeet", "transcript": "complete"]], false),
            ("cloud.aac", ["transcription": ["provider": "gemini", "transcript": "complete"]], false),
            ("archive.aac", ["transcription": ["previousRuns": [["transcript": "older"]]]], false),
            ("silent.aac", ["transcription": ["speechStatus": TranscriptionSpeechStatus.noSpeech.rawValue]], false),
            ("file_micro.m4a", [:], false),
            ("body.txt", [:], false)
        ]
        for (name, sidecar, expected) in fixtures {
            let url = note(name)
            try Data().write(to: url)
            try putSidecar(sidecar, for: url)
            await state.recordingList.publish(at: [url])
            let row = try XCTUnwrap(state.recordings.first { $0.id == name })
            XCTAssertEqual(RecordingFilter.untranscribed.admits(row.facets), expected, name)
            let needed = try await state.needsTranscription(for: url)
            XCTAssertEqual(needed, expected, name)
        }
        let tap = note("short.aac")
        try Data().write(to: tap)
        try putFinishedRecording(tap, duration: 0.2)
        await state.recordingList.publish(at: [tap])
        state.processingQueue.enqueue(note("new.aac"), kind: .transcribeLocal)
        CaptureInProgress.insert(note("live.aac"))
        defer { CaptureInProgress.remove(note("live.aac")) }
        let found = try await state.unprocessedNotes()
        XCTAssertEqual(found, [note("legacy.aac")])
        try FileManager.default.removeItem(at: note("legacy.aac"))
        let gone = try await state.unprocessedNotes()
        XCTAssertTrue(gone.isEmpty)
    }

    func testStartLaterSurvivesRelaunchAndOtherJobs() async {
        let store = note("queue.json")
        let first = ProcessingQueue(storeURL: store)
        first.enqueue([note("a.aac"), note("a.aac")], kind: .auto, model: "test-model", startLater: true)
        let queue = ProcessingQueue(storeURL: store)
        let performer = StubPerformer()
        queue.performer = performer
        queue.resumeIfNeeded()
        XCTAssertFalse(queue.isRunning)
        XCTAssertEqual(queue.jobs.map(\.state), [.waiting])
        XCTAssertEqual(queue.jobs.first?.transcriptionModel, "test-model")
        queue.enqueue(note("b.aac"), kind: .transcribeLocal)
        queue.resumeIfNeeded()
        await waitUntilIdle(queue)
        XCTAssertEqual(performer.calls, ["b.aac"])
        queue.start(includingWaiting: true)
        await waitUntilIdle(queue)
        XCTAssertEqual(performer.calls, ["b.aac", "a.aac"])
    }

    func testCancellationRequeuesWithoutAnImmediateRetryLoop() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        queue.performer = performer
        performer.errors["a.aac"] = CancellationError()
        queue.enqueue(note("a.aac"), kind: .transcribeLocal)
        queue.start()
        await waitUntilIdle(queue)
        XCTAssertEqual(performer.calls, ["a.aac"])
        XCTAssertEqual(queue.jobs.first?.state, .queued)
        performer.errors.removeAll()
        queue.resumeIfNeeded()
        await waitUntilIdle(queue)
        XCTAssertEqual(queue.jobs.first?.state, .done)
    }

    func testRemovingQueuedMenuRequestCompletesItsWaiter() async throws {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        performer.isCapturing = true
        queue.performer = performer
        let request = Task { await queue.run(note("later.aac"), kind: .transcribeLocal) }
        for _ in 0..<100 where queue.jobs.isEmpty { await Task.yield() }
        queue.remove(try XCTUnwrap(queue.jobs.first?.id))
        let end = await request.value
        XCTAssertEqual(end, .skipped)
        XCTAssertTrue(performer.calls.isEmpty)
    }

    func testRetryDoesNotDuplicateAnActiveJob() async {
        let queue = ProcessingQueue(storeURL: nil)
        let performer = StubPerformer()
        queue.performer = performer
        performer.errors["a.aac"] = NoteReprocessingError.transcriptionFailed("failure")
        let failed = queue.enqueue(note("a.aac"), kind: .transcribeCloud)
        queue.start()
        await waitUntilIdle(queue)
        queue.enqueue(note("a.aac"), kind: .transcribeLocal)
        queue.retry(failed)
        XCTAssertEqual(queue.activeCount, 1)
        XCTAssertFalse(queue.isRunning)
    }

    func testLegacyAnalysisJobIsSkipped() async throws {
        let appState = AppState(startServices: false)
        let outcome = try await appState.perform(ProcessingJob(url: note("test.m4a"), kind: .analyze))
        XCTAssertEqual(outcome, .skipped)
    }

    private func waitUntilIdle(_ queue: ProcessingQueue) async {
        for _ in 0..<200 where queue.isRunning {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(queue.isRunning)
    }
}

@MainActor
private final class StubPerformer: ProcessingPerformer {
    var errors: [String: Error] = [:]
    var outcomes: [String: ProcessingOutcome] = [:]
    var holdNext = false
    var isCapturing = false
    private(set) var calls: [String] = []
    private(set) var kinds: [ProcessingJobKind] = []
    private(set) var maxConcurrent = 0
    private var concurrent = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func perform(_ job: ProcessingJob) async throws -> ProcessingOutcome {
        let name = job.url.lastPathComponent
        calls.append(name)
        kinds.append(job.kind)
        concurrent += 1
        maxConcurrent = max(maxConcurrent, concurrent)
        defer { concurrent -= 1 }
        callWaiters.removeAll { count, continuation in
            guard calls.count >= count else { return false }
            continuation.resume()
            return true
        }
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if let error = errors[name] { throw error }
        return outcomes[name] ?? .done
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func waitForCalls(_ count: Int) async {
        guard calls.count < count else { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }
}
