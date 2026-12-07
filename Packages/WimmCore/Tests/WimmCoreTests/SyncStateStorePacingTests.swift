import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// The ledger as the app's timers use it: read by the first call rather than
/// at launch, a revision that moves only with entries, and a pass boundary
/// that is not written to disk by every quiet poll.
final class SyncStateStorePacingTests: XCTestCase {
    private let stamp = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporaryState() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-ledger-pacing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("state.json")
    }

    private func writeLedger(_ ids: [String], lastSyncAt: Date?, to url: URL) throws {
        var entries: [String: RecordingSyncEntry] = [:]
        for id in ids {
            entries[id] = RecordingSyncEntry(syncId: SyncRecordingID(rawValue: id), localRelativePath: "Recordings/\(id).m4a",
                                             status: .uploaded, updatedAt: stamp, cloudChangeTag: "tag", localModifiedAt: stamp)
        }
        try JSONEncoder.wimmSyncEncoder.encode(RecordingSyncState(entries: entries, lastSyncAt: lastSyncAt)).write(to: url)
    }

    func testALazyStoreReadsTheLedgerAtItsFirstCallNotWhenMade() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url, loadsLazily: true)
        // Written after the store was made: only a store that has not read yet sees it.
        try writeLedger(["a", "b"], lastSyncAt: stamp, to: url)
        let snapshot = await store.snapshot()
        XCTAssertEqual(Set(snapshot.entries.keys), ["a", "b"])
        XCTAssertEqual(snapshot.lastSyncAt, stamp)

        let eager = SyncStateStore(stateURL: try temporaryState())
        let empty = await eager.snapshot()
        XCTAssertTrue(empty.entries.isEmpty)
    }

    func testEveryCallOfALazyStoreSeesTheLedger() async throws {
        let url = try temporaryState()
        try writeLedger(["a"], lastSyncAt: stamp, to: url)
        let first = await SyncStateStore(stateURL: url, loadsLazily: true).entry(for: SyncRecordingID(rawValue: "a"))
        XCTAssertEqual(first?.status, .uploaded)
        let listed = await SyncStateStore(stateURL: url, loadsLazily: true).entries(with: [.uploaded])
        XCTAssertEqual(listed.map(\.syncId.rawValue), ["a"])

        // A write as the first call keeps what was on disk.
        let writer = SyncStateStore(stateURL: url, loadsLazily: true)
        try await writer.enqueueUpload(syncId: SyncRecordingID(rawValue: "b"), localURL: url, updatedAt: stamp)
        let reopened = await SyncStateStore(stateURL: url).snapshot()
        XCTAssertEqual(Set(reopened.entries.keys), ["a", "b"])
    }

    func testALazyStoreNeverTurnsADamagedLedgerIntoAWritableOne() async throws {
        let url = try temporaryState()
        try Data("{ not a ledger".utf8).write(to: url)
        let store = SyncStateStore(stateURL: url, loadsLazily: true)
        do {
            try await store.validatePersistence()
            XCTFail("a damaged ledger must refuse")
        } catch {}
        do {
            try await store.enqueueUpload(syncId: SyncRecordingID(rawValue: "x"), localURL: url, updatedAt: stamp)
            XCTFail("a damaged ledger must refuse writes")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), Data("{ not a ledger".utf8))
    }

    func testTheRevisionMovesWithEntriesAndNotWithTheBoundary() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url)
        let start = await store.entriesRevision()
        try await store.updateLastSyncAt(stamp)
        try await store.noteLastSyncAt(stamp.addingTimeInterval(15))
        var now = await store.entriesRevision()
        XCTAssertEqual(now, start, "a pass that only moved the boundary changes no badge")

        let id = SyncRecordingID(rawValue: "a")
        try await store.enqueueUpload(syncId: id, localURL: url, updatedAt: stamp)
        now = await store.entriesRevision()
        XCTAssertNotEqual(now, start)
        let afterEnqueue = now
        try await store.markUploaded(id, changeTag: "t", updatedAt: stamp, localModifiedAt: stamp)
        now = await store.entriesRevision()
        XCTAssertNotEqual(now, afterEnqueue)
        let afterUpload = now
        try await store.removeEntries([id])
        now = await store.entriesRevision()
        XCTAssertNotEqual(now, afterUpload)
    }

    func testCloudStatesAreRebuiltOnlyWhenTheLedgerMoved() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url)
        try await store.enqueueUpload(syncId: SyncRecordingID(rawValue: "a"), localURL: url, updatedAt: stamp)
        let first = await store.noteCloudStates(unlessAt: nil)
        let built = try XCTUnwrap(first)
        let unchanged = await store.noteCloudStates(unlessAt: built.revision)
        XCTAssertNil(unchanged)

        try await store.noteLastSyncAt(stamp)
        let afterQuietPass = await store.noteCloudStates(unlessAt: built.revision)
        XCTAssertNil(afterQuietPass)

        try await store.markUploaded(SyncRecordingID(rawValue: "a"), changeTag: "t", updatedAt: stamp)
        let changed = await store.noteCloudStates(unlessAt: built.revision)
        XCTAssertNotNil(changed)
        XCTAssertNotEqual(changed?.states, built.states)
    }

    /// A quiet 15 s poll used to append and fsync a record every time.
    func testTheBoundaryStaysInMemoryBetweenSavesAndRidesWithTheNextChange() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url, lastSyncAtSaveInterval: 300)
        try await store.noteLastSyncAt(stamp)
        var stats = await store.persistenceStatistics()
        XCTAssertEqual(stats.journalWrites, 1, "the first boundary of a process is written")

        for step in 1...10 { try await store.noteLastSyncAt(stamp.addingTimeInterval(Double(step) * 15)) }
        stats = await store.persistenceStatistics()
        XCTAssertEqual(stats.journalWrites, 1, "quiet passes write nothing")
        let inMemory = await store.snapshot().lastSyncAt
        XCTAssertEqual(inMemory, stamp.addingTimeInterval(150), "the next pass's window starts from the newest one")
        var onDisk = await SyncStateStore(stateURL: url).snapshot().lastSyncAt
        XCTAssertEqual(onDisk, stamp, "after a crash the window is only wider")

        try await store.enqueueUpload(syncId: SyncRecordingID(rawValue: "a"), localURL: url, updatedAt: stamp)
        stats = await store.persistenceStatistics()
        XCTAssertEqual(stats.journalWrites, 2)
        onDisk = await SyncStateStore(stateURL: url).snapshot().lastSyncAt
        XCTAssertEqual(onDisk, stamp.addingTimeInterval(150))
        let reopened = await SyncStateStore(stateURL: url).entry(for: SyncRecordingID(rawValue: "a"))
        XCTAssertEqual(reopened?.status, .pendingUpload)
    }

    func testTheBoundaryIsWrittenByItselfOnceTheIntervalPassed() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url, lastSyncAtSaveInterval: 0)
        try await store.noteLastSyncAt(stamp)
        try await store.noteLastSyncAt(stamp.addingTimeInterval(15))
        let stats = await store.persistenceStatistics()
        XCTAssertEqual(stats.journalWrites, 2)
        let onDisk = await SyncStateStore(stateURL: url).snapshot().lastSyncAt
        XCTAssertEqual(onDisk, stamp.addingTimeInterval(15))
        XCTAssertGreaterThanOrEqual(SyncStateStore.lastSyncAtSaveInterval, 60)
        XCTAssertLessThan(SyncStateStore.lastSyncAtSaveInterval, CloudRecordingSyncService.quickLookback,
                          "a boundary lost in a crash stays inside the quick pull's lookback")
    }

    /// A checkpoint writes the whole state, the boundary kept in memory too.
    func testACheckpointCarriesTheBoundaryKeptInMemory() async throws {
        let url = try temporaryState()
        let store = SyncStateStore(stateURL: url, lastSyncAtSaveInterval: 300)
        let id = SyncRecordingID(rawValue: "a")
        try await store.enqueueUpload(syncId: id, localURL: url, updatedAt: stamp)
        try await store.enqueueUpload(syncId: SyncRecordingID(rawValue: "b"), localURL: url, updatedAt: stamp)
        try await store.noteLastSyncAt(stamp)
        try await store.noteLastSyncAt(stamp.addingTimeInterval(15))
        // A removal is written as a whole snapshot at once, with no journal record.
        let before = await store.persistenceStatistics()
        try await store.removeEntries([id])
        let after = await store.persistenceStatistics()
        XCTAssertEqual(after.journalWrites, before.journalWrites)
        let onDisk = await SyncStateStore(stateURL: url).snapshot()
        XCTAssertEqual(onDisk.lastSyncAt, stamp.addingTimeInterval(15))
        XCTAssertEqual(Set(onDisk.entries.keys), ["b"])
    }
}
