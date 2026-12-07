import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class RecordingBundleSnapshotTests: XCTestCase {
    private var base: URL!
    private var recordings: URL { FileStore.recordingsDirectory() }
    private var previousBase: String?
    private let builder = RecordingBundleBuilder(originDeviceId: "snapshot-test")

    override func setUpWithError() throws {
        previousBase = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        base = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-snapshot-\(UUID().uuidString)")
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
    }

    override func tearDownWithError() throws {
        if let previousBase { setenv("WIMM_BASE_DIR", previousBase, 1) } else { unsetenv("WIMM_BASE_DIR") }
        try FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private func touch(_ name: String) throws -> URL {
        let url = recordings.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func identify(_ recording: URL) throws {
        try RecordingSyncMetadata.ensureSyncID(for: recording)
    }

    /// Pre-optimization discovery, retained here as an independent equivalence oracle.
    /// Only directory listings are counted; metadata reads/stats remain real filesystem I/O.
    private func legacyFiles(for recording: URL, listings: inout Int) throws -> [RecordingBundleFile] {
        var seen = Set<String>()
        var members: [(URL, RecordingBundleFileRole)] = []
        func append(_ url: URL, _ role: RecordingBundleFileRole) {
            let resolved = StoragePaths.listingForm(of: url)
            if FileManager.default.fileExists(atPath: resolved.path), seen.insert(resolved.path).inserted {
                members.append((resolved, role))
            }
        }
        append(recording, .primary)
        let meta = FileStore.metadataURL(forRecordingURL: recording)
        append(meta, .metadata)
        for url in FileStore.legacyScreenshotURLs(forRecordingURL: recording) { append(url, .screenshot) }
        let main = FileStore.screenshotURL(forRecordingURL: recording)
        let screen = recording.deletingPathExtension().lastPathComponent + "_screen1.heic"
        if !FileManager.default.fileExists(atPath: main.path),
           !FileManager.default.fileExists(atPath: recording.deletingLastPathComponent().appendingPathComponent(screen).path) {
            listings += 1
        }
        for url in FileStore.allScreenshotURLs(forRecordingURL: recording) { append(url, .screenshot) }
        return try members.map { url, role in
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return RecordingBundleFile(role: role, relativePath: FileStore.relativePath(for: url), fileName: url.lastPathComponent,
                                       byteSize: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
                                       modifiedAt: attrs[.modificationDate] as? Date ?? Date())
        }
    }

    func testBundleMembersAndManifestMatchLegacyDiscovery() throws {
        let names = ["audio.m4a", "document.pdf", "standalone.heic", "standalone-png.png", "fallback.txt", "screens.txt", "legacy.txt"]
        let primaries = try names.map { try touch($0) }
        try touch("audio.heic")
        try touch("audio.png")
        try touch("audio_screen1.heic")
        try touch("audio_screen2.heic")
        try touch("audio_screen4.heic") // the gap at 3 still ends the screen sequence
        try touch("audio_micro.m4a")
        try touch("audio_mini.m4a")
        try touch("orphan_micro.m4a")
        try touch("document.heic")
        try touch("fallback_Attach_screenshot_B.HEIC")
        try touch("fallback_Attach_screenshot_A.heic")
        try touch("screens_screen1.heic")
        try touch("screens_Attach_screenshot_A.heic")
        try touch("audio_Attach_clip.txt")
        try touch("audio_Attach_no-metadata.bin")
        // Preserve legacy .metadata.json selection as well.
        try FileStore.mutateSidecar(at: recordings.appendingPathComponent("legacy.metadata.json")) { $0["title"] = "legacy"; return true }
        for primary in primaries { try identify(primary) }
        let snapshot = RecordingBundleDirectorySnapshot()
        var legacyListings = 0
        for primary in primaries {
            let bundle = try builder.build(for: primary, assignSyncID: false, directorySnapshot: snapshot)
            let expected = try legacyFiles(for: primary, listings: &legacyListings)
            XCTAssertEqual(Set(bundle.manifest.files), Set(expected), primary.lastPathComponent)
            XCTAssertEqual(bundle.manifest.updatedAt, expected.map(\.modifiedAt).max())
            XCTAssertEqual(bundle.manifest.syncId, RecordingSyncMetadata.readSyncID(for: primary))
            XCTAssertEqual(bundle.manifest.schemaVersion, 1)
            XCTAssertEqual(bundle.manifest.filenamePrefix, primary.deletingPathExtension().lastPathComponent)
            XCTAssertEqual(bundle.manifest.originDeviceId, "snapshot-test")
            let inspected = builder.inspect(for: primary, directorySnapshot: snapshot)
            XCTAssertNil(inspected.error)
            XCTAssertEqual(inspected.fileCount, expected.count)
            XCTAssertEqual(inspected.totalBytes, expected.reduce(UInt64(0)) { $0 + $1.byteSize })
            // One note = one media: old-form `_Attach_` files are never bundled.
            XCTAssertFalse(bundle.manifest.files.contains { $0.role == .attachment || $0.fileName.contains("_Attach_") },
                           primary.lastPathComponent)
        }
        // Collecting a bundle asks for its files by name: the folder is never listed.
        XCTAssertEqual(snapshot.directoryEnumerationCount, 0)
        XCTAssertThrowsError(try builder.build(for: recordings.appendingPathComponent("orphan_micro.m4a"), assignSyncID: true))
    }

    func testRefreshesAfterAddRemoveRenameAndSidecarChanges() throws {
        let primary = try touch("live.txt")
        try identify(primary)
        let snapshot = RecordingBundleDirectorySnapshot()
        let initial = try builder.build(for: primary, assignSyncID: true, directorySnapshot: snapshot)
        let sidecar = FileStore.metadataURL(forRecordingURL: primary)
        let sidecarData = try Data(contentsOf: sidecar)
        _ = try builder.build(for: primary, assignSyncID: true, directorySnapshot: snapshot)
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarData) // no sync timestamp rewrite
        let newMain = try touch("live.heic")
        let newScreen = try touch("live_screen1.heic")
        let added = try builder.build(for: primary, assignSyncID: true, directorySnapshot: snapshot)
        XCTAssertEqual(added.files.count, initial.files.count + 2)
        XCTAssertTrue(added.files.contains { $0.url == newMain && $0.descriptor.role == .screenshot })
        XCTAssertTrue(added.files.contains { $0.url == newScreen && $0.descriptor.role == .screenshot })
        try FileManager.default.removeItem(at: newMain)
        let renamed = recordings.appendingPathComponent("live.heic")
        try FileManager.default.moveItem(at: newScreen, to: renamed)
        let changed = try builder.build(for: primary, assignSyncID: false, directorySnapshot: snapshot)
        XCTAssertFalse(changed.files.contains { $0.url == newScreen })
        XCTAssertTrue(changed.files.contains { $0.url == renamed && $0.descriptor.role == .screenshot })
        // Sidecar `attachments` is split on sync install, never bundled from.
        let external = base.appendingPathComponent("external.txt")
        try Data("new external attachment".utf8).write(to: external)
        try FileStore.mutateSidecar(at: sidecar) { $0["attachments"] = [["url": external.absoluteString]]; return true }
        let edited = try builder.build(for: primary, assignSyncID: false, directorySnapshot: snapshot)
        XCTAssertFalse(edited.files.contains { $0.url == external })
        XCTAssertEqual(snapshot.directoryEnumerationCount, 0)
    }

    func testMutationDuringCollectionRetriesAndContinuousChurnFails() throws {
        let snapshot = RecordingBundleDirectorySnapshot()
        var attempts = 0
        let names: Set<String> = try snapshot.withUnchangedDirectory(recordings) {
            attempts += 1
            if attempts == 1 { try touch("arrived_file.txt") }
            return Set(try FileManager.default.contentsOfDirectory(atPath: recordings.path))
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(names.contains("arrived_file.txt"))
        XCTAssertThrowsError(try snapshot.withUnchangedDirectory(recordings) {
            try touch("churn-\(UUID().uuidString).txt")
        })
        XCTAssertEqual(snapshot.directoryEnumerationCount, 0)
    }

    /// The names are listed for the one caller that needs them all, once per
    /// version of the directory.
    func testFileURLsAreListedOncePerDirectoryVersion() throws {
        try touch("first.txt")
        let snapshot = RecordingBundleDirectorySnapshot()
        XCTAssertTrue(try snapshot.fileURLs(in: recordings).contains { $0.lastPathComponent == "first.txt" })
        _ = try snapshot.fileURLs(in: recordings)
        XCTAssertEqual(snapshot.directoryEnumerationCount, 1)
        try touch("second.txt")
        let names = Set(try snapshot.fileURLs(in: recordings).map(\.lastPathComponent))
        XCTAssertTrue(names.isSuperset(of: ["first.txt", "second.txt"]))
        XCTAssertEqual(snapshot.directoryEnumerationCount, 2)
    }

    /// A listed file is named as a file, so nothing has to ask the disk
    /// whether it is a folder.
    func testListedURLsAreFileURLsWithoutATrailingSlash() throws {
        try touch("plain.txt")
        let listed = try RecordingBundleDirectorySnapshot().fileURLs(in: recordings)
        let plain = try XCTUnwrap(listed.first { $0.lastPathComponent == "plain.txt" })
        XCTAssertFalse(plain.hasDirectoryPath)
        XCTAssertEqual(plain.path, recordings.appendingPathComponent("plain.txt").path)
    }

    func testBackfillKeepsPrimaryAnchorsAndQueuesPreparedBatch() async throws {
        for name in ["document.pdf", "document.heic", "standalone.heic", "audio.m4a", "audio_micro.m4a", "orphan_mini.m4a"] { try touch(name) }
        let state = SyncStateStore(stateURL: base.appendingPathComponent("ledger.json"))
        let service = RecordingSyncBackfillService(builder: builder, stateStore: state)
        let snapshot = RecordingBundleDirectorySnapshot()
        let result = await service.run(options: RecordingSyncBackfillOptions(dryRun: false), directorySnapshot: snapshot)
        XCTAssertEqual(snapshot.directoryEnumerationCount, 1) // the candidates; a build lists nothing
        XCTAssertEqual(result.scanned, 3)
        XCTAssertEqual(result.enqueued, 3)
        XCTAssertEqual(result.failed, 0)
        let queued = await state.entries(with: [.pendingUpload])
        XCTAssertEqual(Set(queued.map { FileStore.resolveRelativePath($0.localRelativePath).lastPathComponent }), ["document.pdf", "standalone.heic", "audio.m4a"])
    }

    func testBackfillSinceAndLimitUseCachedFileDatesInAscendingOrder() async throws {
        let old = try touch("old.txt")
        let first = try touch("first.txt")
        let last = try touch("last.txt")
        for (url, stamp) in [(old, 100.0), (first, 200.0), (last, 300.0)] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: stamp)], ofItemAtPath: url.path)
        }
        let state = SyncStateStore(stateURL: base.appendingPathComponent("ledger.json"))
        let service = RecordingSyncBackfillService(builder: builder, stateStore: state)
        let result = await service.run(options: RecordingSyncBackfillOptions(dryRun: false, limit: 1, since: Date(timeIntervalSince1970: 150)))
        XCTAssertEqual(result.scanned, 2)
        XCTAssertEqual(result.enqueued, 1)
        let queued = await state.entries(with: [.pendingUpload])
        XCTAssertEqual(queued.map { FileStore.resolveRelativePath($0.localRelativePath).lastPathComponent }, ["first.txt"])
        XCTAssertNil(RecordingSyncMetadata.readSyncID(for: old))
        XCTAssertNil(RecordingSyncMetadata.readSyncID(for: last))
    }

    /// Opt-in wall-clock probe on an isolated 15,399-file catalog, never the library.
    func testRepresentativeBatchBenchmark() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WIMM_SYNC_BUNDLE_BENCHMARK"] == "1")
        var primaries: [URL] = []
        for i in 0..<200 {
            let primary = try touch(String(format: "Wimm_2026-05-31_10-00-00_%03d.txt", i))
            try touch(primary.deletingPathExtension().lastPathComponent + "_screen1.heic")
            try identify(primary)
            primaries.append(primary)
        }
        for i in 600..<15_399 { try touch(String(format: "Wimm_2025-01-01_12-00-00_filler_%05d.m4a", i)) }
        var oldTimes: [Double] = [], newTimes: [Double] = []
        for _ in 0..<3 {
            var oldCount = 0
            var expected: [Set<RecordingBundleFile>] = []
            var start = Date()
            for url in primaries {
                expected.append(try autoreleasepool { Set(try legacyFiles(for: url, listings: &oldCount)) })
            }
            oldTimes.append(Date().timeIntervalSince(start))
            let snapshot = RecordingBundleDirectorySnapshot()
            start = Date()
            for (i, url) in primaries.enumerated() {
                let bundle = try autoreleasepool { try builder.build(for: url, assignSyncID: true, directorySnapshot: snapshot) }
                XCTAssertEqual(Set(bundle.manifest.files), expected[i])
            }
            newTimes.append(Date().timeIntervalSince(start))
            XCTAssertEqual(oldCount, 400)
            XCTAssertEqual(snapshot.directoryEnumerationCount, 0)
        }
        print("SYNC_BUNDLE_BENCHMARK files=15399 batch=200 legacy_discovery_seconds=\(oldTimes) indexed_build_seconds=\(newTimes) listings=400->0")
    }
}
