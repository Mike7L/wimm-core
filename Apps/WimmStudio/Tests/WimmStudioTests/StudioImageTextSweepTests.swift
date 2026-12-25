import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioImageTextSweepTests: XCTestCase {
    func testChoosesUnreadPicturesNewestFirst() async throws {
        let library = try openTestLibrary(), now = Date()
        func add(_ ext: String, ago: TimeInterval, sidecar: [String: Any]) throws -> URL {
            let file = library.appendingPathComponent(RecordingIdentity(createdAt: now.addingTimeInterval(-ago)).fileName(extension: ext))
            try Data([0]).write(to: file)
            try putSidecar(sidecar, for: file)
            return file
        }
        let older = try add("heic", ago: 7200, sidecar: ["title": "Screenshot"])
        let newer = try add("png", ago: 3600, sidecar: ["transcription": "Фото"])
        let read = try add("heic", ago: 1800, sidecar: ["ocr": ["text": ""]])
        let swept = await StudioCatchUps.notesWithoutText("pictures")
        XCTAssertEqual(swept, [newer, older])
        let given = await StudioCatchUps.notesWithoutText("pictures", among: [read, older])
        XCTAssertEqual(given, [older])
    }

    /// The sweep waits for live text by a flag with a deadline: a preload that never ends
    /// cannot hold it back past the deadline.
    @MainActor
    func testWaitEndsAtTheDeadlineWhileStillBusy() async {
        let started = ContinuousClock.now
        await StudioImageTextCatchUp.wait(while: { true }, until: started + .milliseconds(300),
                                          poll: .milliseconds(20))
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(300))
        XCTAssertLessThan(waited, .seconds(5))
    }

    @MainActor
    func testWaitEndsWhenNoLongerBusy() async {
        var checks = 0
        let started = ContinuousClock.now
        await StudioImageTextCatchUp.wait(while: { checks += 1; return checks < 3 },
                                          until: started + .seconds(60), poll: .milliseconds(10))
        XCTAssertEqual(checks, 3)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    @MainActor
    func testWaitDoesNotWaitWhenNothingIsBusy() async {
        var checks = 0
        await StudioImageTextCatchUp.wait(while: { checks += 1; return false },
                                          until: ContinuousClock.now + .seconds(60))
        XCTAssertEqual(checks, 1)
    }
}
