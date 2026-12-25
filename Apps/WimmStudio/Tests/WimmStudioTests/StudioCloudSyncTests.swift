import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

private actor FakeSyncService: StudioSyncService {
    func subscribeToChanges() async {}
    var syncs: [Bool] = []
    var recentOnlyFlags: [Bool] = []
    var enqueued: [URL] = []
    var uploads = 0
    var applyRemoteChanges = false
    var failure: Error?
    var holdSync = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func configure(applyRemoteChanges: Bool = false, failure: Error? = nil, holdSync: Bool = false) {
        self.applyRemoteChanges = applyRemoteChanges; self.failure = failure; self.holdSync = holdSync
    }
    func release() { held.forEach { $0.resume() }; held.removeAll(); holdSync = false }

    func syncNow(fullScan: Bool, recentOnly: Bool) async throws -> Bool {
        syncs.append(fullScan); recentOnlyFlags.append(recentOnly)
        if holdSync { await withCheckedContinuation { held.append($0) } }
        if let failure { throw failure }
        return applyRemoteChanges
    }
    func enqueueNewRecording(_ recordingURL: URL) async throws { enqueued.append(recordingURL) }
    func uploadPending() async throws { uploads += 1 }
    var downloaded: [URL] = []
    func setDownloaded(_ files: [URL]) { downloaded = files }
    func drainFreshlyDownloaded() async -> [URL] { defer { downloaded = [] }; return downloaded }
    var cloudStateReads = 0
    func noteCloudStates(unlessAt revision: UInt64?) async -> (states: NoteCloudStates, revision: UInt64)? {
        cloudStateReads += 1
        return (.empty, (revision ?? 0) + 1)
    }
    func isLedgerUnusable() async -> Bool { false }
    var awaitingNetwork = false
    func setAwaitingNetwork(_ value: Bool) { awaitingNetwork = value }
    func isAwaitingNetwork() async -> Bool { awaitingNetwork }
}

private struct Boom: LocalizedError { var errorDescription: String? { "boom" } }

final class StudioCloudSyncTests: XCTestCase {
    @MainActor func testWithoutServiceEverythingIsANoOp() async {
        let sync = StudioCloudSync(service: nil, onRemoteChanges: { XCTFail("no service, no reload") })
        XCTAssertFalse(sync.isAvailable)
        let applied = await sync.sync(fullScan: true)
        XCTAssertFalse(applied)
        sync.noteChanged(URL(fileURLWithPath: "/tmp/x.txt"))
        sync.start()
        await sync.activate()
        XCTAssertNil(sync.lastSyncAt)
    }

    /// The network came back: a pass runs only if the last one stopped offline.
    @MainActor func testNetworkReturnRetriesOnlyAPassThatStoppedOffline() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.networkReturned()
        var syncs = await service.syncs
        XCTAssertEqual(syncs, [])
        await service.setAwaitingNetwork(true)
        await sync.networkReturned()
        syncs = await service.syncs
        XCTAssertEqual(syncs, [false])
    }

    @MainActor func testReloadsLibraryOnlyWhenRemoteChangesWereApplied() async {
        let service = FakeSyncService()
        var reloads = 0
        let sync = StudioCloudSync(service: service, onRemoteChanges: { reloads += 1 })
        await service.configure(applyRemoteChanges: false)
        let first = await sync.sync(fullScan: false)
        XCTAssertFalse(first)
        XCTAssertEqual(reloads, 0)
        await service.configure(applyRemoteChanges: true)
        let second = await sync.sync(fullScan: true)
        XCTAssertTrue(second)
        XCTAssertEqual(reloads, 1)
        let syncs = await service.syncs
        XCTAssertEqual(syncs, [false, true])
        XCTAssertNotNil(sync.lastSyncAt)
        XCTAssertNil(sync.lastError)
    }

    @MainActor func testFailureIsReportedAndDoesNotReload() async {
        let service = FakeSyncService()
        await service.configure(applyRemoteChanges: true, failure: Boom())
        let sync = StudioCloudSync(service: service, onRemoteChanges: { XCTFail("failed pass must not reload") })
        let applied = await sync.sync(fullScan: true)
        XCTAssertFalse(applied)
        XCTAssertEqual(sync.lastError, "boom")
        XCTAssertNil(sync.lastSyncAt)
        // A later good pass clears the error.
        await service.configure(applyRemoteChanges: false)
        await sync.sync(fullScan: true)
        XCTAssertNil(sync.lastError)
        XCTAssertNotNil(sync.lastSyncAt)
    }

    @MainActor func testPassesNeverOverlap() async {
        let service = FakeSyncService()
        await service.configure(holdSync: true)
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        let running = Task { await sync.sync(fullScan: true) }
        while !sync.isSyncing { await Task.yield() }
        let overlapping = await sync.sync(fullScan: true)
        XCTAssertFalse(overlapping)
        await service.release()
        _ = await running.value
        let syncs = await service.syncs
        XCTAssertEqual(syncs.count, 1)
        XCTAssertFalse(sync.isSyncing)
    }

    @MainActor func testSyncButtonPullsNewestFirstThenEverything() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.syncRequested()
        let syncs = await service.syncs
        let recent = await service.recentOnlyFlags
        XCTAssertEqual(syncs, [false, true])
        XCTAssertEqual(recent, [true, false])
    }

    @MainActor func testSyncButtonMidPassQueuesAQuickPull() async {
        let service = FakeSyncService()
        await service.configure(holdSync: true)
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        let running = Task { await sync.sync(fullScan: true) }
        while !sync.isSyncing { await Task.yield() }
        await sync.syncRequested()
        await service.release()
        _ = await running.value
        let syncs = await service.syncs
        let recent = await service.recentOnlyFlags
        XCTAssertEqual(syncs, [true, false])
        XCTAssertEqual(recent, [false, true])
        XCTAssertFalse(sync.isSyncing)
    }

    @MainActor func testActivationRespectsMinimumGap() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.activate()
        await sync.activate()
        let syncs = await service.syncs
        XCTAssertEqual(syncs, [false], "second activation inside the gap must not sync")
    }

    @MainActor func testSavedNotesAreBatchedIntoOneUpload() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, uploadDelay: .milliseconds(30), onRemoteChanges: {})
        let a = URL(fileURLWithPath: "/tmp/a.m4a"), b = URL(fileURLWithPath: "/tmp/b.txt")
        // A recording reports twice (audio durable, then final text).
        sync.noteChanged(a); sync.noteChanged(a); sync.noteChanged(b)
        try? await Task.sleep(for: .milliseconds(300))
        let enqueued = await service.enqueued
        let uploads = await service.uploads
        XCTAssertEqual(Set(enqueued), [a, b])
        XCTAssertEqual(enqueued.count, 2)
        XCTAssertEqual(uploads, 1)
    }

    @MainActor func testFlushWithNothingPendingStillUploadsQueue() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.flushUploads()
        let enqueued = await service.enqueued
        let uploads = await service.uploads
        XCTAssertTrue(enqueued.isEmpty)
        XCTAssertEqual(uploads, 1)
    }

    /// The badges are read after every pass and upload, by default.
    @MainActor func testCloudStatesAreTrackedByDefault() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {})
        await sync.sync(fullScan: false)
        await sync.flushUploads()
        let reads = await service.cloudStateReads
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(sync.cloudStates, NoteCloudStates.empty)
    }

    /// Light mode has no note list: the ledger is never walked for badges.
    @MainActor func testCloudStatesAreNotReadWhenNotTracked() async {
        let service = FakeSyncService()
        let sync = StudioCloudSync(service: service, onRemoteChanges: {}, tracksCloudStates: false)
        await sync.refreshCloudStates()
        await sync.sync(fullScan: true)
        await sync.flushUploads()
        let reads = await service.cloudStateReads
        let syncs = await service.syncs
        XCTAssertEqual(reads, 0)
        XCTAssertNil(sync.cloudStates)
        XCTAssertEqual(syncs, [true], "sync itself still runs")
    }

    @MainActor func testDownloadedNotesAreHandedOnOnce() async {
        let service = FakeSyncService()
        let note = URL(fileURLWithPath: "/tmp/Wimm_2026-11-19_10-23-44_4ED0C306.m4a")
        await service.setDownloaded([note])
        var handed: [[URL]] = []
        let sync = StudioCloudSync(service: service, onRemoteChanges: {}, onDownloaded: { handed.append($0) })
        await sync.sync(fullScan: false)
        await sync.sync(fullScan: false)
        XCTAssertEqual(handed, [[note]])
    }
}
