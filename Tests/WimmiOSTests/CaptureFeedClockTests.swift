import XCTest
@testable import WimmiOSApp

final class CaptureFeedClockTests: XCTestCase {
    /// The first note began 4 s after the screen opened (AirPods refused the
    /// recorder, then the iPhone mic took over): its row reads 00:00, not a
    /// standing "00:04".
    func testFeedTimesCountFromTheFirstNotesStart() {
        let opened = Date(timeIntervalSince1970: 1_000)
        let started = opened.addingTimeInterval(4)
        XCTAssertEqual(SketchCaptureView.feedClockStart(
            screenOpened: opened, noteStarted: started, isFirstNote: true), started)
    }

    /// A later note keeps the session's clock: finished rows keep their times.
    func testLaterNotesKeepTheSessionClock() {
        let opened = Date(timeIntervalSince1970: 1_000)
        let started = opened.addingTimeInterval(90)
        XCTAssertEqual(SketchCaptureView.feedClockStart(
            screenOpened: opened, noteStarted: started, isFirstNote: false), opened)
    }
}
