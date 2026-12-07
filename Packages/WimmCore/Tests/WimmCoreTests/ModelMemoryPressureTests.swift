import XCTest
@testable import WimmInfrastructure

/// Critical memory pressure unloads idle models, but not Parakeet on the Mac: it returned
/// about 20 MB and the next recording's live text then waited for a reload.
final class ModelMemoryPressureTests: XCTestCase {
    private actor Releases {
        var ids: [String] = []
        func add(_ id: String) { ids.append(id) }
    }

    #if os(macOS)
    func testPressureKeepsParakeetOnTheMacWithOrWithoutALiveSession() {
        XCTAssertEqual(LocalModelResources.pressureProtectedPrefix(liveSession: false), "parakeet:")
        XCTAssertEqual(LocalModelResources.pressureProtectedPrefix(liveSession: true), "parakeet:")
    }
    #endif

    func testPressureUnloadsEveryOtherModelAndNamesEachOne() async {
        let registry = IdleModelRegistry(automaticallyTrim: false)
        let releases = Releases()
        for id in ["parakeet:ultra", "tera", "diarizer", "owner-voice"] {
            await registry.record(id) { await releases.add(id) }
        }

        let unloaded = await registry.evict(force: true, protectedPrefix: "parakeet:", reason: "memory pressure")

        XCTAssertEqual(unloaded, ["diarizer", "owner-voice", "tera"], "one id per event-log line, in a stable order")
        let released = await releases.ids, kept = await registry.ids
        XCTAssertEqual(released, unloaded)
        XCTAssertEqual(kept, ["parakeet:ultra"])
    }

    func testAnExplicitForcedReleaseStillUnloadsParakeet() async {
        // `wimm-cli profile-models` measures a reload this way; only pressure keeps the model.
        let registry = IdleModelRegistry(automaticallyTrim: false)
        await registry.record("parakeet:ultra") {}
        let unloaded = await registry.evict(force: true)
        XCTAssertEqual(unloaded, ["parakeet:ultra"])
        let kept = await registry.ids
        XCTAssertTrue(kept.isEmpty)
    }

    func testNothingIdleMeansNothingUnloaded() async {
        let registry = IdleModelRegistry(idleSeconds: 300, automaticallyTrim: false)
        await registry.record("diarizer") {}
        let unloaded = await registry.evict(force: false)
        XCTAssertTrue(unloaded.isEmpty)
    }
}
