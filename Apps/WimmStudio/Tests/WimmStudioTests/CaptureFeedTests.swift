import XCTest
import WimmDocumentUI

final class CaptureFeedTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func media(_ name: String, at seconds: TimeInterval) -> CaptureFeedMedia {
        CaptureFeedMedia(url: URL(fileURLWithPath: "/tmp/\(name)"), addedAt: start + seconds)
    }

    private func segment(_ text: String, at seconds: TimeInterval) -> CaptureFeedSegment {
        CaptureFeedSegment(id: UUID(), time: start + seconds, text: text)
    }

    func testMediaStandsBetweenSegmentsByTime() {
        let entries = CaptureFeed.entries(
            segments: [segment("one", at: 0), segment("two", at: 84)],
            media: [media("a.heic", at: 40)])
        XCTAssertEqual(entries.count, 3)
        guard case .text(let first) = entries[0], case .media(let group) = entries[1],
              case .text(let second) = entries[2] else { return XCTFail("\(entries)") }
        XCTAssertEqual(first.text, "one")
        XCTAssertEqual(group.items.map(\.url.lastPathComponent), ["a.heic"])
        XCTAssertEqual(second.text, "two")
    }

    func testPhotosWithNothingBetweenShareOneRow() {
        let entries = CaptureFeed.entries(
            segments: [segment("one", at: 0), segment("two", at: 100)],
            media: [media("a", at: 10), media("b", at: 20), media("c", at: 110)])
        XCTAssertEqual(entries.count, 4)
        guard case .media(let run) = entries[1], case .media(let late) = entries[3] else {
            return XCTFail("\(entries)")
        }
        XCTAssertEqual(run.items.count, 2)
        XCTAssertEqual(late.items.count, 1)
    }

    func testFourFitAndALongerRunShowsThreeAndTheRest() {
        let four = CaptureFeedGroup(items: (0..<4).map { media("\($0)", at: Double($0)) })
        XCTAssertEqual(four.shown.count, 4)
        XCTAssertEqual(four.hiddenCount, 0)
        let eight = CaptureFeedGroup(items: (0..<8).map { media("\($0)", at: Double($0)) })
        XCTAssertEqual(eight.shown.count, 3)
        XCTAssertEqual(eight.hiddenCount, 5)
    }
}

final class SilentInputTrackerTests: XCTestCase {
    func testDigitalSilenceForThreeSecondsIsSilentInput() {
        var tracker = SilentInputTracker(limitSeconds: 3)
        for _ in 0..<29 { tracker.feed(powerDb: -160, seconds: 0.1) }
        XCTAssertFalse(tracker.isSilent)
        tracker.feed(powerDb: -160, seconds: 0.2)
        XCTAssertTrue(tracker.isSilent)
    }

    func testQuietRoomIsNotSilentInputAndSoundClearsIt() {
        var tracker = SilentInputTracker(limitSeconds: 3)
        for _ in 0..<100 { tracker.feed(powerDb: -70, seconds: 0.1) }
        XCTAssertFalse(tracker.isSilent)
        for _ in 0..<40 { tracker.feed(powerDb: -160, seconds: 0.1) }
        XCTAssertTrue(tracker.isSilent)
        tracker.feed(powerDb: -60, seconds: 0.1)
        XCTAssertFalse(tracker.isSilent)
    }
}

final class MicToggleCaptureModeTests: XCTestCase {
    func testMeterLevelMatchesStudioScale() {
        // LevelMeter: sqrt(4 · RMS). −44 dBFS ≈ RMS 0.0063 → 0.16, the sound floor.
        XCTAssertEqual(MicToggleMode.level(powerDb: -44), 0.159, accuracy: 0.002)
        XCTAssertEqual(MicToggleMode.level(powerDb: -160), 0, accuracy: 0.001)
        XCTAssertEqual(MicToggleMode.level(powerDb: 0), 1)
        XCTAssertEqual(MicToggleMode.level(powerDb: .nan), 0)
    }

    func testCaptureModesWithoutAssistant() {
        func mode(recording: Bool = true, busy: Bool = false, level: CGFloat = 0,
                  speech: Bool = false, trouble: Bool = false) -> MicToggleMode {
            .capture(isRecording: recording, isBusy: busy, level: level, isSpeech: speech, inputTrouble: trouble)
        }
        XCTAssertEqual(mode(recording: false), .off)
        XCTAssertEqual(mode(busy: true), .busy)
        XCTAssertEqual(mode(), .quiet)
        XCTAssertEqual(mode(level: 0.4), .sound)
        XCTAssertEqual(mode(level: 0.4, speech: true), .speech)
        XCTAssertEqual(mode(level: 0.4, speech: true, trouble: true), .trouble)
    }
}
