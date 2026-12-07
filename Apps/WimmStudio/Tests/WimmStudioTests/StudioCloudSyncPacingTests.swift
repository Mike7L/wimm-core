import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

private actor PacedSyncService: StudioSyncService {
    var syncs: [Bool] = []
    var failure: Error?
    var ledgerUnusable = false
    /// The ledger's revision; `bump` is a pass that changed an entry.
    var revision: UInt64 = 1
    var builds = 0
    var uploads = 0
    /// Quick pulls wait in "CloudKit" until released.
    var holdsQuickPulls = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func configure(failure: Error?, ledgerUnusable: Bool) {
        self.failure = failure
        self.ledgerUnusable = ledgerUnusable
    }
    func bump() { revision += 1 }
    func holdQuickPulls() { holdsQuickPulls = true }
    func releaseQuickPulls() {
        holdsQuickPulls = false
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func subscribeToChanges() async {}
    func syncNow(fullScan: Bool, recentOnly: Bool) async throws -> Bool {
        syncs.append(fullScan)
        if recentOnly, holdsQuickPulls { await withCheckedContinuation { held.append($0) } }
        if let failure { throw failure }
        return false
    }
    func enqueueNewRecording(_ recordingURL: URL) async throws -> SyncRecordingID { SyncRecordingID() }
    func uploadPending() async throws { uploads += 1 }
    func drainFreshlyDownloaded() async -> [URL] { [] }
    func noteCloudStates() async -> NoteCloudStates { builds += 1; return .empty }
    func noteCloudStates(unlessAt known: UInt64?) async -> (states: NoteCloudStates, revision: UInt64)? {
        if known == revision { return nil }
        builds += 1
        return (.empty, revision)
    }
    func isLedgerUnusable() async -> Bool { ledgerUnusable }
}

private struct DiskFull: LocalizedError { var errorDescription: String? { "No space left on device" } }

final class StudioCloudSyncPacingTests: XCTestCase {
    /// A ledger that cannot be written stays so until relaunch: the timer
    /// slows down instead of failing every 15 s for days.
    @MainActor func testAnUnusableLedgerBacksOffUpToTheFullPassInterval() {
        let delays = (0...9).map { StudioCloudSync.pollDelay(afterLedgerFailures: $0) }
        XCTAssertEqual(delays, [15, 30, 60, 120, 240, 480, 960, 1800, 1800, 1800])
        XCTAssertEqual(StudioCloudSync.pollDelay(afterLedgerFailures: 1_000), StudioCloudSync.fullScanInterval)
        let logged = (0...20).filter { StudioCloudSync.shouldLogLedgerFailure(after: $0) }
        XCTAssertEqual(logged, [0, 1, 2, 4, 8, 16])
    }

    @MainActor func testOnlyLedgerFailuresCountAndASuccessResetsThem() async {
        let service = PacedSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await service.configure(failure: DiskFull(), ledgerUnusable: true)
        await sync.sync(fullScan: false)
        await sync.sync(fullScan: false)
        XCTAssertEqual(sync.ledgerFailures, 2)
        XCTAssertEqual(sync.pollDelay, 60)
        XCTAssertEqual(sync.lastError, "No space left on device")

        // Offline or throttled is not the ledger: the next poll comes as usual.
        await service.configure(failure: DiskFull(), ledgerUnusable: false)
        await sync.sync(fullScan: false)
        XCTAssertEqual(sync.ledgerFailures, 0)
        XCTAssertEqual(sync.pollDelay, StudioCloudSync.pollInterval)

        await service.configure(failure: DiskFull(), ledgerUnusable: true)
        await sync.sync(fullScan: false)
        await service.configure(failure: nil, ledgerUnusable: false)
        await sync.sync(fullScan: false)
        XCTAssertEqual(sync.ledgerFailures, 0)
        XCTAssertNil(sync.lastError)
    }

    /// A quiet poll changed no ledger entry: the badges are not rebuilt.
    @MainActor func testBadgesAreRebuiltOnlyWhenTheLedgerMoved() async {
        let service = PacedSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.sync(fullScan: false)
        await sync.sync(fullScan: false)
        await sync.flushUploads()
        var builds = await service.builds
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(sync.cloudStates, NoteCloudStates.empty)

        await service.bump()
        await sync.sync(fullScan: false)
        builds = await service.builds
        XCTAssertEqual(builds, 2)
        await sync.flushUploads()
        builds = await service.builds
        XCTAssertEqual(builds, 2)
    }

    /// The launch pass waits a moment; a note saved meanwhile goes up at once.
    @MainActor func testTheLaunchPassWaitsWhileASavedNoteGoesUpAtOnce() async throws {
        let service = PacedSyncService()
        let sync = StudioCloudSync(service: service, uploadDelay: .milliseconds(10), onRemoteChanges: {},
                                   launchDelay: .milliseconds(600))
        sync.start()
        defer { sync.stop() }
        sync.noteChanged(URL(fileURLWithPath: "/tmp/Wimm_saved.m4a"))
        try await Task.sleep(for: .milliseconds(200))
        var syncs = await service.syncs
        let uploads = await service.uploads
        XCTAssertEqual(syncs, [], "no pass in the first moments after launch")
        XCTAssertEqual(uploads, 1, "a saved note does not wait for the launch pass")

        let deadline = Date().addingTimeInterval(5)
        while syncs.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            syncs = await service.syncs
        }
        XCTAssertEqual(syncs.first, true, "the launch pass is the full one")
    }

    /// A push's pull still running when the launch pass is due: the launch
    /// pass follows it instead of waiting for the next full pass in 30 min.
    @MainActor func testAPullRunningWhenTheLaunchPassIsDueDoesNotSwallowIt() async throws {
        let service = PacedSyncService()
        await service.holdQuickPulls()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {}, launchDelay: .milliseconds(100))
        sync.start()
        defer { sync.stop() }
        let pull = Task { await sync.sync(fullScan: false, recentOnly: true) }
        while !sync.isSyncing { await Task.yield() }
        try await Task.sleep(for: .milliseconds(800))
        var syncs = await service.syncs
        XCTAssertEqual(syncs, [false], "the launch pass waits behind the pull")

        await service.releaseQuickPulls()
        _ = await pull.value
        syncs = await service.syncs
        XCTAssertEqual(syncs, [false, true], "and runs right after it")
        XCTAssertFalse(sync.isSyncing)
    }

    /// Full passes asked for behind one pull run once, not once each.
    @MainActor func testFullPassesAskedBehindAPullRunOnce() async {
        let service = PacedSyncService()
        await service.holdQuickPulls()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        let pull = Task { await sync.sync(fullScan: false, recentOnly: true) }
        while !sync.isSyncing { await Task.yield() }
        let first = await sync.sync(fullScan: true)
        let second = await sync.sync(fullScan: true)
        XCTAssertFalse(first)
        XCTAssertFalse(second)
        await service.releaseQuickPulls()
        _ = await pull.value
        let syncs = await service.syncs
        XCTAssertEqual(syncs, [false, true])
    }
}
