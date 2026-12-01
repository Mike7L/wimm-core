import XCTest
import CloudKit
import WimmDomain
@testable import WimmInfrastructure

/// Step 1 of `docs/Sync_Originals_Low_Priority_Plan_2026-11-26.md`: a pass
/// that stops offline is retried when the network returns, failed uploads do
/// not burn the whole queue, dead ledger entries stop retrying, and every
/// transfer is logged without file names.
final class CloudSyncPassReliabilityTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-sync-pass-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
    }

    override func tearDown() {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    private func store() -> SyncStateStore {
        SyncStateStore(stateURL: base.appendingPathComponent("sync-state.json"))
    }

    private func note(_ name: String) throws -> URL {
        let url = FileStore.recordingsDirectory().appendingPathComponent(name)
        try Data("text of an invented note".utf8).write(to: url)
        return url
    }

    // MARK: - Network return

    func testGateRunsOnlyWhenTheNetworkComesBackAndNeverInABurst() {
        var gate = SyncNetworkRetryGate()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // The state at start is not a return, nor is an update while online.
        XCTAssertNil(gate.pathChanged(satisfied: true, now: t0))
        XCTAssertNil(gate.pathChanged(satisfied: true, now: t0.addingTimeInterval(1)))
        XCTAssertNil(gate.pathChanged(satisfied: false, now: t0.addingTimeInterval(2)))
        XCTAssertEqual(gate.pathChanged(satisfied: true, now: t0.addingTimeInterval(3)), SyncNetworkRetry.settleDelay)
        // A flap before the scheduled run does not schedule a second one.
        XCTAssertNil(gate.pathChanged(satisfied: false, now: t0.addingTimeInterval(4)))
        XCTAssertNil(gate.pathChanged(satisfied: true, now: t0.addingTimeInterval(5)))
        gate.ran(at: t0.addingTimeInterval(6))
        // The next return within a minute waits out the gap.
        XCTAssertNil(gate.pathChanged(satisfied: false, now: t0.addingTimeInterval(10)))
        let delay = gate.pathChanged(satisfied: true, now: t0.addingTimeInterval(16))
        XCTAssertEqual(delay ?? 0, SyncNetworkRetryGate.minimumGap - 10, accuracy: 0.001)
    }

    func testOfflineDownloadAsksForARetryAndAWorkingPassClearsIt() async throws {
        let transport = ScriptedTransport()
        transport.summariesError = CKError(.networkUnavailable)
        let service = CloudRecordingSyncService(stateStore: store(), transport: transport)
        _ = try? await service.downloadRemoteChanges()
        var awaiting = await service.isAwaitingNetwork()
        XCTAssertTrue(awaiting)
        transport.summariesError = nil
        _ = try await service.downloadRemoteChanges()
        awaiting = await service.isAwaitingNetwork()
        XCTAssertFalse(awaiting)
    }

    /// A throttle is not fixed by the network's return: no retry is asked.
    func testThrottledDownloadDoesNotAskForANetworkRetry() async throws {
        let transport = ScriptedTransport()
        transport.summariesError = CKError(.requestRateLimited)
        let service = CloudRecordingSyncService(stateStore: store(), transport: transport)
        _ = try? await service.downloadRemoteChanges()
        let awaiting = await service.isAwaitingNetwork()
        XCTAssertFalse(awaiting)
    }

    /// 2026-11-26: the Mac slept with the lid closed for two hours (dark
    /// wakes of 2–41 s, no network); the iPhone note's push came in one of
    /// them and every pass failed offline. The first pass after waking must
    /// still see a note uploaded long before it — even the quick
    /// `recentOnly` one a push starts — because a failed pass never moves
    /// the boundary and the quick window reaches back from that boundary,
    /// not from now.
    func testQuickPassAfterLongOutageStillReachesNotesUploadedDuringIt() async throws {
        let lastGoodSync = Date().addingTimeInterval(-2 * 3600)
        let stateStore = store()
        try await stateStore.updateLastSyncAt(lastGoodSync)
        let transport = ScriptedTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)

        transport.summariesError = CKError(.networkUnavailable)
        for _ in 0..<3 { _ = try? await service.downloadRemoteChanges(recentOnly: true) }
        let boundary = await stateStore.snapshot().lastSyncAt
        XCTAssertEqual(boundary?.timeIntervalSince1970 ?? 0, lastGoodSync.timeIntervalSince1970, accuracy: 0.001)

        transport.summariesError = nil
        _ = try await service.downloadRemoteChanges(recentOnly: true)
        let uploadedDuringOutage = lastGoodSync.addingTimeInterval(60)
        let since = try XCTUnwrap(transport.sinceAsked.last ?? nil)
        XCTAssertLessThan(since, uploadedDuringOutage)
        let moved = await stateStore.snapshot().lastSyncAt
        XCTAssertGreaterThan(moved ?? .distantPast, lastGoodSync)
    }

    // MARK: - Upload pass

    func testOfflineUploadStopsAtTheFirstNoteAndAsksForARetry() async throws {
        let stateStore = store()
        let transport = ScriptedTransport()
        transport.uploadError = CKError(.networkUnavailable)
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        for index in 0..<3 {
            _ = try await service.enqueueNewRecording(try note("Wimm_2026-11-26_09-0\(index)-00.txt"))
        }
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1)
        var awaiting = await service.isAwaitingNetwork()
        XCTAssertTrue(awaiting)

        transport.uploadError = nil
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 4)
        awaiting = await service.isAwaitingNetwork()
        XCTAssertFalse(awaiting)
        let left = await stateStore.entries(with: [.pendingUpload, .failed])
        XCTAssertTrue(left.isEmpty)
    }

    /// iPhone 2026-11-26: eight entries whose file left before reaching
    /// iCloud were rebuilt and failed on every pass (retry 128). Now the
    /// failure is recorded once, the entry stays for `sync prune-failed`,
    /// and it is sent again only when its file is back.
    func testEntryWhoseFileIsGoneBeforeUploadIsNotRetriedEachPass() async throws {
        let stateStore = store()
        let url = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2026-11-20_10-00-00.txt")
        let id = SyncRecordingID()
        try await stateStore.enqueueUpload(syncId: id, localURL: url)
        let transport = ScriptedTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        for _ in 0..<3 { try await service.uploadPending() }
        let entry = await stateStore.entry(for: id)
        XCTAssertEqual(entry?.status, .failed)
        XCTAssertEqual(entry?.retryCount, 1)
        XCTAssertEqual(transport.uploads, 0)

        try Data("back".utf8).write(to: url)
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1)
        let sent = await stateStore.entry(for: id)
        XCTAssertEqual(sent?.status, .uploaded)
    }

    // MARK: - Transfer log

    func testTransferLineNamesWhatMovedWithoutFileNames() {
        let id = SyncRecordingID(rawValue: "ABC-123")
        let line = CloudRecordingSyncService.transferLine(
            "downloaded", syncId: id,
            files: [(.primary, 2_750_000), (.metadata, 4_000)],
            skipped: 1, seconds: 3.24, extra: "lag=245"
        )
        XCTAssertEqual(line, "[CloudSync] downloaded ABC-123 sent=sidecar+original files=2 bytes=2754000 skipped=1 seconds=3.2 lag=245")
        let sidecarOnly = CloudRecordingSyncService.transferLine(
            "uploaded", syncId: id, files: [(.metadata, 900)], skipped: 1, seconds: 0.4, extra: "update"
        )
        XCTAssertEqual(sidecarOnly, "[CloudSync] uploaded ABC-123 sent=sidecar files=1 bytes=900 skipped=1 seconds=0.4 update")
    }

    func testUploadReportsWhatTheTransportSent() async throws {
        let stateStore = store()
        let transport = ScriptedTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        _ = try await service.enqueueNewRecording(try note("Wimm_2026-11-26_10-00-00.txt"))
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1)
        XCTAssertEqual(Set(transport.lastSentRoles), [.primary, .metadata])
    }

    // MARK: - "record to insert already exists"

    func testAlreadyExistsIsRecognized() {
        XCTAssertTrue(CloudKitRecordingSyncTransport.isAlreadyInCloud(CKError(.serverRecordChanged)))
        XCTAssertFalse(CloudKitRecordingSyncTransport.isAlreadyInCloud(CKError(.networkFailure)))
    }

    /// The retry saves over the record read back from the cloud: the audio
    /// it already holds is not sent again, only what changed.
    func testRetryOverTheCloudCopySendsOnlyChangedFiles() throws {
        let url = try note("Wimm_2026-11-26_11-00-00.m4a")
        let bundle = try RecordingBundleBuilder(originDeviceId: "test").build(for: url, assignSyncID: true)
        let recordID = CKRecord.ID(recordName: bundle.manifest.syncId.rawValue)

        let fresh = CKRecord(recordType: "RecordingBundle", recordID: recordID)
        let firstTry = try CloudKitRecordingSyncTransport.fill(fresh, with: bundle, existing: nil)
        XCTAssertEqual(Set(firstTry.map(\.role)), [.primary, .metadata])

        // What the fetch after "already exists" returns: the same files.
        let current = CKRecord(recordType: "RecordingBundle", recordID: recordID)
        _ = try CloudKitRecordingSyncTransport.fill(current, with: bundle, existing: nil)
        let retry = CKRecord(recordType: "RecordingBundle", recordID: recordID)
        for key in CloudKitRecordingSyncTransport.bookkeepingKeys { retry[key] = current[key] }
        let sent = try CloudKitRecordingSyncTransport.fill(retry, with: bundle, existing: retry)
        XCTAssertEqual(sent.map(\.role), [.metadata])
    }

    // MARK: - Sync pass CPU hygiene

    /// When a ledger entry's primary file exists and is not a derived preview image,
    /// `resolveLedgerFile` must not trigger the lazy directory index scan.
    func testResolveLedgerFileSkipsDirectoryIndexWhenPrimaryFileExists() throws {
        let url = try note("Wimm_2026-12-01_17-45-00.aac")
        let entry = RecordingSyncEntry(
            syncId: SyncRecordingID(),
            localRelativePath: FileStore.relativePath(for: url),
            status: .uploaded,
            cloudChangeTag: "tag"
        )
        var indexLookups = 0
        let result = CloudRecordingSyncService.resolveLedgerFile(entry, at: url) {
            indexLookups += 1
            return url
        }
        XCTAssertEqual(result, .present)
        XCTAssertEqual(indexLookups, 0)

        // Missing file still consults the index to find a moved/renamed note.
        let missing = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2026-12-01_17-45-00_missing.aac")
        let missingResult = CloudRecordingSyncService.resolveLedgerFile(entry, at: missing) {
            indexLookups += 1
            return url
        }
        XCTAssertEqual(missingResult, .moved(url))
        XCTAssertEqual(indexLookups, 1)
    }

    /// Quick `recentOnly` polls skip the full-library local-change scan; incremental
    /// passes (`recentOnly: false`) still detect and upload external local edits.
    func testRecentOnlySyncNowSkipsFullLocalChangeScan() async throws {
        let stateStore = store()
        let transport = ScriptedTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        let url = try note("Wimm_2026-12-01_17-46-00.txt")
        let id = try await service.enqueueNewRecording(url)
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1)

        // Edit the note locally after it was uploaded (past the 1 s mtime floor).
        let later = Date().addingTimeInterval(5)
        try Data("updated".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: url.path)

        // Quick poll does not scan every ledger entry on disk.
        _ = try await service.syncNow(fullScan: false, recentOnly: true)
        XCTAssertEqual(transport.uploads, 1)
        let afterQuick = await stateStore.entry(for: id)
        XCTAssertEqual(afterQuick?.status, .uploaded)

        // Incremental pass picks up the local edit and uploads it.
        _ = try await service.syncNow(fullScan: false, recentOnly: false)
        XCTAssertEqual(transport.uploads, 2)
    }
}

private final class ScriptedTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _summariesError: Error?
    private var _uploadError: Error?
    private var _uploads = 0
    private var _sinceAsked: [Date?] = []
    private var _lastSentRoles: [RecordingBundleFileRole] = []

    var summariesError: Error? {
        get { lock.withLock { _summariesError } }
        set { lock.withLock { _summariesError = newValue } }
    }
    var uploadError: Error? {
        get { lock.withLock { _uploadError } }
        set { lock.withLock { _uploadError = newValue } }
    }
    var uploads: Int { lock.withLock { _uploads } }
    var sinceAsked: [Date?] { lock.withLock { _sinceAsked } }
    var lastSentRoles: [RecordingBundleFileRole] { lock.withLock { _lastSentRoles } }

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        try await uploadReporting(bundle: bundle).changeTag
    }

    func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult {
        let error: Error? = lock.withLock {
            _uploads += 1
            return _uploadError
        }
        if let error { throw error }
        let sent = bundle.files.map(\.descriptor)
        lock.withLock { _lastSentRoles = sent.map(\.role) }
        return RecordingUploadResult(changeTag: "tag", sent: sent, skipped: 0)
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        let error: Error? = lock.withLock {
            _sinceAsked.append(since)
            return _summariesError
        }
        if let error { throw error }
        return []
    }

    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        throw RecordingSyncError.invalidCloudPayload("no records")
    }

    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {}
}
