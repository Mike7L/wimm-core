import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// Two devices edit the same note. Neither an install nor an upload may drop a
/// text the other side has not seen: the later one is shown on both, the other
/// stays in a history, and then nothing more is sent. Both devices have the
/// same device id here, as after a restore from a backup.
final class CloudSyncConflictTests: XCTestCase {
    private struct Device {
        let base: URL
        let store: SyncStateStore
        let sync: CloudRecordingSyncService
    }

    private var root: URL!
    private var cloud: MemoryCloud!
    private var a: Device!
    private var b: Device!
    /// Edits are dated after it, so they are later than anything `seed` wrote.
    /// Set again in setUp: XCTest makes every instance before the first test runs.
    private var start = Date()
    private let audio = "Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a"
    private let typed = "Wimm_2026-11-11_10-00-01_BBBBBBBB.md"

    override func setUpWithError() throws {
        start = Date()
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-conflict-tests-" + UUID().uuidString, isDirectory: true)
        RecordingSyncMetadata.forgetCacheInMemory()
        cloud = MemoryCloud()
        a = try device("a")
        b = try device("b")
    }

    override func tearDownWithError() throws {
        RecordingSyncMetadata.forgetCacheInMemory()
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// Opens a device's library; a second call for the same name is a restart.
    private func device(_ name: String) throws -> Device {
        let base = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: FileStore.trashDirectory(), withIntermediateDirectories: true)
        let store = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        return Device(base: base, store: store, sync: CloudRecordingSyncService(stateStore: store, transport: cloud))
    }

    private func use(_ device: Device) { setenv("WIMM_BASE_DIR", device.base.path, 1) }

    private func note(_ name: String) -> URL { FileStore.recordingsDirectory().appendingPathComponent(name) }

    private func id(_ name: String) throws -> SyncRecordingID {
        try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note(name)))
    }

    /// What both editors write: the card, and a typed note's file.
    private func edit(_ text: String, _ name: String, at seconds: TimeInterval) throws {
        let file = note(name), sidecar = FileStore.metadataURL(forRecordingURL: file)
        let date = start.addingTimeInterval(seconds)
        try FileStore.mutateSidecar(at: sidecar) { json in
            var card = json["noteCard"] as? [String: Any] ?? [:]
            card["refined_text"] = text
            card["refined_edited_at"] = date.timeIntervalSinceReferenceDate
            json["noteCard"] = card
            return true
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: sidecar.path)
        guard name.hasSuffix(".md") else { return }
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private func editAndSend(_ device: Device, _ text: String, _ name: String, at seconds: TimeInterval) async throws {
        use(device)
        try edit(text, name, at: seconds)
        _ = try await device.sync.enqueueNewRecording(note(name))
        try await device.sync.uploadPending()
    }

    private func refined(_ name: String) throws -> String? {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note(name)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (json["noteCard"] as? [String: Any])?["refined_text"] as? String
    }

    private func fileText(_ name: String) throws -> String { try String(contentsOf: note(name), encoding: .utf8) }

    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: note(name).path) }

    private func kept(_ name: String) async -> [String] {
        await NoteVersionStore().versions(for: note(name)).map(\.text)
    }

    /// The note on both devices, text "base".
    private func seed(_ name: String) async throws {
        use(a)
        if !name.hasSuffix(".md") { try Data("audio".utf8).write(to: note(name)) }
        try edit("base", name, at: -100)
        _ = try await a.sync.enqueueNewRecording(note(name))
        try await a.sync.syncNow()
        use(b)
        try await b.sync.syncNow()
        XCTAssertEqual(try refined(name), "base")
    }

    private func assertBoth(_ name: String, show text: String, keep lost: String? = nil, line: UInt = #line) async throws {
        for device in [b, a, b] as [Device] {
            use(device)
            try await device.sync.syncNow()
        }
        var history: [String] = []
        for device in [a, b] as [Device] {
            use(device)
            XCTAssertEqual(try refined(name), text, line: line)
            if name.hasSuffix(".md") { XCTAssertEqual(try fileText(name), text, line: line) }
            let texts = await kept(name)
            history += texts
        }
        if let lost { XCTAssertTrue(history.contains(lost), "\(lost) is in no history", line: line) }
        try await assertQuiet(line: line)
    }

    /// The device in use took the text in itself; the other one did not have to save it.
    private func assertKeptHere(_ text: String, _ name: String, line: UInt = #line) async {
        let texts = await kept(name)
        XCTAssertTrue(texts.contains(text), "\(text) was overwritten unseen", line: line)
    }

    private func assertQuiet(line: UInt = #line) async throws {
        let uploads = cloud.uploads, fetches = cloud.fetches
        for device in [a, b, a, b] as [Device] {
            use(device)
            try await device.sync.syncNow(fullScan: true)
        }
        XCTAssertEqual(cloud.uploads, uploads, "nothing left to send", line: line)
        XCTAssertEqual(cloud.fetches, fetches, "nothing left to download", line: line)
    }

    // MARK: - Install over a local edit

    /// "from a" and "from b" have the same size: size alone must not decide.
    func testAPushNeverDropsAnEditThatWasNotQueued() async throws {
        for (index, type) in ["m4a", "md"].enumerated() {
            for (mine, theirs) in [(120.0, 60.0), (60.0, 120.0)] {
                let name = "Wimm_2026-11-12_10-0\(index)-\(Int(mine) / 10)_CCCCCCCC.\(type)"
                try await seed(name)
                try await editAndSend(a, "from a", name, at: theirs)
                use(b)
                try edit("from b", name, at: mine)
                try await b.sync.syncNow(recentOnly: true)
                let mineWins = mine > theirs
                try await assertBoth(name, show: mineWins ? "from b" : "from a", keep: mineWins ? "from a" : "from b")
            }
        }
    }

    func testAnEditQueuedOfflineMeetsARemoteEdit() async throws {
        for (mine, theirs, name) in [(120.0, 60.0, audio), (60.0, 120.0, typed)] {
            try await seed(name)
            cloud.offline = true
            try await editAndSend(b, "from b", name, at: mine)
            let entry = await b.store.entry(for: try id(name))
            XCTAssertEqual(entry?.status, .failed)
            cloud.offline = false
            try await editAndSend(a, "from a", name, at: theirs)
            use(b)
            try await b.sync.syncNow(recentOnly: true)
            let mineWins = mine > theirs
            try await assertBoth(name, show: mineWins ? "from b" : "from a", keep: mineWins ? "from a" : "from b")
        }
    }

    func testAnEditWhileTheBundleComesDownSurvives() async throws {
        for name in [audio, typed] {
            try await seed(name)
            try await editAndSend(a, "from a", name, at: 60)
            use(b)
            cloud.duringFetch = { [self] in try edit("from b", name, at: 120) }
            try await b.sync.syncNow(recentOnly: true)
            try await assertBoth(name, show: "from b", keep: "from a")
        }
    }

    func testACleanInstallSendsNothingAndKeepsTheTag() async throws {
        try await seed(audio)
        XCTAssertEqual(cloud.uploads, 1)
        XCTAssertEqual(cloud.fetches, 1)
        use(b)
        let entry = await b.store.entry(for: try id(audio))
        XCTAssertEqual(entry?.status, .downloaded)
        XCTAssertNotNil(entry?.cloudChangeTag)
        try await assertQuiet()
    }

    /// No place for the losing text: nothing is replaced, the next pass tries again.
    func testAFailedHistoryWriteReplacesNothing() async throws {
        try await seed(typed)
        try await editAndSend(a, "from a", typed, at: 120)
        use(b)
        try edit("from b", typed, at: 60)
        let block = b.base.appendingPathComponent("NoteHistory")
        try Data("x".utf8).write(to: block)
        let before = await b.store.entry(for: try id(typed))
        try await b.sync.syncNow(recentOnly: true)
        XCTAssertEqual(try fileText(typed), "from b")
        XCTAssertEqual(try refined(typed), "from b")
        let after = await b.store.entry(for: try id(typed))
        XCTAssertEqual(after?.cloudChangeTag, before?.cloudChangeTag)

        try FileManager.default.removeItem(at: block)
        try await assertBoth(typed, show: "from a", keep: "from b")
    }

    func testADamagedRemoteSidecarChangesNothingHere() async throws {
        try await seed(typed)
        try await editAndSend(a, "from a", typed, at: 120)
        use(b)
        try edit("from b", typed, at: 60)
        try cloud.rewriteSidecar(try id(typed)) { _ in Data("not json".utf8) }
        try await b.sync.syncNow(recentOnly: true)
        XCTAssertEqual(try fileText(typed), "from b")
        XCTAssertEqual(try refined(typed), "from b")
    }

    /// The app stopped after the install, before the ledger was written.
    func testARestartBeforeTheLedgerWriteLosesNothing() async throws {
        try await seed(typed)
        try await editAndSend(a, "from a", typed, at: 120)
        use(b)
        try edit("from b", typed, at: 60)
        let files = [b.base.appendingPathComponent("state.json"),
                     SyncStateStore.journalURL(for: b.base.appendingPathComponent("state.json"))]
        let saved = files.map { try? Data(contentsOf: $0) }
        try await b.sync.syncNow(recentOnly: true)
        for (file, data) in zip(files, saved) {
            try? FileManager.default.removeItem(at: file)
            try data?.write(to: file)
        }
        b = try device("b")
        try await assertBoth(typed, show: "from a", keep: "from b")
    }

    // MARK: - Upload over an unseen edit

    func testAnUploadMergesAnEditItHasNotSeen() async throws {
        for (mine, theirs, name) in [(120.0, 60.0, audio), (60.0, 120.0, typed)] {
            try await seed(name)
            try await editAndSend(a, "from a", name, at: theirs)
            let before = await b.sync.remoteChangeCount()
            try await editAndSend(b, "from b", name, at: mine)
            let after = await b.sync.remoteChangeCount()
            XCTAssertGreaterThan(after, before, "the list learns that a remote text came in")
            let mineWins = mine > theirs
            try await assertBoth(name, show: mineWins ? "from b" : "from a", keep: mineWins ? "from a" : "from b")
        }
    }

    /// The local scan queues the edit first; it must not hide the older remote one.
    func testAFullPassMergesAnOlderRemoteEdit() async throws {
        try await seed(audio)
        try await editAndSend(a, "from a", audio, at: 60)
        use(b)
        try edit("from b", audio, at: 120)
        try await b.sync.syncNow()
        await assertKeptHere("from a", audio)
        try await assertBoth(audio, show: "from b", keep: "from a")
    }

    func testARemoteSaveDuringTheUploadIsMerged() async throws {
        try await seed(audio)
        cloud.duringUpload = { [self] in
            try await editAndSend(a, "from a", audio, at: 60)
            use(b)
        }
        try await editAndSend(b, "from b", audio, at: 120)
        await assertKeptHere("from a", audio)
        try await assertBoth(audio, show: "from b", keep: "from a")
    }

    func testAnAutosaveDuringTheUploadGoesUpNext() async throws {
        try await seed(typed)
        cloud.duringUpload = { [self] in try edit("second", typed, at: 120) }
        try await editAndSend(b, "first", typed, at: 60)
        let entry = await b.store.entry(for: try id(typed))
        XCTAssertEqual(entry?.status, .pendingUpload)
        try await assertBoth(typed, show: "second")
    }

    func testALostUploadAnswerConverges() async throws {
        try await seed(audio)
        cloud.losesNextAnswer = true
        try await editAndSend(b, "from b", audio, at: 60)
        let entry = await b.store.entry(for: try id(audio))
        XCTAssertEqual(entry?.status, .failed)
        try await assertBoth(audio, show: "from b")
    }

    /// A ledger from an older build: a download without a tag.
    func testAnEntryWithoutATagIsJudgedByItsTime() async throws {
        try await seed(audio)
        use(b)
        let syncId = try id(audio)
        let found = await b.store.entry(for: syncId)
        let old = try XCTUnwrap(found)
        func forgetTag() async throws {
            try await b.store.markDownloaded(syncId, localURL: note(audio), updatedAt: old.updatedAt,
                                             localModifiedAt: old.localModifiedAt)
        }
        try await forgetTag()
        let fetches = cloud.fetches
        try await editAndSend(b, "from b", audio, at: 60)
        XCTAssertEqual(cloud.fetches, fetches, "the first edit after the update costs no extra download")
        try await assertBoth(audio, show: "from b")

        try await editAndSend(a, "from a", audio, at: 120)
        use(b)
        try await forgetTag()
        try await editAndSend(b, "again b", audio, at: 180)
        await assertKeptHere("from a", audio)
        try await assertBoth(audio, show: "again b", keep: "from a")
    }

    /// The ledger is gone: the note on disk is adopted without a download, but
    /// its first upload looks at the record before it saves over it.
    func testANoteAdoptedFromDiskMergesBeforeItsFirstUpload() async throws {
        try await seed(audio)
        try await editAndSend(a, "from a", audio, at: 60)
        let state = b.base.appendingPathComponent("state.json")
        for file in [state, SyncStateStore.journalURL(for: state)] { try? FileManager.default.removeItem(at: file) }
        b = try device("b")
        let fetches = cloud.fetches
        try await b.sync.syncNow()
        XCTAssertEqual(cloud.fetches, fetches)
        try await editAndSend(b, "from b", audio, at: 120)
        await assertKeptHere("from a", audio)
        try await assertBoth(audio, show: "from b", keep: "from a")
    }

    /// An older build still saves over what it has not seen: the device with the
    /// later text puts it back, once.
    func testAStaleOverwriteIsHealedWithOneUpload() async throws {
        try await seed(audio)
        try await editAndSend(a, "from a", audio, at: 60)
        use(b)
        try await b.sync.syncNow()
        let uploads = cloud.uploads
        let old = start.addingTimeInterval(-100).timeIntervalSinceReferenceDate
        try cloud.rewriteSidecar(try id(audio)) { data in
            var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            json["noteCard"] = ["refined_text": "base", "refined_edited_at": old]
            return try JSONSerialization.data(withJSONObject: json)
        }
        use(a)
        try await a.sync.syncNow(recentOnly: true)
        XCTAssertEqual(cloud.uploads, uploads + 1)
        try await assertBoth(audio, show: "from a", keep: "base")
        XCTAssertEqual(cloud.uploads, uploads + 1)
    }

    func testAQuietLibraryCostsNoRequestsPerNote() async throws {
        use(a)
        for index in 0..<30 {
            let name = "Wimm_2026-11-13_10-00-\(index + 10)_DDDDDDDD.md"
            try edit("note \(index)", name, at: -100)
            _ = try await a.sync.enqueueNewRecording(note(name))
        }
        try await a.sync.syncNow()
        use(b)
        try await b.sync.syncNow()
        XCTAssertEqual(cloud.uploads, 30)
        XCTAssertEqual(cloud.fetches, 30)
        try await assertQuiet()
    }

    // MARK: - Trash

    func testANoteTrashedWhileItsBundleComesDownStaysTrashed() async throws {
        try await seed(audio)
        try await editAndSend(a, "from a", audio, at: 60)
        use(b)
        // The files move first; the tombstone is queued a moment later.
        cloud.duringFetch = { [self] in _ = RecordingTrashSupport.moveToTrash(file: note(audio)) }
        try await b.sync.syncNow(recentOnly: true)
        XCTAssertFalse(exists(audio))

        // A delete in the same second as the other device's save waits for a later pass.
        try await Task.sleep(nanoseconds: 2_100_000_000)
        try await b.sync.markTrashed(trashedURL: FileStore.trashDirectory().appendingPathComponent(audio),
                                     originalURL: note(audio))
        use(a)
        try await a.sync.syncNow()
        XCTAssertFalse(exists(audio))
        try await assertQuiet()
    }

    func testADeleteDuringTheUploadStaysQueued() async throws {
        try await seed(audio)
        use(b)
        let syncId = try id(audio)
        cloud.duringUpload = { [self] in
            _ = RecordingTrashSupport.moveToTrash(file: note(audio))
            try await b.store.enqueueDeletions([(syncId: syncId, localURL: note(audio))])
        }
        try await editAndSend(b, "from b", audio, at: 60)
        let entry = await b.store.entry(for: syncId)
        XCTAssertEqual(entry?.status, .pendingDelete)
        try await b.sync.syncNow()
        use(a)
        try await a.sync.syncNow()
        XCTAssertFalse(exists(audio))
        try await assertQuiet()
    }

    func testAnUploadThatEndsLateNeverCancelsAQueuedDelete() async throws {
        use(b)
        let syncId = SyncRecordingID()
        try await b.store.enqueueUpload(syncId: syncId, localURL: note(audio))
        try await b.store.enqueueDeletions([(syncId: syncId, localURL: note(audio))])
        try await b.store.markFailed(syncId, error: MemoryCloud.Offline())
        var entry = await b.store.entry(for: syncId)
        XCTAssertEqual(entry?.status, .pendingDelete)
        try await b.store.markUploaded(syncId, changeTag: "late")
        entry = await b.store.entry(for: syncId)
        XCTAssertEqual(entry?.status, .pendingDelete)
    }

    func testAnEditLaterThanTheDeletionKeepsTheNote() async throws {
        try await seed(audio)
        use(b)
        try edit("from b", audio, at: 120)
        try await cloud.markDeleted(syncId: try id(audio), updatedAt: start.addingTimeInterval(60))
        try await b.sync.syncNow(recentOnly: true)
        XCTAssertTrue(exists(audio))
        try await assertBoth(audio, show: "from b")
    }

    /// The Mac transcribes a note that the phone has just deleted.
    func testATranscriptLaterThanTheDeletionDoesNotBringTheNoteBack() async throws {
        for full in [true, false] {
            let name = "Wimm_2026-11-14_10-00-0\(full ? 1 : 2)_EEEEEEEE.m4a"
            try await seed(name)
            use(b)
            let sidecar = FileStore.metadataURL(forRecordingURL: note(name))
            FileStore.upsertMetadata(for: note(name), updates: ["transcription": ["transcript": "late"]])
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(120)], ofItemAtPath: sidecar.path)
            try await cloud.markDeleted(syncId: try id(name), updatedAt: start.addingTimeInterval(60))
            try await b.sync.syncNow(recentOnly: !full)
            XCTAssertFalse(exists(name))
            use(a)
            try await a.sync.syncNow()
            XCTAssertFalse(exists(name))
        }
        try await assertQuiet()
    }

    func testAnEditEarlierThanTheDeletionGoesToTrashWithTheNote() async throws {
        try await seed(typed)
        use(b)
        try edit("from b", typed, at: 60)
        try await cloud.markDeleted(syncId: try id(typed), updatedAt: start.addingTimeInterval(120))
        try await b.sync.syncNow()
        XCTAssertFalse(exists(typed))
        let trashed = FileStore.trashDirectory().appendingPathComponent(typed)
        XCTAssertEqual(try String(contentsOf: trashed, encoding: .utf8), "from b")
        use(a)
        try await a.sync.syncNow()
        XCTAssertFalse(exists(typed))
        try await assertQuiet()
    }

    func testARestoredNoteReplacesItsOwnTombstone() async throws {
        try await seed(audio)
        use(b)
        let trashed = try XCTUnwrap(RecordingTrashSupport.moveToTrash(file: note(audio)))
        try await b.sync.markTrashed(trashedURL: trashed, originalURL: note(audio))
        use(a)
        try await a.sync.syncNow()
        XCTAssertFalse(exists(audio))

        use(b)
        let fetches = cloud.fetches
        let restored = try XCTUnwrap(RecordingTrashSupport.restoreFromTrash(file: trashed))
        try await b.sync.markRestored(recordingURL: restored)
        try await b.sync.uploadPending()
        XCTAssertEqual(cloud.fetches, fetches, "its own tombstone is not news")
        try await assertBoth(audio, show: "base")
    }

    func testARestoreAfterALostTombstoneAnswerStays() async throws {
        try await seed(audio)
        use(b)
        cloud.losesNextAnswer = true
        let trashed = try XCTUnwrap(RecordingTrashSupport.moveToTrash(file: note(audio)))
        try await b.sync.markTrashed(trashedURL: trashed, originalURL: note(audio))
        let restored = try XCTUnwrap(RecordingTrashSupport.restoreFromTrash(file: trashed))
        try await b.sync.markRestored(recordingURL: restored)
        try await b.sync.syncNow()
        XCTAssertTrue(exists(audio))
        try await assertBoth(audio, show: "base")
    }

    /// The delete arrived but its answer did not, so it is still queued when the other device restores the note.
    func testARestoreElsewhereOverrulesAnOldQueuedDelete() async throws {
        try await seed(audio)
        use(b)
        cloud.losesNextAnswer = true
        _ = RecordingTrashSupport.moveToTrash(file: note(audio))
        try await b.sync.markTrashed(trashedURL: FileStore.trashDirectory().appendingPathComponent(audio),
                                     originalURL: note(audio))
        use(a)
        try await a.sync.syncNow()
        XCTAssertFalse(exists(audio))
        // Whole seconds are compared.
        try await Task.sleep(nanoseconds: 2_100_000_000)
        let restored = try XCTUnwrap(RecordingTrashSupport.restoreFromTrash(
            file: FileStore.trashDirectory().appendingPathComponent(audio)))
        try await a.sync.markRestored(recordingURL: restored)
        try await a.sync.uploadPending()
        use(b)
        try await b.sync.syncNow()
        XCTAssertTrue(exists(audio))
        try await assertBoth(audio, show: "base")
    }

    /// The answer to a first tombstone comes after the note was deleted a second time.
    func testALateTombstoneAnswerKeepsANewerDelete() async throws {
        try await seed(audio)
        use(b)
        let syncId = try id(audio)
        try await b.store.enqueueDeletions([(syncId, note(audio))], updatedAt: start.addingTimeInterval(120))
        try await b.store.markDeleteSent(syncId, updatedAt: start.addingTimeInterval(60))
        var entry = await b.store.entry(for: syncId)
        XCTAssertEqual(entry?.status, .pendingDelete)
        try await b.store.markDeleteSent(syncId, updatedAt: start.addingTimeInterval(180))
        entry = await b.store.entry(for: syncId)
        XCTAssertEqual(entry?.status, .uploaded)
    }

    /// Deleted offline; meanwhile the other device sends a transcript, or an edit by hand.
    func testAQueuedDeleteYieldsOnlyToALaterEditByHand() async throws {
        for (index, byHand) in [false, true].enumerated() {
            let name = "Wimm_2026-11-15_10-00-0\(index)_FFFFFFFF.m4a"
            try await seed(name)
            use(b)
            cloud.offline = true
            _ = RecordingTrashSupport.moveToTrash(file: note(name))
            try await b.sync.markTrashed(trashedURL: FileStore.trashDirectory().appendingPathComponent(name),
                                         originalURL: note(name))
            cloud.offline = false
            use(a)
            if byHand {
                try edit("from a", name, at: 600)
            } else {
                FileStore.upsertMetadata(for: note(name), updates: ["transcription": ["transcript": "late"]])
            }
            _ = try await a.sync.enqueueNewRecording(note(name))
            try await a.sync.uploadPending()
            // Later than the deletion, also within one second.
            try cloud.rewriteSidecar(try id(name)) { $0 }
            use(b)
            try await b.sync.syncNow()
            use(a)
            try await a.sync.syncNow()
            XCTAssertEqual(exists(name), byHand)
            use(b)
            try await b.sync.syncNow()
            XCTAssertEqual(exists(name), byHand)
        }
        try await assertQuiet()
    }

    /// An evening note has no card until the phone edits it.
    func testALaterTextWithoutACardIsNotHiddenByAnOlderCard() async throws {
        use(a)
        try Data("base".utf8).write(to: note(typed))
        _ = try await a.sync.enqueueNewRecording(note(typed))
        try await a.sync.syncNow()
        use(b)
        try await b.sync.syncNow()
        try await editAndSend(b, "from b", typed, at: 60)
        use(a)
        try Data("from a".utf8).write(to: note(typed), options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(120)], ofItemAtPath: note(typed).path)
        try await a.sync.syncNow(recentOnly: true)
        try await assertBoth(typed, show: "from a", keep: "from b")
    }

    /// The same, met by the device that has the card.
    func testALaterTextWithoutACardReplacesTheCardHere() async throws {
        use(a)
        try Data("base".utf8).write(to: note(typed))
        _ = try await a.sync.enqueueNewRecording(note(typed))
        try await a.sync.syncNow()
        use(b)
        try await b.sync.syncNow()
        use(a)
        try Data("from a".utf8).write(to: note(typed), options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(120)], ofItemAtPath: note(typed).path)
        _ = try await a.sync.enqueueNewRecording(note(typed))
        try await a.sync.uploadPending()
        use(b)
        try edit("from b", typed, at: 60)
        try await b.sync.syncNow()
        try await assertBoth(typed, show: "from a", keep: "from b")
    }

    func testATombstoneLeavesAnotherRecordsFile() async throws {
        try await seed(audio)
        use(b)
        let old = SyncRecordingID()
        try await b.store.markDownloaded(old, localURL: note(audio), updatedAt: start.addingTimeInterval(-500))
        let uploaded = try RecordingBundleBuilder().build(for: note(audio), assignSyncID: false)
        cloud.addTombstone(old, like: uploaded.manifest)
        try await b.sync.syncNow()
        XCTAssertTrue(exists(audio))
    }

    // MARK: - Rules

    func testMergedCardRules() {
        func card(_ text: String, edited: Any? = nil, processed: Double = 0, title: String = "t") -> [String: Any] {
            var card: [String: Any] = ["refined_text": text, "processed_at": processed, "title": title]
            if let edited { card["refined_edited_at"] = edited }
            return card
        }
        func merge(_ mine: [String: Any], _ theirs: [String: Any], edited: Bool = true, typed: Bool = false)
            -> (card: [String: Any], keepsText: Bool) {
            CloudRecordingSyncService.mergedCard(mine, remote: theirs, isEdited: edited, isTyped: typed)
        }
        // The text and its time travel together; the rest of the card is the cloud's.
        var result = merge(card("mine", edited: 200.0, title: "m"), card("theirs", edited: 100.0, processed: 50, title: "r"))
        XCTAssertTrue(result.keepsText)
        XCTAssertEqual(result.card["refined_text"] as? String, "mine")
        XCTAssertEqual(result.card["refined_edited_at"] as? Double, 200)
        XCTAssertEqual(result.card["title"] as? String, "r")
        // The later text wins also where nothing was edited: it heals a stale overwrite.
        XCTAssertTrue(merge(card("mine", edited: 200.0), card("theirs", edited: 100.0), edited: false).keepsText)
        // A tie goes to the cloud; a hand edit beats a model's text.
        XCTAssertFalse(merge(card("mine", edited: 100.0), card("theirs", edited: 100.0)).keepsText)
        XCTAssertTrue(merge(card("mine", edited: 100.0), card("theirs", processed: 900)).keepsText)
        // A newer analysis made here stays, with the cloud's later text in it.
        result = merge(card("mine", edited: 100.0, processed: 90, title: "m"), card("theirs", edited: 200.0, processed: 50, title: "r"))
        XCTAssertEqual(result.card["title"] as? String, "m")
        XCTAssertEqual(result.card["refined_text"] as? String, "theirs")
        // A model's text leaves no edit time behind.
        result = merge(card("mine"), card("theirs"))
        XCTAssertNil(result.card["refined_edited_at"])
        // A typed note's title follows its text.
        result = merge(card("mine", edited: 200.0, title: "m"), card("theirs", edited: 100.0, title: "r"), typed: true)
        XCTAssertEqual(result.card["title"] as? String, "m")
        // ISO times are read too; anything else is no time.
        XCTAssertEqual(CloudRecordingSyncService.cardDate("2026-11-11T10:00:00Z"), ISO8601.parseEither("2026-11-11T10:00:00Z"))
        XCTAssertEqual(CloudRecordingSyncService.cardDate(NSNull()), .distantPast)
    }

    /// A device whose clock is behind still stamps a later version.
    func testAStampIsAlwaysLaterThanTheVersionItReplaces() {
        let now = Date(timeIntervalSince1970: 1_800_000_000.7)
        XCTAssertEqual(MemoryCloud.stamp(now, over: nil).timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(MemoryCloud.stamp(now, over: now.addingTimeInterval(-60)).timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(MemoryCloud.stamp(now, over: now).timeIntervalSince1970, 1_800_000_001)
        XCTAssertEqual(MemoryCloud.stamp(now, over: now.addingTimeInterval(3600)).timeIntervalSince1970, 1_800_003_601)
    }

    func testWhichVersionTheLedgerHasSeen() {
        let syncId = SyncRecordingID(), stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let cloud = RemoteRecordingSummary(syncId: syncId, updatedAt: stamp.addingTimeInterval(0.4), isDeleted: false, changeTag: "t1")
        func entry(_ tag: String?, _ date: Date) -> RecordingSyncEntry {
            RecordingSyncEntry(syncId: syncId, localRelativePath: "x", status: .downloaded, updatedAt: date, cloudChangeTag: tag)
        }
        XCTAssertTrue(cloud.isSeen(by: entry("t1", .distantPast)))
        XCTAssertFalse(cloud.isSeen(by: entry("t0", stamp)))
        XCTAssertFalse(cloud.isSeen(by: entry("unread", stamp)))
        XCTAssertTrue(cloud.isSeen(by: entry(nil, stamp)))
        XCTAssertFalse(cloud.isSeen(by: entry(nil, stamp.addingTimeInterval(5))))
        XCTAssertFalse(cloud.isSeen(by: nil))
    }
}

/// iCloud in memory: refuses a save over an unseen version, as CloudKit does.
/// The tests use it from one task at a time.
private final class MemoryCloud: CloudRecordingSyncTransport, @unchecked Sendable {
    typealias Hook = () async throws -> Void
    struct Offline: Error {}
    private struct Record {
        var manifest: RecordingBundleManifest
        var files: [RemoteRecordingBundleFile]
        var updatedAt: Date
        var isDeleted: Bool
        var tag: String
    }

    var offline = false
    /// The next upload or delete arrives, but its answer does not.
    var losesNextAnswer = false
    /// Run once: after the bundle was read, before it is handed over.
    var duringFetch: Hook?
    /// Run once: between the look at the record and the save.
    var duringUpload: Hook?
    private(set) var uploads = 0
    private(set) var fetches = 0
    private var records: [SyncRecordingID: Record] = [:]
    private var tags = 0

    static func stamp(_ now: Date, over existing: Date?) -> Date {
        CloudKitRecordingSyncTransport.stamp(now, over: existing)
    }

    private func nextTag() -> String {
        tags += 1
        return "t\(tags)"
    }

    private func summary(_ syncId: SyncRecordingID, _ record: Record) -> RemoteRecordingSummary {
        RemoteRecordingSummary(syncId: syncId, updatedAt: record.updatedAt, isDeleted: record.isDeleted,
                               filenamePrefix: record.manifest.filenamePrefix, changeTag: record.tag)
    }

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        try await uploadReporting(bundle: bundle).changeTag
    }

    func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult {
        try await uploadReporting(bundle: bundle, replacing: nil)
    }

    func uploadReporting(bundle: LocalRecordingBundle, replacing seen: RecordingSyncEntry?) async throws -> RecordingUploadResult {
        if offline { throw Offline() }
        let syncId = bundle.manifest.syncId
        let existing = records[syncId]
        if let existing, !summary(syncId, existing).isSeen(by: seen) {
            throw RecordingSyncError.changedInCloud(summary(syncId, existing))
        }
        // The manifest travels as JSON: whole seconds.
        let manifest = try JSONDecoder.wimmSyncDecoder.decode(
            RecordingBundleManifest.self, from: JSONEncoder.wimmSyncEncoder.encode(bundle.manifest))
        let files = try bundle.files.map { file in
            RemoteRecordingBundleFile(
                descriptor: manifest.files.first { $0.relativePath == file.descriptor.relativePath } ?? file.descriptor,
                data: try Data(contentsOf: file.url))
        }
        let hook = duringUpload
        duringUpload = nil
        try await hook?()
        if let current = records[syncId], current.tag != existing?.tag {
            throw RecordingSyncError.changedInCloud(summary(syncId, current))
        }
        let record = Record(manifest: manifest, files: files, updatedAt: Self.stamp(Date(), over: existing?.updatedAt),
                            isDeleted: false, tag: nextTag())
        records[syncId] = record
        uploads += 1
        if losesNextAnswer {
            losesNextAnswer = false
            throw Offline()
        }
        return RecordingUploadResult(changeTag: record.tag, sent: files.map(\.descriptor), skipped: 0,
                                     updatedAt: record.updatedAt)
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        if offline { throw Offline() }
        return records.filter { $0.value.updatedAt > since ?? .distantPast }.map { summary($0.key, $0.value) }
    }

    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        if offline { throw Offline() }
        guard let record = records[syncId], !record.isDeleted else {
            throw RecordingSyncError.invalidCloudPayload("no such record")
        }
        fetches += 1
        let files = record.files.filter { !skipping(record.manifest, $0.descriptor) }
        let hook = duringFetch
        duringFetch = nil
        try await hook?()
        return RemoteRecordingBundle(manifest: record.manifest, files: files, changeTag: record.tag)
    }

    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {
        if offline { throw Offline() }
        guard var record = records[syncId] else { return }
        if !record.isDeleted, record.updatedAt >= updatedAt { throw RecordingSyncError.changedInCloud(summary(syncId, record)) }
        record.updatedAt = Self.stamp(updatedAt, over: record.updatedAt)
        record.isDeleted = true
        record.tag = nextTag()
        records[syncId] = record
        if losesNextAnswer {
            losesNextAnswer = false
            throw Offline()
        }
    }

    func addTombstone(_ syncId: SyncRecordingID, like manifest: RecordingBundleManifest) {
        records[syncId] = Record(manifest: manifest, files: [], updatedAt: Date(), isDeleted: true, tag: nextTag())
    }

    /// An older build's save: whatever it holds, over whatever is there.
    func rewriteSidecar(_ syncId: SyncRecordingID, _ change: (Data) throws -> Data) throws {
        guard var record = records[syncId] else { throw Offline() }
        record.files = try record.files.map { file in
            guard file.descriptor.role == .metadata else { return file }
            return RemoteRecordingBundleFile(descriptor: file.descriptor, data: try change(file.data))
        }
        record.updatedAt = Self.stamp(Date(), over: record.updatedAt)
        record.tag = nextTag()
        records[syncId] = record
    }
}
