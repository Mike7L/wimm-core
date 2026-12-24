import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class CloudSyncTests: XCTestCase {
    func testQuotaExceededIsRecognizedAndRepeatedFailuresAreThinned() {
        XCTAssertTrue(CloudRecordingSyncService.isQuotaExceeded(NSError(domain: "CKErrorDomain", code: 25)))
        XCTAssertFalse(CloudRecordingSyncService.isQuotaExceeded(NSError(domain: "CKErrorDomain", code: 3)))
        XCTAssertFalse(CloudRecordingSyncService.isQuotaExceeded(NSError(domain: "Other", code: 25)))
        let logged = (0...20).filter { CloudRecordingSyncService.shouldLogFailure(retryCount: $0) }
        XCTAssertEqual(logged, [0, 1, 2, 4, 8, 16])
    }

    private func makeEnvIsolatedBase() throws -> URL {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-sync-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", tmp.path, 1)
        try FileStore.ensureDirectoryExists()
        return tmp
    }

    private func tearDownBase(_ base: URL) {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    func testUploadsFreshNotesFirstAndRetriesLast() {
        func entry(_ name: String, _ status: RecordingSyncStatus, _ seconds: TimeInterval) -> RecordingSyncEntry {
            RecordingSyncEntry(syncId: SyncRecordingID(rawValue: name), localRelativePath: name,
                               status: status, updatedAt: Date(timeIntervalSince1970: seconds))
        }
        let ordered = CloudRecordingSyncService.uploadOrder([
            entry("old-failed", .failed, 100), entry("old", .pendingUpload, 200),
            entry("new-failed", .failed, 900), entry("new", .pendingUpload, 1000),
        ])
        XCTAssertEqual(ordered.map(\.syncId.rawValue), ["new", "old", "new-failed", "old-failed"])
    }

    func testDownloadsNewestChangesFirst() {
        let summaries = [100, 300, 200].map {
            RemoteRecordingSummary(syncId: SyncRecordingID(rawValue: "r\($0)"),
                                   updatedAt: Date(timeIntervalSince1970: TimeInterval($0)), isDeleted: false)
        }
        let ordered = CloudRecordingSyncService.downloadOrder(summaries)
        XCTAssertEqual(ordered.map(\.syncId.rawValue), ["r300", "r200", "r100"])
    }

    func testRecordingBundleBuilderCollectsPrimaryMetadataNeverAttachments() throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recordingsDir = FileStore.recordingsDirectory()
        let recording = recordingsDir.appendingPathComponent("Wimm_2026-05-31_10-00-00.m4a")
        let attachment = recordingsDir.appendingPathComponent("Wimm_2026-05-31_10-00-00_Attach_clip.txt")
        try Data("audio".utf8).write(to: recording)
        try Data("clip".utf8).write(to: attachment)
        let metadata: [String: Any] = [
            "attachments": [[
                "id": UUID().uuidString,
                "url": attachment.absoluteString,
                "type": "text",
            ]],
        ]
        let metaData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted])
        try metaData.write(to: FileStore.metadataURL(forRecordingURL: recording))

        let bundle = try RecordingBundleBuilder(originDeviceId: "test-device")
            .build(for: recording, assignSyncID: true)

        XCTAssertEqual(bundle.manifest.originDeviceId, "test-device")
        // One note = one media: neither the sidecar entry nor the old-form file travels.
        XCTAssertEqual(Set(bundle.files.map { $0.descriptor.role }), [.primary, .metadata])
        XCTAssertEqual(bundle.manifest.files.count, 2)
        XCTAssertNotNil(RecordingSyncMetadata.readSyncID(for: recording))
    }

    func testEnsureSyncIdIsStable() throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recording = FileStore.recordingsDirectory().appendingPathComponent("stable.m4a")
        try Data("audio".utf8).write(to: recording)

        let first = try RecordingSyncMetadata.ensureSyncID(for: recording)
        let second = try RecordingSyncMetadata.ensureSyncID(for: recording)

        XCTAssertEqual(first, second)
    }

    func testSyncStateStoreRestoresQueueAfterRestart() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let stateURL = base.appendingPathComponent("sync-state.json")
        let recording = FileStore.recordingsDirectory().appendingPathComponent("queued.m4a")
        try Data("audio".utf8).write(to: recording)
        let syncId = try RecordingSyncMetadata.ensureSyncID(for: recording)

        let firstStore = SyncStateStore(stateURL: stateURL)
        try await firstStore.enqueueUpload(syncId: syncId, localURL: recording)

        let secondStore = SyncStateStore(stateURL: stateURL)
        let pending = await secondStore.entries(with: [.pendingUpload])

        XCTAssertEqual(pending.map(\.syncId), [syncId])
    }

    func testTombstoneMovesSyncedRecordingToTrash() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recording = FileStore.recordingsDirectory().appendingPathComponent("delete-me.m4a")
        try Data("audio".utf8).write(to: recording)
        let syncId = try RecordingSyncMetadata.ensureSyncID(for: recording)
        let stateStore = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        try await stateStore.enqueueUpload(syncId: syncId, localURL: recording)

        let deletedManifest = RecordingBundleManifest(
            syncId: syncId,
            filenamePrefix: "delete-me",
            createdAt: Date(),
            updatedAt: Date().addingTimeInterval(5),
            originDeviceId: "remote",
            files: [],
            isDeleted: true
        )
        let transport = FakeCloudTransport(remote: [RemoteRecordingBundle(manifest: deletedManifest, files: [])])
        let service = CloudRecordingSyncService(stateStore: stateStore, transport: transport)

        try await service.downloadRemoteChanges()

        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
        let trashed = FileStore.trashDirectory().appendingPathComponent(recording.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: trashed))) as? [String: Any])
        XCTAssertEqual(meta["trashed"] as? Bool, true, "a synced delete carries the same trash marker as a local one")
        XCTAssertNotNil(meta["trashedAt"])
    }

    private func makeRemoteBundle(name: String, updatedAt: Date, content: String = "remote") -> RemoteRecordingBundle {
        let descriptor = RecordingBundleFile(
            role: .primary,
            relativePath: "Recordings/\(name).m4a",
            fileName: "\(name).m4a",
            byteSize: UInt64(content.utf8.count),
            modifiedAt: updatedAt
        )
        let manifest = RecordingBundleManifest(
            syncId: SyncRecordingID(),
            filenamePrefix: name,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            originDeviceId: "iphone",
            files: [descriptor]
        )
        return RemoteRecordingBundle(
            manifest: manifest,
            files: [RemoteRecordingBundleFile(descriptor: descriptor, data: Data(content.utf8))]
        )
    }

    /// The iPhone stamps a bundle with its file time, then uploads it whenever
    /// it gets to it. A Mac sync that ran in between must not hide that note.
    func testNoteUploadedAfterLastSyncButStampedBeforeItIsDownloaded() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let lastSync = Date()
        let stateURL = base.appendingPathComponent("state.json")
        let seeded = SyncStateStore(stateURL: stateURL)
        try await seeded.updateLastSyncAt(lastSync)

        let late = makeRemoteBundle(name: "Wimm_late_upload", updatedAt: lastSync.addingTimeInterval(-600))
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: stateURL),
            transport: FakeCloudTransport(remote: [late])
        )

        let changed = try await service.downloadRemoteChanges()

        XCTAssertTrue(changed)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: FileStore.recordingsDirectory().appendingPathComponent("Wimm_late_upload.m4a").path
        ))
    }

    func testLegacyPhoneBundleDoesNotRestoreOldNameOrDuplicateMigratedRecording() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let oldBase = "recording_2026-07-23T08:47:17Z"
        let newBase = "recording_2026-07-23T08-47-17Z"
        let ledger = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let remoteTime = Date()
        let remote = makeRemoteBundle(name: oldBase, updatedAt: remoteTime, content: "updated audio")
        let transport = FakeCloudTransport(remote: [remote])
        let old = FileStore.recordingsDirectory().appendingPathComponent(oldBase + ".m4a")
        let migrated = FileStore.recordingsDirectory().appendingPathComponent(newBase + ".m4a")
        try Data("old audio".utf8).write(to: migrated)
        try RecordingSyncMetadata.setSyncID(remote.manifest.syncId, for: migrated, now: remoteTime)
        // Even a ledger left pointing at the old name must land on the already
        // migrated file. A newer upload can still carry the old phone name.
        try await ledger.markDownloaded(remote.manifest.syncId, localURL: old,
                                        updatedAt: remoteTime.addingTimeInterval(-120))
        let service = CloudRecordingSyncService(stateStore: ledger, transport: transport)
        XCTAssertEqual(old.stableUUID, migrated.stableUUID)
        XCTAssertEqual(FileStore.resolveRelativePath(FileStore.relativePath(for: old)).path, migrated.path)
        let changed = try await service.downloadRemoteChanges(fullScan: true)
        XCTAssertTrue(changed)
        let repeated = try await service.downloadRemoteChanges(fullScan: true)
        XCTAssertFalse(repeated)
        XCTAssertEqual(try String(contentsOf: migrated, encoding: .utf8), "updated audio")
        XCTAssertEqual(RecordingSyncMetadata.readSyncID(for: migrated), remote.manifest.syncId)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: FileStore.recordingsDirectory().path).sorted(),
            [newBase + ".m4a", newBase + ".meta.json"].sorted()
        )
    }

    func testLegacyPhoneBundleOnEmptyLibraryUsesPortableName() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let remote = makeRemoteBundle(name: "recording_2026-07-23T08:47:17Z_remote_DFC047E9", updatedAt: Date())
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: FakeCloudTransport(remote: [remote])
        )
        let changed = try await service.downloadRemoteChanges(fullScan: true)
        XCTAssertTrue(changed)
        let expected = "recording_2026-07-23T08-47-17Z_remote_DFC047E9"
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: FileStore.recordingsDirectory().path).sorted(),
            [expected + ".m4a", expected + ".meta.json"].sorted()
        )
    }

    func testFullScanAdoptsNoteAlreadyOnDiskInsteadOfReinstallingIt() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let remote = makeRemoteBundle(name: "Wimm_known", updatedAt: Date().addingTimeInterval(-90 * 24 * 3600))
        let local = FileStore.recordingsDirectory().appendingPathComponent("Wimm_known.m4a")
        try Data("local analysis".utf8).write(to: local)
        try RecordingSyncMetadata.setSyncID(remote.manifest.syncId, for: local, now: Date())

        let transport = FakeCloudTransport(remote: [remote])
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: transport
        )

        let changed = try await service.downloadRemoteChanges(fullScan: true)

        XCTAssertFalse(changed)
        XCTAssertTrue(transport.fetchedBundles.isEmpty)
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "local analysis")
        let again = try await service.downloadRemoteChanges(fullScan: true)
        XCTAssertFalse(again)
    }

    /// CloudKit hands back milliseconds; the ledger keeps whole seconds.
    func testSubSecondCloudTimestampDoesNotRedownloadKnownNote() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let stamp = Date(timeIntervalSince1970: 1_800_000_000.4)
        let remote = makeRemoteBundle(name: "Wimm_known_ms", updatedAt: stamp)
        let stateURL = base.appendingPathComponent("state.json")
        let seeded = SyncStateStore(stateURL: stateURL)
        try await seeded.markDownloaded(
            remote.manifest.syncId,
            localURL: FileStore.recordingsDirectory().appendingPathComponent("Wimm_known_ms.m4a"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let transport = FakeCloudTransport(remote: [remote])
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: stateURL),
            transport: transport
        )

        let changed = try await service.downloadRemoteChanges(fullScan: true)

        XCTAssertFalse(changed)
        XCTAssertTrue(transport.fetchedBundles.isEmpty)
    }

    func testRemoteUpdateKeepsLocalOnlySidecarFields() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let name = "Wimm_merge"
        let primary = RecordingBundleFile(
            role: .primary, relativePath: "Recordings/\(name).m4a", fileName: "\(name).m4a",
            byteSize: 5, modifiedAt: Date()
        )
        let metadata = RecordingBundleFile(
            role: .metadata, relativePath: "Recordings/\(name).meta.json", fileName: "\(name).meta.json",
            byteSize: 0, modifiedAt: Date()
        )
        let syncId = SyncRecordingID()
        let manifest = RecordingBundleManifest(
            syncId: syncId, filenamePrefix: name, createdAt: Date(), updatedAt: Date(),
            originDeviceId: "iphone", files: [primary, metadata]
        )
        let remoteMeta = try JSONSerialization.data(withJSONObject: ["transcription": "from phone"])
        let remote = RemoteRecordingBundle(manifest: manifest, files: [
            RemoteRecordingBundleFile(descriptor: primary, data: Data("audio".utf8)),
            RemoteRecordingBundleFile(descriptor: metadata, data: remoteMeta),
        ])

        let local = FileStore.recordingsDirectory().appendingPathComponent("\(name).m4a")
        try Data("audio".utf8).write(to: local)
        let sidecar = FileStore.metadataURL(forRecordingURL: local)
        try JSONSerialization.data(withJSONObject: [
            "syncId": syncId.rawValue, "summary": "made on the mac", "transcription": "old",
        ]).write(to: sidecar)
        let stateURL = base.appendingPathComponent("state.json")
        try await SyncStateStore(stateURL: stateURL).markDownloaded(
            syncId, localURL: local, updatedAt: Date().addingTimeInterval(-3600)
        )
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: stateURL),
            transport: FakeCloudTransport(remote: [remote])
        )

        try await service.downloadRemoteChanges(fullScan: true)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(json["summary"] as? String, "made on the mac")
        XCTAssertEqual(json["transcription"] as? String, "from phone")
    }

    /// A phone still holding an edit this Mac took and then re-transcribed
    /// must not bring the old edit back.
    func testPhoneEchoOfArchivedEditKeepsNewerRun() throws {
        let record: [String: Any] = [
            "transcript": "mac re-run", "localTranscript": "live", "provider": "gemini",
            "previousRuns": [["transcript": "edited on the phone"]],
        ]
        let merged = try CloudRecordingSyncService.mergedTranscription(record, phoneText: "edited on the phone")
        XCTAssertEqual(merged["transcript"] as? String, "mac re-run")
    }

    /// Two full records: the remote run wins, the local one is archived, and
    /// an empty remote transcript never wipes local text.
    func testRemoteRecordArchivesDifferentLocalRun() throws {
        let local: [String: Any] = [
            "transcript": "mac run", "provider": "parakeet", "model": "parakeet:ultra",
            "previousRuns": [["transcript": "older"]],
        ]
        let remote: [String: Any] = ["transcript": "phone run", "provider": "gemini"]
        let merged = try CloudRecordingSyncService.mergedTranscription(local, remote: remote)
        XCTAssertEqual(merged["transcript"] as? String, "phone run")
        let runs = try XCTUnwrap(merged["previousRuns"] as? [[String: Any]])
        XCTAssertEqual(Set(runs.compactMap { $0["transcript"] as? String }), ["older", "mac run"])

        let same = try CloudRecordingSyncService.mergedTranscription(["transcript": "phone run"], remote: remote)
        XCTAssertNil(same["previousRuns"])

        let silent = try CloudRecordingSyncService.mergedTranscription(local, remote: ["transcript": "", "speechStatus": "noSpeech"])
        XCTAssertEqual(silent["transcript"] as? String, "mac run")

        // Earlier texts that cannot be read are not replaced, on either side.
        XCTAssertThrowsError(try CloudRecordingSyncService.mergedTranscription(
            ["transcript": "mac run", "previousRuns": "lost?"], remote: remote))
        XCTAssertThrowsError(try CloudRecordingSyncService.mergedTranscription(
            local, remote: ["transcript": "phone run", "previousRuns": "lost?"]))
    }

    /// A phone's live-text record (no file run yet) never replaces a file run
    /// this Mac already has; it only refreshes the live text.
    func testRemoteLiveTextKeepsLocalFileRun() throws {
        let local: [String: Any] = ["transcript": "mac run", "localTranscript": "live", "provider": "parakeet"]
        let remote: [String: Any] = ["transcript": "live, longer", "localTranscript": "live, longer", "speechStatus": "speech"]
        let merged = try CloudRecordingSyncService.mergedTranscription(local, remote: remote)
        XCTAssertEqual(merged["transcript"] as? String, "mac run")
        XCTAssertEqual(merged["provider"] as? String, "parakeet")
        XCTAssertEqual(merged["localTranscript"] as? String, "live, longer")
        XCTAssertNil(merged["previousRuns"])

        // Without a local run the phone's live record lands as is.
        let fresh = try CloudRecordingSyncService.mergedTranscription(["transcript": "live"], remote: remote)
        XCTAssertEqual(fresh["transcript"] as? String, "live, longer")
    }

    /// The phone's plain string is its live text or the user's edit. An echo
    /// of text the Mac already has must not replace the cloud run; a real edit
    /// wins and the cloud run goes to previousRuns. An unparseable remote
    /// sidecar must not land at all.
    func testRemoteSidecarCannotDestroyLocalTranscript() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let name = "Wimm_keep"
        let primary = RecordingBundleFile(
            role: .primary, relativePath: "Recordings/\(name).m4a", fileName: "\(name).m4a",
            byteSize: 5, modifiedAt: Date()
        )
        let metadata = RecordingBundleFile(
            role: .metadata, relativePath: "Recordings/\(name).meta.json", fileName: "\(name).meta.json",
            byteSize: 0, modifiedAt: Date()
        )
        let syncId = SyncRecordingID()
        let manifest = RecordingBundleManifest(
            syncId: syncId, filenamePrefix: name, createdAt: Date(), updatedAt: Date(),
            originDeviceId: "iphone", files: [primary, metadata]
        )
        let local = FileStore.recordingsDirectory().appendingPathComponent("\(name).m4a")
        try Data("audio".utf8).write(to: local)
        let sidecar = FileStore.metadataURL(forRecordingURL: local)
        let stateURL = base.appendingPathComponent("state.json")

        func download(_ remoteMeta: Data) async throws {
            try JSONSerialization.data(withJSONObject: [
                "syncId": syncId.rawValue, "transcription": ["transcript": "cloud run", "localTranscript": "live phone text",
                                  "provider": "gemini", "model": "gemini-3-flash"],
            ]).write(to: sidecar)
            try await SyncStateStore(stateURL: stateURL).markDownloaded(
                syncId, localURL: local, updatedAt: Date().addingTimeInterval(-3600)
            )
            let remote = RemoteRecordingBundle(manifest: manifest, files: [
                RemoteRecordingBundleFile(descriptor: primary, data: Data("audio".utf8)),
                RemoteRecordingBundleFile(descriptor: metadata, data: remoteMeta),
            ])
            try? await CloudRecordingSyncService(
                stateStore: SyncStateStore(stateURL: stateURL),
                transport: FakeCloudTransport(remote: [remote])
            ).downloadRemoteChanges(fullScan: true)
        }
        func transcript() throws -> String? {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any]
            return (json?["transcription"] as? [String: Any])?["transcript"] as? String
        }

        try await download(JSONSerialization.data(withJSONObject: ["transcription": "live phone text", "title": "t"]))
        XCTAssertEqual(try transcript(), "cloud run")
        let merged = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any]
        XCTAssertEqual(merged?["title"] as? String, "t", "the remote update must actually have been applied")

        try await download(JSONSerialization.data(withJSONObject: ["transcription": "edited on the phone"]))
        XCTAssertEqual(try transcript(), "edited on the phone")
        let edited = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let record = try XCTUnwrap(edited["transcription"] as? [String: Any])
        XCTAssertNil(record["provider"])
        let archived = try XCTUnwrap(record["previousRuns"] as? [[String: Any]])
        XCTAssertEqual(archived.last?["transcript"] as? String, "cloud run")

        try await download(Data("not json".utf8))
        XCTAssertEqual(try transcript(), "cloud run")
    }

    /// A transcript or card written after the first upload has to reach the
    /// other device; before, a note went up exactly once.
    func testLocalEditAfterUploadIsUploadedAgain() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recording = FileStore.recordingsDirectory().appendingPathComponent("Wimm_edited.m4a")
        try Data("audio".utf8).write(to: recording)
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: transport
        )
        _ = try await service.enqueueNewRecording(recording)
        try await service.syncNow()
        XCTAssertEqual(transport.uploaded.count, 1)

        try await service.syncNow()
        XCTAssertEqual(transport.uploaded.count, 1, "an unchanged note must not go up again")

        let sidecar = FileStore.metadataURL(forRecordingURL: recording)
        try FileStore.mutateSidecar(at: sidecar) { json in
            json["transcription"] = "written later"
            return true
        }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: sidecar.path)
        try await service.syncNow()

        XCTAssertEqual(transport.uploaded.count, 2)
    }

    /// A queued note whose file left Recordings used to fail on every sync.
    func testQueuedNoteWithMissingFileIsFollowedOrSettled() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recordings = FileStore.recordingsDirectory()
        let store = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(stateStore: store, transport: transport)

        // Reached iCloud, then trashed without a tombstone.
        let gone = recordings.appendingPathComponent("Wimm_trashed.aac")
        try Data("a".utf8).write(to: gone)
        let goneID = try await service.enqueueNewRecording(gone)
        try await service.uploadPending()
        XCTAssertEqual(transport.uploaded, [goneID])
        let trashed = try XCTUnwrap(RecordingTrashSupport.moveToTrash(file: gone))
        try await store.enqueueUpload(syncId: goneID, localURL: gone)

        // Ledger names `.heic`, the note's media is now `.m4a`.
        let audio = recordings.appendingPathComponent("Wimm_renamed.m4a")
        try Data("audio".utf8).write(to: audio)
        let renamedID = try await service.enqueueNewRecording(audio)
        let oldName = recordings.appendingPathComponent("Wimm_renamed.heic")
        try await store.enqueueUpload(syncId: renamedID, localURL: oldName)
        try await store.markFailed(renamedID, error: RecordingSyncError.missingPrimaryFile(oldName))

        // Never uploaded and gone: stays for `sync prune-failed`.
        let lost = recordings.appendingPathComponent("Wimm_lost.aac")
        let lostID = SyncRecordingID()
        try await store.enqueueUpload(syncId: lostID, localURL: lost)

        try await service.uploadPending()
        try await service.uploadPending()

        let renamed = await store.entry(for: renamedID)
        XCTAssertEqual(renamed?.status, .uploaded)
        XCTAssertEqual(renamed?.localRelativePath, FileStore.relativePath(for: audio))
        let settled = await store.entry(for: goneID)
        XCTAssertEqual(settled?.status, .uploaded)
        XCTAssertEqual(settled?.cloudChangeTag, "fake-change-tag")
        XCTAssertEqual(settled?.localRelativePath, FileStore.relativePath(for: gone), "the ledger never points into Trash")
        XCTAssertEqual(transport.uploaded.filter { $0 == goneID }.count, 1, "a trashed note is not sent again")
        XCTAssertEqual(transport.uploaded.filter { $0 == renamedID }.count, 1)
        let lostEntry = await store.entry(for: lostID)
        XCTAssertEqual(lostEntry?.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))
    }

    /// Old backfills queued an audio note's screenshot as its primary, so
    /// the cloud record carried the `.heic` and no audio.
    func testLedgerOnScreenshotIsMovedToTheNotesAudio() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recordings = FileStore.recordingsDirectory()
        let audio = recordings.appendingPathComponent("Wimm_shot.m4a")
        let shot = recordings.appendingPathComponent("Wimm_shot.heic")
        try Data("audio".utf8).write(to: audio)
        try Data("image".utf8).write(to: shot)
        let lone = recordings.appendingPathComponent("Wimm_photo.heic")
        try Data("photo".utf8).write(to: lone)
        let notes = FileRepository.noteFiles(in: try FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil))
        XCTAssertEqual(FileRepository.noteFile(for: shot, in: notes)?.lastPathComponent, audio.lastPathComponent)
        XCTAssertEqual(FileRepository.noteFile(for: recordings.appendingPathComponent("Wimm_shot_screen1.heic"), in: notes)?.lastPathComponent, audio.lastPathComponent)
        XCTAssertEqual(FileRepository.noteFile(for: lone, in: notes)?.lastPathComponent, lone.lastPathComponent, "a standalone image is its own note")

        let store = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(stateStore: store, transport: transport)
        let id = try RecordingSyncMetadata.ensureSyncID(for: audio)
        try await store.enqueueUpload(syncId: id, localURL: shot)
        try await store.markUploaded(id, changeTag: "old", updatedAt: Date(), localModifiedAt: Date().addingTimeInterval(60))

        try await service.syncNow()
        XCTAssertEqual(transport.uploadedPrimaries, [audio.lastPathComponent])
        let entry = await store.entry(for: id)
        XCTAssertEqual(entry?.localRelativePath, FileStore.relativePath(for: audio))
        XCTAssertEqual(entry?.status, .uploaded)

        try await service.syncNow()
        XCTAssertEqual(transport.uploadedPrimaries.count, 1, "moved once, then an ordinary note")

        // Two media under one base: each stays what it is.
        let pdf = recordings.appendingPathComponent("Angebot.pdf")
        let docx = recordings.appendingPathComponent("Angebot.docx")
        try Data("pdf".utf8).write(to: pdf)
        try Data("docx".utf8).write(to: docx)
        let pdfID = try RecordingSyncMetadata.ensureSyncID(for: pdf)
        try await store.enqueueUpload(syncId: pdfID, localURL: pdf)
        try await service.uploadPending()
        XCTAssertEqual(transport.uploadedPrimaries.last, pdf.lastPathComponent)
        let pdfEntry = await store.entry(for: pdfID)
        XCTAssertEqual(pdfEntry?.localRelativePath, FileStore.relativePath(for: pdf))
    }

    /// A JPEG screenshot is a preview like `.heic`/`.png`: the ledger left
    /// on it moves to the audio, and the JPEG travels as the screenshot.
    func testJPEGScreenshotBesideAudioTravelsWithTheAudio() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recordings = FileStore.recordingsDirectory()
        let audio = recordings.appendingPathComponent("Wimm_jpeg.m4a")
        let shot = recordings.appendingPathComponent("Wimm_jpeg.jpeg")
        try Data("audio".utf8).write(to: audio)
        try Data("image".utf8).write(to: shot)
        XCTAssertTrue(FileStore.isDerivedPreviewImage(shot, sessionBase: "Wimm_jpeg"))

        let store = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(stateStore: store, transport: transport)
        let id = try RecordingSyncMetadata.ensureSyncID(for: audio)
        try await store.enqueueUpload(syncId: id, localURL: shot)
        try await store.markUploaded(id, changeTag: "old", updatedAt: Date(), localModifiedAt: Date().addingTimeInterval(60))

        try await service.syncNow()
        XCTAssertEqual(transport.uploadedPrimaries, [audio.lastPathComponent])
        XCTAssertEqual(transport.uploadedScreenshots, [[shot.lastPathComponent]])
        let entry = await store.entry(for: id)
        XCTAssertEqual(entry?.localRelativePath, FileStore.relativePath(for: audio))
    }

    func testLegacyDownloadedEntryIsBaselinedNotUploaded() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recording = FileStore.recordingsDirectory().appendingPathComponent("Wimm_from_phone.m4a")
        try Data("audio".utf8).write(to: recording)
        let syncId = try RecordingSyncMetadata.ensureSyncID(for: recording)
        let stateURL = base.appendingPathComponent("state.json")
        try await SyncStateStore(stateURL: stateURL).markDownloaded(
            syncId, localURL: recording, updatedAt: Date().addingTimeInterval(-86_400)
        )
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(stateStore: SyncStateStore(stateURL: stateURL), transport: transport)

        try await service.syncNow()
        try await service.syncNow()

        XCTAssertTrue(transport.uploaded.isEmpty)
    }

    func testUpdatedRemoteSidecarDoesNotRedownloadUnchangedAudio() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let name = "Wimm_same_audio"
        let audio = Data("audio-bytes".utf8)
        let primary = RecordingBundleFile(
            role: .primary, relativePath: "Recordings/\(name).m4a", fileName: "\(name).m4a",
            byteSize: UInt64(audio.count), modifiedAt: Date()
        )
        let metadata = RecordingBundleFile(
            role: .metadata, relativePath: "Recordings/\(name).meta.json", fileName: "\(name).meta.json",
            byteSize: 0, modifiedAt: Date()
        )
        let syncId = SyncRecordingID()
        let remote = RemoteRecordingBundle(
            manifest: RecordingBundleManifest(
                syncId: syncId, filenamePrefix: name, createdAt: Date(), updatedAt: Date(),
                originDeviceId: "iphone", files: [primary, metadata]
            ),
            files: [
                RemoteRecordingBundleFile(descriptor: primary, data: audio),
                RemoteRecordingBundleFile(
                    descriptor: metadata,
                    data: try JSONSerialization.data(withJSONObject: ["transcription": "new"])
                ),
            ]
        )
        let local = FileStore.recordingsDirectory().appendingPathComponent("\(name).m4a")
        try audio.write(to: local)
        _ = try RecordingSyncMetadata.setSyncID(syncId, for: local, now: Date())
        let stateURL = base.appendingPathComponent("state.json")
        try await SyncStateStore(stateURL: stateURL).markDownloaded(
            syncId, localURL: local, updatedAt: Date().addingTimeInterval(-3600)
        )
        let transport = FakeCloudTransport(remote: [remote])
        let service = CloudRecordingSyncService(stateStore: SyncStateStore(stateURL: stateURL), transport: transport)

        let changed = try await service.downloadRemoteChanges(fullScan: true)

        XCTAssertTrue(changed)
        XCTAssertEqual(transport.skippedFiles, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: local))
        ) as? [String: Any])
        XCTAssertEqual(json["transcription"] as? String, "new")
        XCTAssertEqual(try Data(contentsOf: local), audio)
    }

    /// One digit replaced: same byte count, different text. Size alone used to
    /// call the file unchanged and the edit never arrived.
    func testRemoteTextEditOfSameSizeIsDownloaded() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let name = "Wimm_same_size_text"
        let installedAt = Date().addingTimeInterval(-7200)
        let edited = Data("Hausnummer 18".utf8)
        let primary = RecordingBundleFile(
            role: .primary, relativePath: "Recordings/\(name).md", fileName: "\(name).md",
            byteSize: UInt64(edited.count), modifiedAt: Date().addingTimeInterval(-60)
        )
        let metadata = RecordingBundleFile(
            role: .metadata, relativePath: "Recordings/\(name).meta.json", fileName: "\(name).meta.json",
            byteSize: 0, modifiedAt: Date()
        )
        let syncId = SyncRecordingID()
        let remote = RemoteRecordingBundle(
            manifest: RecordingBundleManifest(
                syncId: syncId, filenamePrefix: name, createdAt: installedAt, updatedAt: Date(),
                originDeviceId: "iphone", files: [primary, metadata]
            ),
            files: [
                RemoteRecordingBundleFile(descriptor: primary, data: edited),
                RemoteRecordingBundleFile(descriptor: metadata, data: try JSONSerialization.data(withJSONObject: [:])),
            ]
        )
        let local = FileStore.recordingsDirectory().appendingPathComponent("\(name).md")
        try Data("Hausnummer 17".utf8).write(to: local)
        _ = try RecordingSyncMetadata.setSyncID(syncId, for: local, now: installedAt)
        XCTAssertTrue(FileStore.trySetFileDates(local, created: nil, modified: installedAt))
        let stateURL = base.appendingPathComponent("state.json")
        try await SyncStateStore(stateURL: stateURL).markDownloaded(
            syncId, localURL: local, updatedAt: installedAt
        )
        let transport = FakeCloudTransport(remote: [remote])
        let service = CloudRecordingSyncService(stateStore: SyncStateStore(stateURL: stateURL), transport: transport)

        _ = try await service.downloadRemoteChanges(fullScan: true)

        XCTAssertEqual(transport.skippedFiles, 0)
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "Hausnummer 18")
    }

    func testRemoteNameConflictDoesNotOverwriteLocalFile() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let local = FileStore.recordingsDirectory().appendingPathComponent("same-name.m4a")
        try Data("local".utf8).write(to: local)
        _ = try RecordingSyncMetadata.ensureSyncID(for: local)

        let remoteSyncId = SyncRecordingID()
        let descriptor = RecordingBundleFile(
            role: .primary,
            relativePath: FileStore.relativePath(for: local),
            fileName: local.lastPathComponent,
            byteSize: 6,
            modifiedAt: Date()
        )
        let manifest = RecordingBundleManifest(
            syncId: remoteSyncId,
            filenamePrefix: "same-name",
            createdAt: Date(),
            updatedAt: Date(),
            originDeviceId: "remote",
            files: [descriptor]
        )
        let remote = RemoteRecordingBundle(
            manifest: manifest,
            files: [RemoteRecordingBundleFile(descriptor: descriptor, data: Data("remote".utf8))]
        )
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: FakeCloudTransport(remote: [remote])
        )

        try await service.downloadRemoteChanges()

        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "local")
        let shortID = String(
            remoteSyncId.rawValue
                .replacingOccurrences(of: "-", with: "")
                .uppercased()
                .prefix(8)
        )
        let conflictFiles = try FileManager.default.contentsOfDirectory(at: FileStore.recordingsDirectory(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent == "same-name_\(shortID).m4a" }
        XCTAssertEqual(conflictFiles.count, 1)
        XCTAssertEqual(try String(contentsOf: conflictFiles[0], encoding: .utf8), "remote")
    }

    func testRemoteNameConflictRenamesWholeBundleAndRewritesMetadataPaths() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let local = FileStore.recordingsDirectory().appendingPathComponent("same-name.m4a")
        try Data("local".utf8).write(to: local)
        _ = try RecordingSyncMetadata.ensureSyncID(for: local)

        let remoteSyncId = SyncRecordingID(
            rawValue: "6A03CBEF-1234-5678-9ABC-DEF012345678"
        )
        let primaryDescriptor = RecordingBundleFile(
            role: .primary,
            relativePath: "Recordings/same-name.m4a",
            fileName: "same-name.m4a",
            byteSize: 6,
            modifiedAt: Date()
        )
        let metadataDescriptor = RecordingBundleFile(
            role: .metadata,
            relativePath: "Recordings/same-name.meta.json",
            fileName: "same-name.meta.json",
            byteSize: 0,
            modifiedAt: Date()
        )
        let attachmentDescriptor = RecordingBundleFile(
            role: .attachment,
            relativePath: "Recordings/same-name_Attach_photo.heic",
            fileName: "same-name_Attach_photo.heic",
            byteSize: 5,
            modifiedAt: Date()
        )
        let metadata: [String: Any] = [
            "recordingURL": "Recordings/same-name.m4a",
            "noteCard": ["note_file": "same-name.m4a"],
        ]
        let metadataData = try JSONSerialization.data(withJSONObject: metadata)
        let manifest = RecordingBundleManifest(
            syncId: remoteSyncId,
            filenamePrefix: "same-name",
            createdAt: Date(),
            updatedAt: Date(),
            originDeviceId: "remote",
            files: [primaryDescriptor, metadataDescriptor, attachmentDescriptor]
        )
        let remote = RemoteRecordingBundle(
            manifest: manifest,
            files: [
                RemoteRecordingBundleFile(
                    descriptor: primaryDescriptor,
                    data: Data("remote".utf8)
                ),
                RemoteRecordingBundleFile(
                    descriptor: metadataDescriptor,
                    data: metadataData
                ),
                RemoteRecordingBundleFile(
                    descriptor: attachmentDescriptor,
                    data: Data("image".utf8)
                ),
            ]
        )
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: FakeCloudTransport(remote: [remote])
        )

        try await service.downloadRemoteChanges()

        let renamedBase = "same-name_6A03CBEF"
        let remotePrimary = FileStore.recordingsDirectory()
            .appendingPathComponent("\(renamedBase).m4a")
        let remoteMetadata = FileStore.recordingsDirectory()
            .appendingPathComponent("\(renamedBase).meta.json")
        let remoteAttachment = FileStore.recordingsDirectory()
            .appendingPathComponent("\(renamedBase)_Attach_photo.heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: remotePrimary.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: remoteMetadata.path))
        // An old device's attachment file becomes a note of its own at once.
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteAttachment.path))
        let photos = try FileManager.default.contentsOfDirectory(atPath: FileStore.recordingsDirectory().path)
            .filter { $0.hasSuffix(".heic") }
        XCTAssertEqual(photos.count, 1, "\(photos)")
        let photoSidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: FileStore.metadataURL(
            forRecordingURL: FileStore.recordingsDirectory().appendingPathComponent(photos[0])))) as? [String: Any])
        let splitFrom = try XCTUnwrap(photoSidecar[AttachmentSplitMigration.splitFromKey] as? [String: Any])
        XCTAssertEqual(splitFrom["parentSidecar"] as? String, "\(renamedBase).meta.json")
        XCTAssertEqual(try Data(contentsOf: FileStore.recordingsDirectory().appendingPathComponent(photos[0])),
                       Data("image".utf8))

        let installedData = try Data(contentsOf: remoteMetadata)
        let installed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: installedData) as? [String: Any]
        )
        XCTAssertEqual(
            installed["recordingURL"] as? String,
            "Recordings/\(renamedBase).m4a"
        )
        XCTAssertEqual(
            (installed["noteCard"] as? [String: Any])?["note_file"] as? String,
            "\(renamedBase).m4a"
        )
        XCTAssertEqual(
            RecordingSyncMetadata.readSyncID(for: remotePrimary),
            remoteSyncId
        )
    }

    /// A device that still holds a note unsplit sends `attachments` back:
    /// install splits it, and the same bundle again (sync echo) changes nothing.
    func testInstalledSidecarWithAttachmentsIsSplitIntoNotesOfTheirOwn() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let syncId = SyncRecordingID(rawValue: "7B14DCF0-2345-6789-ABCD-EF0123456789")
        let primary = RecordingBundleFile(role: .primary, relativePath: "Recordings/Wimm_2026-03-02_10-00-00.m4a",
                                          fileName: "Wimm_2026-03-02_10-00-00.m4a", byteSize: 5, modifiedAt: Date())
        let metadata = RecordingBundleFile(role: .metadata, relativePath: "Recordings/Wimm_2026-03-02_10-00-00.meta.json",
                                           fileName: "Wimm_2026-03-02_10-00-00.meta.json", byteSize: 0, modifiedAt: Date())
        let photoName = "Wimm_2026-03-02_10-00-00_Attach_photo.heic"
        let photo = RecordingBundleFile(role: .attachment, relativePath: "Recordings/\(photoName)",
                                        fileName: photoName, byteSize: 5, modifiedAt: Date())
        let sidecar: [String: Any] = [
            "attachments": [["id": "5D3C2B1A-0000-4000-8000-000000000001", "type": "image",
                             "url": "Recordings/\(photoName)", "extractedText": "Табличка: Гартенштрассе"]],
        ]
        // Each round is a newer remote version, so the second one installs again.
        func bundle(_ round: Int) throws -> RemoteRecordingBundle { RemoteRecordingBundle(
            manifest: RecordingBundleManifest(syncId: syncId, filenamePrefix: "Wimm_2026-03-02_10-00-00",
                                              createdAt: Date(), updatedAt: Date().addingTimeInterval(Double(round) * 3600),
                                              originDeviceId: "phone",
                                              files: [primary, metadata, photo]),
            files: [
                RemoteRecordingBundleFile(descriptor: primary, data: Data("audio".utf8)),
                RemoteRecordingBundleFile(descriptor: metadata, data: try JSONSerialization.data(withJSONObject: sidecar)),
                RemoteRecordingBundleFile(descriptor: photo, data: Data("image".utf8)),
            ]
        ) }
        let recordings = FileStore.recordingsDirectory()
        func children() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: recordings.path)
                .filter { $0.hasSuffix(".heic") }.sorted()
        }
        func parent() throws -> [String: Any] {
            let data = try Data(contentsOf: recordings.appendingPathComponent("Wimm_2026-03-02_10-00-00.meta.json"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        for round in 1...2 {
            let service = CloudRecordingSyncService(
                stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state-\(round).json")),
                transport: FakeCloudTransport(remote: [try bundle(round)])
            )
            try await service.downloadRemoteChanges()

            XCTAssertNil(try parent()["attachments"], "round \(round)")
            let heics = try children()
            XCTAssertEqual(heics.count, 1, "round \(round): one note of its own, the echo removed: \(heics)")
            XCTAssertFalse(heics.contains(photoName), "round \(round)")
            let child = recordings.appendingPathComponent(try XCTUnwrap(heics.first))
            XCTAssertEqual(try Data(contentsOf: child), Data("image".utf8))
            let childData = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: child))
            let childMeta = try XCTUnwrap(JSONSerialization.jsonObject(with: childData) as? [String: Any])
            XCTAssertEqual((childMeta[AttachmentSplitMigration.splitFromKey] as? [String: Any])?["parentSidecar"] as? String,
                           "Wimm_2026-03-02_10-00-00.meta.json")
        }
    }

    func testRemoteAbsoluteDevicePathInstallsIntoLocalRecordingsDirectory() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let descriptor = RecordingBundleFile(
            role: .primary,
            relativePath: "/var/mobile/Containers/Shared/AppGroup/example/Wimm/Recordings/phone.m4a",
            fileName: "phone.m4a",
            byteSize: 5,
            modifiedAt: Date()
        )
        let manifest = RecordingBundleManifest(
            syncId: SyncRecordingID(),
            filenamePrefix: "phone",
            createdAt: Date(),
            updatedAt: Date(),
            originDeviceId: "iphone",
            files: [descriptor]
        )
        let remote = RemoteRecordingBundle(
            manifest: manifest,
            files: [RemoteRecordingBundleFile(descriptor: descriptor, data: Data("audio".utf8))]
        )
        let service = CloudRecordingSyncService(
            stateStore: SyncStateStore(stateURL: base.appendingPathComponent("state.json")),
            transport: FakeCloudTransport(remote: [remote])
        )

        try await service.downloadRemoteChanges()

        let installed = FileStore.recordingsDirectory().appendingPathComponent("phone.m4a")
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "audio")
    }

    func testBackfillDryRunDoesNotMutateMetadata() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let recording = FileStore.recordingsDirectory().appendingPathComponent("old.m4a")
        try Data("audio".utf8).write(to: recording)

        let service = RecordingSyncBackfillService()
        let summary = await service.run(options: RecordingSyncBackfillOptions(dryRun: true, limit: 1))

        XCTAssertEqual(summary.eligible, 1)
        XCTAssertNil(RecordingSyncMetadata.readSyncID(for: recording))
    }

    /// Every note gets `recordingId` when it is made, queued or not, and
    /// `readSyncID` falls back to it: the catch-up scan must go by the ledger.
    func testCatchUpQueuesNoteThatOnlyHasRecordingID() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        // What the CLI's `create_note` leaves: a file and its id, no queue entry.
        let note = try MarkdownNoteCapture.save(
            title: "Saved by an agent", markdown: "Body",
            directory: FileStore.recordingsDirectory(), date: Date())
        let noteID = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))
        XCTAssertNil(RecordingSyncMetadata.readExplicitSyncID(for: note))

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let service = CloudRecordingSyncService(stateStore: state, transport: FakeCloudTransport(remote: []))

        let queued = await service.enqueueUntracked()
        XCTAssertEqual(queued, 1)
        let entry = await state.entry(for: noteID)
        XCTAssertEqual(entry?.status, .pendingUpload)
        XCTAssertEqual(entry.map { FileStore.resolveRelativePath($0.localRelativePath).lastPathComponent }, note.lastPathComponent)

        // In the ledger now: the next scan leaves it alone.
        let again = await service.enqueueUntracked()
        XCTAssertEqual(again, 0)
        let entries = await state.snapshot().entries
        XCTAssertEqual(entries.count, 1)
    }

    /// A relay task draft does not wait for that scan: the notification
    /// extension leaves a hand-off, and a push pass queues and sends the note.
    func testRelayTaskDraftGoesUpInAPassWithoutFullScan() async throws {
        let base = try makeEnvIsolatedBase()
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        defer {
            unsetenv("WIMM_PRIVATE_MODE")
            tearDownBase(base)
        }

        let note = try putRelayNote("Сверь расписание парома на субботу.")
        ShareUploadHandoff.leave(for: note)
        let noteID = try XCTUnwrap(RecordingSyncMetadata.readSyncID(for: note))

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let transport = FakeCloudTransport()
        let service = CloudRecordingSyncService(stateStore: state, transport: transport)
        try await service.syncNow(recentOnly: true)

        XCTAssertEqual(transport.uploaded, [noteID])
        let entry = await state.entry(for: noteID)
        XCTAssertEqual(entry?.status, .uploaded)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0)
        // Still the same draft after the upload.
        XCTAssertEqual(PhoneTaskDraft.item(at: note)?.id.uuidString, noteID.rawValue)
    }

    func testCatchUpLeavesSplitOffNoteLocal() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        for (name, key) in [("split.png", AttachmentSplitMigration.splitFromKey), ("same-base.png", SameBaseSplit.splitKey)] {
            let file = FileStore.recordingsDirectory().appendingPathComponent(name)
            try Data("image".utf8).write(to: file)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { metadata in
                metadata[RecordingIdentity.metadataKey] = UUID().uuidString
                metadata[key] = ["sidecar": "parent.meta.json"]
                return true
            }
        }

        let state = SyncStateStore(stateURL: base.appendingPathComponent("state.json"))
        let service = CloudRecordingSyncService(stateStore: state, transport: FakeCloudTransport(remote: []))
        let queued = await service.enqueueUntracked()
        XCTAssertEqual(queued, 0)
        let entries = await state.snapshot().entries
        XCTAssertTrue(entries.isEmpty)

        let summary = await RecordingSyncBackfillService(stateStore: state).run(options: RecordingSyncBackfillOptions(dryRun: true))
        XCTAssertEqual(summary.splitOffLeft, 2)
        XCTAssertEqual(summary.eligible, 0)
    }

    func testBackfillSkipsRenderedPDFPreviewAsSeparateRecording() async throws {
        let base = try makeEnvIsolatedBase()
        defer { tearDownBase(base) }

        let pdf = FileStore.recordingsDirectory().appendingPathComponent("Scan_20150518_111223.pdf")
        try Data("%PDF".utf8).write(to: pdf)
        // First-page render written by DocumentImportService; ships as a .screenshot
        // inside the PDF's own bundle, so it must not be scanned as a primary too.
        try Data("preview".utf8).write(to: FileStore.screenshotURL(forRecordingURL: pdf))

        let service = RecordingSyncBackfillService()
        let summary = await service.run(options: RecordingSyncBackfillOptions(dryRun: true))

        XCTAssertEqual(summary.scanned, 1)
        XCTAssertEqual(summary.eligible, 1)
    }
}

private final class FakeCloudTransport: CloudRecordingSyncTransport, @unchecked Sendable {
    private let remote: [RemoteRecordingBundle]
    private(set) var uploaded: [SyncRecordingID] = []
    private(set) var uploadedPrimaries: [String] = []
    private(set) var uploadedScreenshots: [[String]] = []
    private(set) var fetchedBundles: [SyncRecordingID] = []
    private(set) var skippedFiles = 0

    init(remote: [RemoteRecordingBundle] = []) {
        self.remote = remote
    }

    func upload(bundle: LocalRecordingBundle) async throws -> String? {
        uploaded.append(bundle.manifest.syncId)
        uploadedPrimaries.append(bundle.manifest.files.first { $0.role == .primary }?.fileName ?? "")
        uploadedScreenshots.append(bundle.manifest.files.filter { $0.role == .screenshot }.map(\.fileName))
        return "fake-change-tag"
    }

    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary] {
        remote
            .filter { since == nil || $0.manifest.updatedAt > since! }
            .map {
                RemoteRecordingSummary(
                    syncId: $0.manifest.syncId,
                    updatedAt: $0.manifest.updatedAt,
                    isDeleted: $0.manifest.isDeleted,
                    filenamePrefix: $0.manifest.filenamePrefix
                )
            }
    }

    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle {
        fetchedBundles.append(syncId)
        guard let bundle = remote.first(where: { $0.manifest.syncId == syncId }) else {
            throw RecordingSyncError.invalidCloudPayload("no such record")
        }
        let kept = bundle.files.filter { !skipping(bundle.manifest, $0.descriptor) }
        skippedFiles += bundle.files.count - kept.count
        return RemoteRecordingBundle(manifest: bundle.manifest, files: kept)
    }

    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws {}
}
