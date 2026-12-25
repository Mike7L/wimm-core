import XCTest
import WimmDomain
import WimmInfrastructure
import WimmTranscription
@testable import WimmStudio

/// The file run asked for at every note boundary must not make the main actor wait for
/// the queue file, and the sweeps ask for the right recordings.
@MainActor
final class StudioTranscriptQueueTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    /// Another process (the CLI worker) may hold the queue's lock for a while. The note
    /// boundary returns at once all the same; the request is written when the lock is free.
    func testANoteBoundaryDoesNotWaitForTheQueueLock() async throws {
        let dir = try openTestLibrary()
        let catchUp = StudioTranscriptCatchUp()
        let missing = dir.appendingPathComponent("Wimm_2026-11-03_00-00-00_DEADBEEF.m4a")

        let held = expectation(description: "queue lock held")
        let release = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? AgentStateLock.withLock(in: AgentMarkStore().directory, name: "retranscription-queue") {
                held.fulfill()
                release.wait()
            }
        }
        await fulfillment(of: [held], timeout: 5)
        // A call that did wait for the lock ends here instead of hanging the test.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { release.signal() }

        let started = ContinuousClock.now
        catchUp.transcriptMissing(missing)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(300),
                          "the note boundary waited for the queue file on the main actor")

        // The file does not exist, so the drain that follows records it without a model.
        await waitUntil { (try? RetranscriptionQueue.entries())?.first?.state == .failed }
        XCTAssertEqual(try RetranscriptionQueue.entries().map(\.file), [missing.path])
        XCTAssertEqual(try RetranscriptionQueue.entries().first?.reason, "studio: local file run after recording")
    }

    func testTwoNotesClosingTogetherAreBothQueued() async throws {
        let dir = try openTestLibrary()
        let catchUp = StudioTranscriptCatchUp()
        let first = dir.appendingPathComponent("Wimm_2026-11-03_00-00-00_AAAA0001.m4a")
        let second = dir.appendingPathComponent("Wimm_2026-11-03_00-00-10_AAAA0002.m4a")

        catchUp.transcriptMissing(first)
        catchUp.transcriptMissing(second)

        await waitUntil { (try? RetranscriptionQueue.entries())?.filter { $0.state == .failed }.count == 2 }
        XCTAssertEqual(Set(try RetranscriptionQueue.entries().map(\.file)), [first.path, second.path])
    }

    /// The recording under way and one that was asked for before are left out; a recording that has just come
    /// from the iPhone is taken however fresh it is.
    func testChoosesRecordingsWithoutAFileRun() async throws {
        let library = try openTestLibrary(), now = Date()
        func add(_ ago: TimeInterval) throws -> URL {
            let file = library.appendingPathComponent(RecordingIdentity(createdAt: now.addingTimeInterval(-ago)).fileName(extension: "m4a"))
            try Data([0]).write(to: file)
            try putSidecar(["duration": 60, "transcription": ["localTranscript": "живой текст"]], for: file)
            return file
        }
        let older = try add(7200), newer = try add(3600), active = try add(1800), asked = try add(5400), fresh = try add(30)
        _ = try RetranscriptionQueue.add([asked], model: StudioTranscriptCatchUp.model, reason: "test")

        let swept = await StudioCatchUps.notesWithoutText("transcripts", active: active)
        XCTAssertEqual(swept, [older, newer])
        let synced = await StudioCatchUps.notesWithoutText("transcripts", among: [fresh, asked])
        XCTAssertEqual(synced, [fresh])
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await StudioCatchUps.notesWithoutText("transcripts")
        }.value
        XCTAssertEqual(cancelled, [])

        // What ran before is unknown.
        try Data("{".utf8).write(to: AgentMarkStore().directory.appendingPathComponent("retranscription-queue.json"))
        let unknown = await StudioCatchUps.notesWithoutText("transcripts")
        XCTAssertEqual(unknown, [])
    }
}
