import XCTest
@testable import WimmStudio

final class StudioLaunchModeTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "StudioLaunchModeTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testNothingStoredStartsTheFullStudio() {
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: [], stored: nil), .full)
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: [], stored: "something else"), .full)
    }

    func testTheStoredModeIsKeptAcrossLaunches() {
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: [], stored: "light"), .light)
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: [], stored: "full"), .full)
    }

    func testAnArgumentWinsOverTheStoredMode() {
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: ["--hud"], stored: "full"), .light)
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: ["--full"], stored: "light"), .full)
        XCTAssertEqual(StudioLaunchMode.resolve(arguments: ["--hud", "--full"], stored: nil), .full)
    }

    func testTheNoteToOpenIsReadOnce() {
        let note = URL(fileURLWithPath: "/tmp/Recordings/Wimm_2026-12-01_10-00-00_AAAA.aac")
        StudioLaunchMode.store(.full, openNote: note, in: defaults)
        XCTAssertEqual(defaults.string(forKey: StudioLaunchMode.defaultsKey), "full")
        XCTAssertEqual(StudioLaunchMode.takePendingNote(from: defaults), note)
        XCTAssertNil(StudioLaunchMode.takePendingNote(from: defaults))
    }

    func testSwitchingWithoutANoteClearsAnOlderOne() {
        StudioLaunchMode.store(.full, openNote: URL(fileURLWithPath: "/tmp/a.txt"), in: defaults)
        StudioLaunchMode.store(.light, openNote: nil, in: defaults)
        XCTAssertEqual(defaults.string(forKey: StudioLaunchMode.defaultsKey), "light")
        XCTAssertNil(StudioLaunchMode.takePendingNote(from: defaults))
    }
}
