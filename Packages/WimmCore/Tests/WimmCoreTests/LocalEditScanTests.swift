import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// The two-minute local-edit scan asks each ledger file through one open
/// directory. It must decide exactly as the `FileManager` way did, notice an
/// edit made by another process, and sweep the folder for a gone file only
/// when the folder changed.
final class LocalEditScanTests: XCTestCase {
    private var base: URL!
    private var previousBase: String?
    private var recordings: URL { FileStore.recordingsDirectory() }
    private let synced = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        previousBase = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        base = FileManager.default.temporaryDirectory.appendingPathComponent("local-edit-scan-\(UUID().uuidString)")
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
        RecordingSyncMetadata.forgetCacheInMemory()
    }

    override func tearDownWithError() throws {
        RecordingSyncMetadata.forgetCacheInMemory()
        if let previousBase { setenv("WIMM_BASE_DIR", previousBase, 1) } else { unsetenv("WIMM_BASE_DIR") }
        // A sync pass may still be finishing a write here; a leftover temp folder is harmless.
        try? FileManager.default.removeItem(at: base)
    }

    /// A note whose file and sidecar both carry the ledger's version.
    @discardableResult
    private func note(_ name: String, syncId: String?, in directory: URL? = nil, at date: Date? = nil) throws -> URL {
        let folder = directory ?? recordings
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        var files = [url]
        if let syncId {
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            try Data(#"{"syncId":"\#(syncId)"}"#.utf8).write(to: sidecar)
            files.append(sidecar)
        }
        for file in files {
            try FileManager.default.setAttributes([.modificationDate: date ?? synced], ofItemAtPath: file.path)
        }
        return url
    }

    private func entry(_ id: String, _ path: String, status: RecordingSyncStatus = .uploaded,
                       localModifiedAt: Date? = nil, updatedAt: Date? = nil) -> RecordingSyncEntry {
        RecordingSyncEntry(syncId: SyncRecordingID(rawValue: id), localRelativePath: path, status: status,
                           updatedAt: updatedAt ?? synced, cloudChangeTag: "tag", localModifiedAt: localModifiedAt ?? synced)
    }

    private func scan(_ entries: [RecordingSyncEntry], noteFiles: inout CloudRecordingSyncService.NoteFileIndex)
        -> (uploads: [String: String], baselines: [String: Date]) {
        let found = CloudRecordingSyncService.localEdits(among: entries, limit: 200, noteFiles: &noteFiles)
        return (
            Dictionary(uniqueKeysWithValues: found.uploads.map { ($0.syncId.rawValue, $0.localURL.lastPathComponent) }),
            Dictionary(uniqueKeysWithValues: found.baselines.map { ($0.key.rawValue, $0.value) })
        )
    }

    private func scan(_ entries: [RecordingSyncEntry]) -> (uploads: [String: String], baselines: [String: Date]) {
        var index = CloudRecordingSyncService.NoteFileIndex()
        return scan(entries, noteFiles: &index)
    }

    func testAnUnchangedNoteStaysAndAnEditByAnotherProcessGoesUp() throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "quiet")
        let edited = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", syncId: "edited")
        let entries = [
            entry("quiet", "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a"),
            entry("edited", "Recordings/Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a"),
        ]
        XCTAssertEqual(scan(entries).uploads, [:])

        // Another process rewrites the sidecar in place: no rename, no
        // notification in this process; only its time moves.
        let sidecar = FileStore.metadataURL(forRecordingURL: edited)
        let handle = try FileHandle(forWritingTo: sidecar)
        try handle.write(contentsOf: Data(#"{"syncId":"edited"} "#.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: synced.addingTimeInterval(60)], ofItemAtPath: sidecar.path)

        XCTAssertEqual(scan(entries).uploads, ["edited": edited.lastPathComponent])
    }

    func testAFileWhoseSidecarNamesAnotherRecordIsNeverSent() throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "someone-else",
                 at: synced.addingTimeInterval(60))
        XCTAssertEqual(scan([entry("mine", "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a")]).uploads, [:])
    }

    func testAFileInTrashIsNeverSent() throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "trashed",
                 in: FileStore.trashDirectory(), at: synced.addingTimeInterval(60))
        XCTAssertEqual(scan([entry("trashed", "Trash/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a")]).uploads, [:])
    }

    func testALegacyEntryWithoutAVersionGetsItsBaselineOrGoesUp() throws {
        let downloaded = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "down",
                                  at: synced.addingTimeInterval(600))
        let uploaded = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", syncId: "up",
                                at: synced.addingTimeInterval(600))
        var down = entry("down", "Recordings/" + downloaded.lastPathComponent, status: .downloaded)
        down.localModifiedAt = nil
        var up = entry("up", "Recordings/" + uploaded.lastPathComponent)
        up.localModifiedAt = nil
        let found = scan([down, up])
        XCTAssertEqual(found.uploads, ["up": uploaded.lastPathComponent])
        XCTAssertEqual(found.baselines["down"]?.timeIntervalSince1970, synced.addingTimeInterval(600).timeIntervalSince1970)
    }

    /// A ledger left on a note's screenshot, or on a name the file no longer
    /// has, sends the file the library lists as the note.
    func testALedgerOnAPreviewOrAGoneNameMovesToTheNote() throws {
        let audio = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "shot")
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.heic", syncId: nil)
        let renamed = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", syncId: "renamed")
        let found = scan([
            entry("shot", "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.heic"),
            entry("renamed", "Recordings/Wimm_2026-11-11_10-00-01_BBBBBBBB.wav"),
            // Gone, and no other file of the note: nothing to send.
            entry("gone", "Recordings/Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a"),
        ])
        XCTAssertEqual(found.uploads, ["shot": audio.lastPathComponent, "renamed": renamed.lastPathComponent])
        XCTAssertTrue(found.baselines.isEmpty)
    }

    /// Asking through the open directory decides as the `FileManager` way does.
    func testTheDirectoryAnswerMatchesTheLongWay() throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "same")
        try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a", syncId: "newer", at: synced.addingTimeInterval(60))
        try note("Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a", syncId: "other", at: synced.addingTimeInterval(60))
        try note("Wimm_2026-11-11_10-00-03_DDDDDDDD.m4a", syncId: nil, at: synced.addingTimeInterval(60))
        try note("Wimm_2026-11-11_10-00-04_EEEEEEEE.m4a", syncId: "trash", in: FileStore.trashDirectory())
        let legacy = recordings.appendingPathComponent("Wimm_2026-11-11_10-00-05_FFFFFFFF.m4a")
        try Data("legacy".utf8).write(to: legacy)
        try Data(#"{"syncId":"legacy"}"#.utf8).write(to: recordings.appendingPathComponent("Wimm_2026-11-11_10-00-05_FFFFFFFF.metadata.json"))
        let entries = [
            entry("same", "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a"),
            entry("newer", "Recordings/Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a"),
            entry("mine", "Recordings/Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a"),
            entry("bare", "Recordings/Wimm_2026-11-11_10-00-03_DDDDDDDD.m4a"),
            entry("trash", "Trash/Wimm_2026-11-11_10-00-04_EEEEEEEE.m4a"),
            entry("legacy", "Recordings/Wimm_2026-11-11_10-00-05_FFFFFFFF.m4a"),
            entry("gone", "Recordings/Wimm_gone.m4a"),
            entry("absolute", recordings.appendingPathComponent("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a").path),
        ]
        let base = FileStore.baseDirectory()
        let trashPrefix = CloudRecordingSyncService.trashPathPrefix()
        var files = CloudRecordingSyncService.LedgerFiles(base: base, trashPrefix: trashPrefix)
        for entry in entries {
            let checked = files.check(entry)
            let quick = try XCTUnwrap(checked, entry.localRelativePath)
            XCTAssertEqual(describe(quick),
                           describe(CloudRecordingSyncService.localEditCheck(entry, base: base, trashPrefix: trashPrefix)),
                           entry.localRelativePath)
        }
    }

    /// A check with its file as a path, however the URL was spelled.
    private func describe(_ check: CloudRecordingSyncService.LocalEditCheck) -> String {
        switch check {
        case .skip: "skip"
        case .upload(let url): "upload \(url.standardizedFileURL.path)"
        case .baseline(let version): "baseline \(version.timeIntervalSince1970)"
        case .unsettled(let url, let version):
            "unsettled \(url.standardizedFileURL.path) \(version?.timeIntervalSince1970 ?? -1)"
        }
    }

    /// What the directory cannot answer plainly goes the long way.
    func testPathsThatAreNotAPlainFileGoTheLongWay() {
        let base = "/library"
        XCTAssertNil(CloudRecordingSyncService.LedgerFiles.place(of: "Recordings/../x.m4a", base: base))
        XCTAssertNil(CloudRecordingSyncService.LedgerFiles.place(of: "Recordings//x.m4a", base: base))
        XCTAssertNil(CloudRecordingSyncService.LedgerFiles.place(of: "Recordings/", base: base))
        XCTAssertNil(CloudRecordingSyncService.LedgerFiles.place(of: "file:///library/Recordings/x.m4a", base: base))
        XCTAssertEqual(CloudRecordingSyncService.LedgerFiles.place(of: "Recordings/x.m4a", base: base)?.directory,
                       "/library/Recordings")
        XCTAssertEqual(CloudRecordingSyncService.LedgerFiles.place(of: "x.m4a", base: base)?.directory, "/library")
        XCTAssertEqual(CloudRecordingSyncService.LedgerFiles.place(of: "/elsewhere/x.m4a", base: base)?.directory,
                       "/elsewhere")
    }

    /// The ~1 500 gone files of a real ledger swept the folder on every pass.
    /// Now a sweep stands until a file is added, removed or renamed there.
    func testGoneFilesSweepTheFolderOnlyAfterItChanged() throws {
        try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "kept")
        let entries = [
            entry("kept", "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a"),
            entry("gone-1", "Recordings/Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a"),
            entry("gone-2", "Recordings/Wimm_2026-11-11_10-00-02_CCCCCCCC.m4a"),
        ]
        var index = CloudRecordingSyncService.NoteFileIndex()
        XCTAssertEqual(scan(entries, noteFiles: &index).uploads, [:])
        XCTAssertEqual(index.sweeps, 1, "both gone files share one sweep")
        XCTAssertEqual(scan(entries, noteFiles: &index).uploads, [:])
        XCTAssertEqual(index.sweeps, 1, "an unchanged folder is not read again")

        // The note of a gone entry appears under another name: the next pass sees it.
        let arrived = try note("Wimm_2026-11-11_10-00-01_BBBBBBBB.wav", syncId: "gone-1")
        XCTAssertEqual(scan(entries, noteFiles: &index).uploads, ["gone-1": arrived.lastPathComponent])
        XCTAssertEqual(index.sweeps, 2)
    }

    /// The upload queue keeps the same index: a failed entry whose file is
    /// gone no longer sweeps the folder on every 15-second poll.
    func testUploadPendingKeepsItsSweepWhileTheFolderIsUnchanged() async throws {
        let store = SyncStateStore(stateURL: base.appendingPathComponent("sync/state.json"))
        let service = CloudRecordingSyncService(stateStore: store, transport: NoUploadTransport())
        let lostID = SyncRecordingID(rawValue: "lost")
        try await store.enqueueUpload(syncId: lostID, localURL: recordings.appendingPathComponent("Wimm_lost.m4a"))
        try await store.markFailed(lostID, error: RecordingSyncError.missingPrimaryFile(recordings.appendingPathComponent("Wimm_lost.m4a")))
        try await service.uploadPending()
        try await service.uploadPending()
        let sweeps = await service.noteFileSweeps()
        XCTAssertEqual(sweeps, 1)
        let lost = await store.entry(for: lostID)
        XCTAssertEqual(lost?.status, .failed)
    }

    /// A sweep kept from an earlier pass answers only for the notes it read.
    /// A pass that asks about another note of the unchanged folder sweeps
    /// again, or a ledger on a screenshot would send the screenshot up.
    func testAKeptSweepIsNotAskedAboutANoteItNeverRead() throws {
        let audio = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "shot")
        let shot = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.heic", syncId: nil)
        let gone = recordings.appendingPathComponent("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a")
        var index = CloudRecordingSyncService.NoteFileIndex()
        index.beginPass(expecting: [gone])
        XCTAssertNil(index.note(for: gone))
        XCTAssertEqual(index.sweeps, 1)

        index.beginPass(expecting: [shot])
        XCTAssertEqual(index.note(for: shot)?.lastPathComponent, audio.lastPathComponent)
        XCTAssertEqual(index.sweeps, 2)
        // The new sweep read both notes: neither is swept for again.
        index.beginPass(expecting: [gone, shot])
        XCTAssertNil(index.note(for: gone))
        XCTAssertEqual(index.note(for: shot)?.lastPathComponent, audio.lastPathComponent)
        XCTAssertEqual(index.sweeps, 2)
    }

    /// The same through a whole pass: the local-edit scan sweeps for a gone
    /// file, then the upload queue asks about a failed entry left on a
    /// screenshot while the folder is unchanged. It goes up as the audio.
    func testAFailedEntryOnAPreviewMovesAfterTheLocalEditScanSwept() async throws {
        let audio = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a", syncId: "shot")
        let shot = try note("Wimm_2026-11-11_10-00-00_AAAAAAAA.heic", syncId: nil)
        let store = SyncStateStore(stateURL: base.appendingPathComponent("sync/state.json"))
        let service = CloudRecordingSyncService(stateStore: store, transport: NoUploadTransport())
        let goneID = SyncRecordingID(rawValue: "gone")
        try await store.enqueueUpload(syncId: goneID, localURL: recordings.appendingPathComponent("Wimm_2026-11-11_10-00-01_BBBBBBBB.m4a"))
        try await store.markUploaded(goneID, changeTag: "tag", localModifiedAt: synced)
        let shotID = SyncRecordingID(rawValue: "shot")
        try await store.enqueueUpload(syncId: shotID, localURL: shot)
        try await store.markFailed(shotID, error: NoUploadTransport.Refused())

        _ = try? await service.syncNow(fullScan: false, recentOnly: false)
        let moved = await store.entry(for: shotID)
        XCTAssertEqual(moved.map { ($0.localRelativePath as NSString).lastPathComponent }, audio.lastPathComponent)
        let sweeps = await service.noteFileSweeps()
        XCTAssertEqual(sweeps, 2)
    }
}

private struct NoUploadTransport: CloudRecordingSyncTransport {
    struct Refused: Error {}
    func upload(bundle: LocalRecordingBundle) async throws -> String? { throw Refused() }
    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] { [] }
    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle { throw Refused() }
    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {}
}
