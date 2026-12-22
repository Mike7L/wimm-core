import XCTest
import WimmDomain
import WimmInfrastructure
import WimmTranscription
@testable import WimmStudio

/// The file run asked for at every note boundary must not make the main actor wait for
/// the queue file, and the launch sweep reads the folder as names.
@MainActor
final class StudioTranscriptQueueTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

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
        let dir = try temporaryFolder()
        let queue = RetranscriptionQueue(directory: dir)
        let catchUp = StudioTranscriptCatchUp(queue: queue)
        let missing = dir.appendingPathComponent("Wimm_2026-11-03_00-00-00_DEADBEEF.m4a")

        let held = expectation(description: "queue lock held")
        let release = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? AgentStateLock.withLock(in: dir, name: "retranscription-queue") {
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
        await waitUntil { (try? queue.entries())?.first?.state == .failed }
        XCTAssertEqual(try queue.entries().map(\.file), [missing.path])
        XCTAssertEqual(try queue.entries().first?.reason, "studio: local file run after recording")
    }

    func testTwoNotesClosingTogetherAreBothQueued() async throws {
        let dir = try temporaryFolder()
        let queue = RetranscriptionQueue(directory: dir)
        let catchUp = StudioTranscriptCatchUp(queue: queue)
        let first = dir.appendingPathComponent("Wimm_2026-11-03_00-00-00_AAAA0001.m4a")
        let second = dir.appendingPathComponent("Wimm_2026-11-03_00-00-10_AAAA0002.m4a")

        catchUp.transcriptMissing(first)
        catchUp.transcriptMissing(second)

        await waitUntil { (try? queue.entries())?.filter { $0.state == .failed }.count == 2 }
        XCTAssertEqual(Set(try queue.entries().map(\.file)), [first.path, second.path])
    }

    /// The sweep's first cut reads names only. It may keep too much, never too little:
    /// the exact check picks the same recordings from it as from the full URL listing.
    func testTheNameCutKeepsEveryRecordingTheSweepWouldPick() async throws {
        let dir = try temporaryFolder()
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        func base(_ ago: TimeInterval, _ id: String) -> String {
            "Wimm_\(formatter.string(from: now.addingTimeInterval(-ago)))_\(id)"
        }
        func write(_ name: String, sidecar: [String: Any]?) throws {
            let url = dir.appendingPathComponent(name)
            try Data([0]).write(to: url)
            if let sidecar {
                try JSONSerialization.data(withJSONObject: sidecar)
                    .write(to: FileStore.metadataURL(forRecordingURL: url))
            }
        }
        let live: [String: Any] = ["duration": 60.0, "transcription": ["localTranscript": "живой текст"]]
        let day = 86_400.0
        let wanted = [base(3600, "C0000001") + ".m4a", base(3600, "C0000002") + ".AAC",
                      base(13.9 * day, "C0000003") + ".m4a"]
        for name in wanted { try write(name, sidecar: live) }
        let old = base(30 * day, "C0000004") + ".m4a"
        try write(old, sidecar: live)
        let atTheEdge = base(14.5 * day, "C0000005") + ".m4a"
        try write(atTheEdge, sidecar: live)
        try write(base(3600, "C0000006") + ".heic", sidecar: [:])
        try write(base(3600, "C0000007") + ".txt", sidecar: [:])
        try write(base(3600, "C0000008") + "_micro.m4a", sidecar: nil)
        try write("no-date.m4a", sidecar: live)
        try write(".hidden.m4a", sidecar: nil)

        let listed = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
        // The folder as the listing spells it (/private/var/… for a temp folder).
        let folder = try XCTUnwrap(listed.first).deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let cut = StudioTranscriptCatchUp.recentAudio(named: names, in: folder, now: now)
        let cutNames = Set(cut.map(\.lastPathComponent))

        XCTAssertTrue(cutNames.isSuperset(of: wanted))
        XCTAssertFalse(cutNames.contains(old), "a month-old recording is ruled out by its name")
        XCTAssertTrue(cutNames.contains(atTheEdge), "the edge of the window is left to the exact check")
        XCTAssertTrue(cutNames.contains("no-date.m4a"), "a name without a readable date is kept")
        XCTAssertFalse(cutNames.contains(".hidden.m4a"))
        XCTAssertTrue(cutNames.allSatisfy { FileStore.isAudioFile(URL(fileURLWithPath: $0)) })

        let queue = RetranscriptionQueue(directory: dir.appendingPathComponent("queue"))
        let active = folder.appendingPathComponent(wanted[0])
        let candidates = await StudioTranscriptCatchUp.launchCandidates(in: folder, excluding: active,
                                                                         queue: queue, now: now)
        XCTAssertEqual(Set(candidates.map(\.lastPathComponent)), Set(wanted.dropFirst()))
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await StudioTranscriptCatchUp.launchCandidates(in: folder, excluding: nil, queue: queue, now: now)
        }.value
        XCTAssertTrue(cancelled.isEmpty)

        for minimumAge in [0, StudioTranscriptCatchUp.minimumAge] {
            let fromURLs = StudioTranscriptCatchUp.needingRun(listed, queue: queue, minimumAge: minimumAge, now: now)
            let fromNames = StudioTranscriptCatchUp.needingRun(cut, queue: queue, minimumAge: minimumAge, now: now)
            XCTAssertEqual(Set(fromNames.map(\.path)), Set(fromURLs.map(\.path)), "minimumAge \(minimumAge)")
            XCTAssertEqual(Set(fromNames.map(\.lastPathComponent)), Set(wanted), "minimumAge \(minimumAge)")
        }
    }
}
