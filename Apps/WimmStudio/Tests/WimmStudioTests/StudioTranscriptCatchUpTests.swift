import XCTest
import WimmDomain
import WimmInfrastructure
import WimmTranscription
@testable import WimmStudio

final class StudioTranscriptCatchUpTests: XCTestCase {
    func testDrainLeavesQueueToWorkerHoldingTheLock() async throws {
        let audio = try openTestLibrary().appendingPathComponent("Wimm_2026-11-03_15-39-38_7F0604AC.m4a")
        XCTAssertEqual(try RetranscriptionQueue.add([audio], model: ParakeetModel.ultra, reason: "test"), 1)
        // flock is per open file description, so a second open in this process conflicts too.
        let fd = open(RetranscriptionWorker.lockFile.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { flock(fd, LOCK_UN); close(fd) }

        let done = try await RetranscriptionWorker.drain()
        XCTAssertNil(done)
        XCTAssertEqual(try RetranscriptionQueue.entries().map(\.state), [.queued])
    }

    func testDrainRecordsAMissingFileAsFailed() async throws {
        let missing = try openTestLibrary().appendingPathComponent("Wimm_2026-11-03_00-00-00_DEADBEEF.m4a")
        XCTAssertEqual(try RetranscriptionQueue.add([missing, missing], model: ParakeetModel.ultra, reason: "test"), 1, "one that waits is not asked for twice")

        let done = try await RetranscriptionWorker.drain()
        XCTAssertEqual(done, 1)
        XCTAssertEqual(try RetranscriptionQueue.entries().map(\.state), [.failed])
        XCTAssertEqual(try RetranscriptionQueue.entries().first?.outcome, "recording file missing")
    }

    /// Without the earlier requests nobody knows what ran before: nothing runs, and the file stays for its repair.
    func testAnUnreadableQueueStopsTheWorkerAndStaysAsItIs() async throws {
        let audio = try openTestLibrary().appendingPathComponent("Wimm_2026-11-03_15-39-38_7F0604AC.m4a")
        let state = AgentMarkStore().directory, bad = Data("{".utf8)
        let file = state.appendingPathComponent("retranscription-queue.json")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try bad.write(to: file)
        XCTAssertThrowsError(try RetranscriptionQueue.add([audio], model: ParakeetModel.ultra, reason: "test")) { XCTAssertTrue($0 is CoreRefusal) }
        do {
            _ = try await RetranscriptionWorker.drain()
            XCTFail("must not take the queue for an empty one")
        } catch { XCTAssertTrue(error is CoreRefusal) }
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }
}
