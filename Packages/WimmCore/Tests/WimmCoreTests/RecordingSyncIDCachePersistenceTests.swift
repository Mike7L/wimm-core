import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// The sidecar stamp cache survives a restart: an unchanged sidecar answers
/// from the saved file, a changed one is read again, and a file that cannot
/// be trusted only means "read again".
final class RecordingSyncIDCachePersistenceTests: XCTestCase {
    private var base: URL!
    private var previousBase: String?
    private var recordings: URL { FileStore.recordingsDirectory() }

    override func setUpWithError() throws {
        previousBase = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        base = FileManager.default.temporaryDirectory.appendingPathComponent("sync-id-cache-\(UUID().uuidString)")
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
        RecordingSyncMetadata.forgetCacheInMemory()
    }

    override func tearDownWithError() throws {
        RecordingSyncMetadata.forgetCacheInMemory()
        if let previousBase { setenv("WIMM_BASE_DIR", previousBase, 1) } else { unsetenv("WIMM_BASE_DIR") }
        try FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private func note(_ name: String, sidecar json: String?) throws -> URL {
        let url = recordings.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        if let json {
            try Data(json.utf8).write(to: FileStore.metadataURL(forRecordingURL: url), options: .atomic)
        }
        return url
    }

    /// What a fresh process starts with: nothing in memory, the saved file on disk.
    private func restart() {
        RecordingSyncMetadata.forgetCacheInMemory()
        RecordingSyncMetadata.loadPersistedCache()
    }

    func testSavedStampsAnswerAfterARestartWithoutReadingTheSidecar() throws {
        let synced = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        let split = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.txt",
                             sidecar: #"{"recordingId":"second","\#(AttachmentSplitMigration.splitFromKey)":"x"}"#)
        let noID = try note("Wimm_2026-11-11_10-00-02_CCCCCCCC.txt", sidecar: #"{"title":"no id"}"#)
        for url in [synced, split, noID] { _ = RecordingSyncMetadata.readSyncID(for: url) }
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 3)
        RecordingSyncMetadata.savePersistedCache(complete: true)

        restart()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: synced)?.rawValue, "first")
        XCTAssertFalse(RecordingSyncMetadata.isSplitOff(for: synced))
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: split)?.rawValue, "second")
        XCTAssertTrue(RecordingSyncMetadata.isSplitOff(for: split))
        XCTAssertNil(RecordingSyncMetadata.readSyncID(for: noID))
        XCTAssertFalse(RecordingSyncMetadata.isSplitOff(for: noID))
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 0, "unchanged sidecars answer from the saved stamps")
    }

    func testASidecarChangedSinceTheSaveIsReadAgain() throws {
        let url = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        RecordingSyncMetadata.savePersistedCache(complete: true)

        // Same length, written in place by another process while this one was not running.
        let handle = try FileHandle(forWritingTo: FileStore.metadataURL(forRecordingURL: url))
        try handle.write(contentsOf: Data(#"{"syncId":"other"}"#.utf8))
        try handle.close()

        restart()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "other")
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 1)
    }

    func testADamagedOrOlderCacheFileMeansReadAgain() throws {
        let url = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        RecordingSyncMetadata.savePersistedCache(complete: true)
        let file = RecordingSyncMetadata.persistedCacheURL()
        let saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(saved.hasPrefix(RecordingSyncMetadata.persistedCacheHeader + "\n"))

        // Another format version: none of its lines is believed.
        let lines = saved.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        let other = (["wimm-sync-id-cache 0"] + lines).joined(separator: "\n")
        try Data(other.utf8).write(to: file, options: .atomic)
        restart()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "first")
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 1)

        // Garbage after a good header: the broken lines are skipped.
        try Data((RecordingSyncMetadata.persistedCacheHeader + "\nnot\ta\tline\n\u{0}\u{1}\n").utf8).write(to: file, options: .atomic)
        restart()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "first")
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 1)

        // No file at all.
        try FileManager.default.removeItem(at: file)
        restart()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "first")
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 1)
    }

    func testTheCacheLivesBesideTheLedgerAndNamesNotesRelativeToTheLibrary() throws {
        let url = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        RecordingSyncMetadata.savePersistedCache(complete: false)
        let file = RecordingSyncMetadata.persistedCacheURL()
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "sync")
        XCTAssertFalse(file.path.hasPrefix(recordings.path + "/"), "never inside Recordings")
        let saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(saved.contains("\tfirst\tRecordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.meta.json\n"))
        XCTAssertFalse(saved.contains(FileStore.baseDirectory().path), "a moved library keeps its cache")
    }

    func testNothingIsWrittenWhenNothingWasLearned() throws {
        let url = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        RecordingSyncMetadata.savePersistedCache(complete: true)
        let file = RecordingSyncMetadata.persistedCacheURL()

        // A fresh process reads the saved file; the file is then removed so a
        // rewrite would show. The sidecar answers from the loaded stamps, so
        // this process learned nothing and must not write.
        restart()
        try FileManager.default.removeItem(at: file)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 0)
        RecordingSyncMetadata.savePersistedCache(complete: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing new learned, nothing written")
    }

    /// A whole-library pass drops what nobody asked about (the note is gone);
    /// a partial pass only adds.
    func testOnlyACompletePassDropsNotesNobodyAskedAbout() throws {
        let kept = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"kept"}"#)
        let gone = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", sidecar: #"{"syncId":"gone"}"#)
        for url in [kept, gone] { _ = RecordingSyncMetadata.readSyncID(for: url) }
        RecordingSyncMetadata.savePersistedCache(complete: true)
        let file = RecordingSyncMetadata.persistedCacheURL()

        restart()
        _ = RecordingSyncMetadata.readSyncID(for: kept)
        let added = try note("Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a", sidecar: #"{"syncId":"added"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: added)
        RecordingSyncMetadata.savePersistedCache(complete: false)
        var saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(saved.contains("\tgone\t"), "a pass that saw part of the library drops nothing")
        XCTAssertTrue(saved.contains("\tadded\t"))

        restart()
        for url in [kept, added] { _ = RecordingSyncMetadata.readSyncID(for: url) }
        RecordingSyncMetadata.savePersistedCache(complete: true)
        saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(saved.contains("\tgone\t"))
        XCTAssertTrue(saved.contains("\tkept\t"))
        XCTAssertTrue(saved.contains("\tadded\t"))
    }

    /// What this process read itself is newer than the saved file.
    func testLoadingNeverReplacesAnAnswerAlreadyInMemory() throws {
        let url = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"first"}"#)
        _ = RecordingSyncMetadata.readSyncID(for: url)
        RecordingSyncMetadata.savePersistedCache(complete: true)

        RecordingSyncMetadata.forgetCacheInMemory()
        try Data(#"{"syncId":"newer"}"#.utf8).write(to: FileStore.metadataURL(forRecordingURL: url), options: .atomic)
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "newer")
        RecordingSyncMetadata.loadPersistedCache()
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, "newer")
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 1)
    }

    /// The reader that skips the sidecar's object tree answers as the old one did.
    func testSidecarReadKeepsTheOldAnswers() throws {
        let cases: [(json: String, id: String?, splitOff: Bool)] = [
            (#"{"syncId":"s","recordingId":"r"}"#, "s", false),
            (#"{"recordingId":"r"}"#, "r", false),
            (#"{"syncId":42,"recordingId":"r"}"#, "r", false),
            (#"{"syncId":null,"recordingId":"r"}"#, "r", false),
            (#"{"syncId":"   ","recordingId":"r"}"#, nil, false),
            (#"{"syncId":" padded "}"#, " padded ", false),
            (#"{"title":"no id","transcription":{"transcript":"long text"}}"#, nil, false),
            (#"{"syncId":"s","\#(AttachmentSplitMigration.splitFromKey)":{"note":"x"}}"#, "s", true),
            (#"{"syncId":"s","\#(SameBaseSplit.splitKey)":null}"#, "s", true),
            (#"["not","an","object"]"#, nil, false),
            ("not json", nil, false),
        ]
        for (index, sample) in cases.enumerated() {
            let url = try note(String(format: "Wimm_2026-11-11_10-00-%02d_AAAAAAAA.txt", index), sidecar: sample.json)
            XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: url)?.rawValue, sample.id, sample.json)
            XCTAssertEqual(RecordingSyncMetadata.isSplitOff(for: url), sample.splitOff, sample.json)
        }
        let bare = try note("Wimm_2026-11-11_10-01-00_AAAAAAAA.txt", sidecar: nil)
        XCTAssertNil(RecordingSyncMetadata.readSyncID(for: bare))
        XCTAssertFalse(RecordingSyncMetadata.isSplitOff(for: bare))
    }

    /// The catch-up still goes by sync id, not by path: a note whose id the
    /// ledger holds under another path is not queued again, and a note the
    /// ledger never saw is, also when the answers come from the saved file.
    func testCatchUpAfterARestartStillGoesBySyncID() async throws {
        let tracked = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: #"{"syncId":"tracked-id"}"#)
        let untracked = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", sidecar: #"{"syncId":"untracked-id"}"#)
        let split = try note("Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a",
                             sidecar: #"{"recordingId":"split-id","\#(SameBaseSplit.splitKey)":true}"#)
        let state = SyncStateStore(stateURL: base.appendingPathComponent("sync/state.json"))
        // The ledger knows the id under a name the file no longer has.
        try await state.enqueueUpload(
            syncId: SyncRecordingID(rawValue: "tracked-id"),
            localURL: recordings.appendingPathComponent("Wimm_old_name.m4a"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        for url in [tracked, untracked, split] { _ = RecordingSyncMetadata.readSyncID(for: url) }
        RecordingSyncMetadata.savePersistedCache(complete: true)
        restart()

        let service = RecordingSyncBackfillService(
            builder: RecordingBundleBuilder(originDeviceId: "cache-test"), stateStore: state)
        let result = await service.run(options: RecordingSyncBackfillOptions(dryRun: false))
        XCTAssertEqual(result.scanned, 3)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.splitOffLeft, 1)
        XCTAssertEqual(result.enqueued, 1)
        XCTAssertEqual(result.failed, 0, result.failures.joined(separator: "; "))
        let queued = await state.entry(for: SyncRecordingID(rawValue: "untracked-id"))
        XCTAssertEqual(queued?.status, .pendingUpload)
        XCTAssertEqual(queued.map { FileStore.resolveRelativePath($0.localRelativePath).lastPathComponent },
                       untracked.lastPathComponent)
    }

    /// A pass that queued a note saves what it learned, so the next launch
    /// reads no sidecar it has seen; a dry run writes nothing.
    func testAnAppliedPassSavesAndADryRunDoesNot() async throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", sidecar: nil)
        try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", sidecar: #"{"title":"plain"}"#)
        let state = SyncStateStore(stateURL: base.appendingPathComponent("sync/state.json"))
        let service = RecordingSyncBackfillService(
            builder: RecordingBundleBuilder(originDeviceId: "cache-test"), stateStore: state)
        let file = RecordingSyncMetadata.persistedCacheURL()

        _ = await service.run(options: RecordingSyncBackfillOptions(dryRun: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let applied = await service.run(options: RecordingSyncBackfillOptions(dryRun: false))
        XCTAssertEqual(applied.enqueued, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        restart()
        let again = await service.run(options: RecordingSyncBackfillOptions(dryRun: false))
        XCTAssertEqual(again.skipped, 2)
        XCTAssertEqual(again.enqueued, 0)
        XCTAssertEqual(RecordingSyncMetadata.sidecarParseCount, 0, "the second launch reads no sidecar")
    }
}
