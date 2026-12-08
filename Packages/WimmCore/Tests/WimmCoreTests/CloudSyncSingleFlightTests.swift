import XCTest
import CloudKit
import WimmDomain
@testable import WimmInfrastructure

/// Passes on the shared sync actor run one at a time, the note being
/// recorded never goes up while it grows, and a CloudKit retry-after is
/// respected (iPhone logs 2026-12-06).
final class CloudSyncSingleFlightTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-sync-single-flight-tests-" + UUID().uuidString, isDirectory: true)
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

    // MARK: - Recording in progress

    func testNoteBeingRecordedStaysQueuedUntilItIsFinished() async throws {
        let stateStore = store()
        let transport = SlowTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        let live = try note("Wimm_2026-12-06_15-36-12.txt")
        let other = try note("Wimm_2026-12-06_15-30-00.txt")
        CaptureInProgress.insert(live)
        defer { CaptureInProgress.remove(live) }
        let liveID = try await service.enqueueNewRecording(live)
        _ = try await service.enqueueNewRecording(other)

        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1, "the rest of the queue still goes up")
        let waiting = await stateStore.entry(for: liveID)
        XCTAssertEqual(waiting?.status, .pendingUpload)

        CaptureInProgress.remove(live)
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 2)
        let sent = await stateStore.entry(for: liveID)
        XCTAssertEqual(sent?.status, .uploaded)
    }

    func testCatchUpLeavesTheNoteBeingRecordedForItsFinish() async throws {
        let service = CloudRecordingSyncService(stateStore: store(), transport: SlowTransport())
        let live = try note("Wimm_2026-12-06_15-36-12.txt")
        CaptureInProgress.insert(live)
        let skipped = await service.enqueueUntracked()
        XCTAssertEqual(skipped, 0)
        CaptureInProgress.remove(live)
        let queued = await service.enqueueUntracked()
        XCTAssertEqual(queued, 1)
    }

    // MARK: - One pass at a time

    func testOverlappingUploadCallsSendEachNoteOnce() async throws {
        let transport = SlowTransport()
        let service = CloudRecordingSyncService(stateStore: store(), transport: transport)
        for index in 0..<3 {
            _ = try await service.enqueueNewRecording(try note("Wimm_2026-12-06_20-3\(index)-00.txt"))
        }
        async let first: Void = service.uploadPending()
        async let second: Void = service.uploadPending()
        async let third: Void = service.uploadPending()
        _ = try await (first, second, third)
        XCTAssertEqual(transport.uploads, 3)
        XCTAssertEqual(transport.maxConcurrentUploads, 1)
    }

    func testOverlappingSyncCallsRunOnePassAfterAnother() async throws {
        let stateStore = store()
        try await stateStore.updateLastSyncAt(Date().addingTimeInterval(-3600))
        let transport = SlowTransport()
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)
        let first = Task { try await service.syncNow() }
        try await Task.sleep(nanoseconds: 10_000_000)
        async let second = service.syncNow()
        async let third = service.syncNow(fullScan: true)
        _ = try await (first.value, second, third)
        XCTAssertEqual(transport.maxConcurrentFetches, 1)
        // The first caller's incremental pass, then one follow-up for both that
        // came meanwhile, doing what all of them asked (the full scan: `since` nil).
        XCTAssertEqual(transport.sinceAsked.count, 2)
        XCTAssertNotNil(transport.sinceAsked.first ?? nil)
        XCTAssertNil(transport.sinceAsked.last ?? nil)
    }

    func testMergedRequestDoesWhatEveryCallerAsked() {
        typealias Request = CloudRecordingSyncService.SyncRequest
        let quick = Request(fullScan: false, recentOnly: true)
        let normal = Request(fullScan: false, recentOnly: false)
        let full = Request(fullScan: true, recentOnly: false)
        XCTAssertEqual(quick.merged(with: quick), quick)
        XCTAssertEqual(quick.merged(with: normal), normal)
        XCTAssertEqual(normal.merged(with: full), full)
        XCTAssertEqual(quick.merged(with: full), full)
    }

    // MARK: - Retry-after

    func testUploadsRestForTheTimeCloudKitAskedFor() async throws {
        let transport = SlowTransport()
        transport.uploadError = CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 60.0)])
        let service = CloudRecordingSyncService(stateStore: store(), transport: transport)
        _ = try await service.enqueueNewRecording(try note("Wimm_2026-12-06_20-32-25.txt"))
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1)
        transport.uploadError = nil
        try await service.uploadPending()
        XCTAssertEqual(transport.uploads, 1, "nothing is sent before the retry-after has passed")
    }

    func testRetryAfterIsReadOnlyWhenCloudKitNamesOne() {
        XCTAssertNil(CloudRecordingSyncService.retryAfter(CKError(.serviceUnavailable)))
        XCTAssertEqual(CloudRecordingSyncService.retryAfter(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 3.0)])), 3)
        XCTAssertEqual(CloudRecordingSyncService.retryAfter(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 86_400.0)])), 3600)
    }
}

/// Uploads and change listings take a moment, so overlapping calls overlap.
private final class SlowTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _uploadError: Error?
    private var _uploads = 0
    private var _uploadsInFlight = 0
    private var _maxConcurrentUploads = 0
    private var _fetchesInFlight = 0
    private var _maxConcurrentFetches = 0
    private var _sinceAsked: [Date?] = []

    var uploadError: Error? {
        get { lock.withLock { _uploadError } }
        set { lock.withLock { _uploadError = newValue } }
    }
    var uploads: Int { lock.withLock { _uploads } }
    var maxConcurrentUploads: Int { lock.withLock { _maxConcurrentUploads } }
    var maxConcurrentFetches: Int { lock.withLock { _maxConcurrentFetches } }
    var sinceAsked: [Date?] { lock.withLock { _sinceAsked } }

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        try await uploadReporting(bundle: bundle).changeTag
    }

    func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult {
        let error: Error? = lock.withLock {
            _uploads += 1
            _uploadsInFlight += 1
            _maxConcurrentUploads = max(_maxConcurrentUploads, _uploadsInFlight)
            return _uploadError
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        lock.withLock { _uploadsInFlight -= 1 }
        if let error { throw error }
        return RecordingUploadResult(changeTag: "tag", sent: bundle.files.map(\.descriptor), skipped: 0)
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        lock.withLock {
            _sinceAsked.append(since)
            _fetchesInFlight += 1
            _maxConcurrentFetches = max(_maxConcurrentFetches, _fetchesInFlight)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        lock.withLock { _fetchesInFlight -= 1 }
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
