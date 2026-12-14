import XCTest
@testable import WimmStudio

@MainActor
final class SleepPreventionTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "SleepPreventionTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testStartsDisabledByDefaultWithoutActivity() {
        var begins = 0
        var ends = 0
        let controller = SleepPrevention(
            defaults: defaults,
            beginActivity: { _ in begins += 1; return NSObject() },
            endActivity: { _ in ends += 1 }
        )

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(begins, 0)
        XCTAssertEqual(ends, 0)
    }

    func testTogglingStartsAndEndsActivityAndPersistsPreference() {
        var begins = 0
        var ends = 0
        let controller = SleepPrevention(
            defaults: defaults,
            beginActivity: { _ in begins += 1; return NSObject() },
            endActivity: { _ in ends += 1 }
        )

        controller.isEnabled = true
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0)
        XCTAssertTrue(defaults.bool(forKey: SleepPrevention.defaultsKey))

        // Setting the same value again is a no-op.
        controller.isEnabled = true
        XCTAssertEqual(begins, 1)

        controller.isEnabled = false
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 1)
        XCTAssertFalse(defaults.bool(forKey: SleepPrevention.defaultsKey))
    }

    func testRestoresEnabledStateOnInitAndReleasesOnShutdownWithoutClearingPreference() {
        defaults.set(true, forKey: SleepPrevention.defaultsKey)

        var begins = 0
        var ends = 0
        let controller = SleepPrevention(
            defaults: defaults,
            beginActivity: { _ in begins += 1; return NSObject() },
            endActivity: { _ in ends += 1 }
        )

        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0)

        controller.shutdown()
        XCTAssertEqual(ends, 1)
        XCTAssertTrue(defaults.bool(forKey: SleepPrevention.defaultsKey))
    }
}
