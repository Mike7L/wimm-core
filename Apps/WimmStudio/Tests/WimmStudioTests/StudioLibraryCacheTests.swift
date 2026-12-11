import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// The full projection kept between launches (`StudioLibraryCache`), the
/// activation gate (`libraryMoved`), saves patched into the projection in
/// place, builds left for later steps and updates run one at a time.
/// Invented notes in a temporary folder listed by its own repository.
final class StudioLibraryCacheTests: XCTestCase {
    private var directory: URL!
    private var cacheFile: URL!

    override func setUpWithError() throws {
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLibraryCache_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        // The listing names files by their real path (`/private/var`).
        directory = StoragePaths.listingForm(of: created)
        cacheFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioLibraryCache_\(UUID().uuidString)/projection.bin", isDirectory: false)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: cacheFile.deletingLastPathComponent())
    }

    @discardableResult
    private func write(_ name: String, _ text: String? = nil) throws -> URL {
        let file = directory.appendingPathComponent(name)
        try (text ?? "Invented note \(name)").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// Eight named notes on June days of 2026 (local time), each with a sidecar.
    private func makeLibrary() throws -> [URL] {
        try (1...8).map {
            let file = try write(String(format: "Wimm_2026-06-%02d_10-00-00.txt", $0))
            FileStore.upsertMetadata(for: file, updates: ["inventedFixture": true])
            return file
        }
    }

    /// `bulk` nil: a reconcile builds every note itself.
    private func store(limit: Int = 3, cache: StudioLibraryCache? = nil,
                       metadata: MetadataRepository = MetadataRepository(),
                       bulk: TaskPriority? = nil) -> StudioLibraryStore {
        StudioLibraryStore(limit: limit, repository: FileRepository(directory: directory), metadata: metadata,
                           today: { nil }, cache: cache, watching: [directory], bulkPriority: bulk)
    }

    private func summary(_ entries: [StudioLibraryNote]) -> [String] {
        entries.map { "\($0.path)|\($0.studioTitle)|\($0.absoluteDate.timeIntervalSinceReferenceDate)|\($0.id)" }
    }

    // MARK: - File

    func testRecordsSurviveTheFileUnchanged() throws {
        let cache = StudioLibraryCache(file: cacheFile)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000.25)
        let notes = [
            StudioLibraryNote(id: UUID(), path: "/tmp/lib/Wimm_a.m4a", sidecar: .primary, absoluteDate: date,
                              studioTitle: "# Заголовок Придуманный текст", headLength: 11, kind: .voice, contentKind: .audio, minutes: 2.5),
            StudioLibraryNote(id: UUID(), path: "/tmp/lib/b.txt", sidecar: .legacy, absoluteDate: date,
                              studioTitle: "", kind: .text, contentKind: .text, minutes: 0.1),
            StudioLibraryNote(id: UUID(), path: "/tmp/other/c.pdf", sidecar: .other("/tmp/x/c.meta.json"),
                              absoluteDate: date, studioTitle: "PDF", kind: .pdf, contentKind: .pdf, minutes: 1),
            StudioLibraryNote(id: UUID(), path: "/tmp/other/d.heic", sidecar: .none, absoluteDate: date,
                              studioTitle: "Изображение", kind: .image, contentKind: .image, minutes: 0.5),
        ]
        var records = notes.enumerated().map { i, note in
            StudioLibraryCache.Record(path: note.path, stamps: StudioNoteStamps(low: UInt64(i), high: ~UInt64(i)),
                                      entry: note)
        }
        records.append(.init(path: "/tmp/lib/canceled.m4a", stamps: StudioNoteStamps(low: 9, high: 9), entry: nil))
        cache.save(records)

        let loaded = try XCTUnwrap(cache.load())
        XCTAssertEqual(loaded.count, records.count)
        for record in records {
            let back = try XCTUnwrap(loaded[record.path])
            XCTAssertEqual(back.stamps, record.stamps)
            XCTAssertEqual(back.entry, record.entry)
        }
        XCTAssertEqual(loaded["/tmp/lib/Wimm_a.m4a"]?.entry?.metadataPath, "/tmp/lib/Wimm_a.meta.json")
        XCTAssertEqual(loaded["/tmp/lib/b.txt"]?.entry?.metadataName, "b.metadata.json")
        XCTAssertNil(loaded["/tmp/other/d.heic"]?.entry?.metadataURL)
    }

    func testMissingDamagedOrOlderFileIsNothing() throws {
        let cache = StudioLibraryCache(file: cacheFile)
        XCTAssertNil(cache.load())
        let note = StudioLibraryNote(id: UUID(), path: "/tmp/lib/n.txt", sidecar: .primary, absoluteDate: Date(),
                                     studioTitle: "n", kind: .text, contentKind: .text, minutes: 1)
        cache.save([.init(path: note.path, stamps: StudioNoteStamps(low: 1, high: 2), entry: note)])
        XCTAssertNotNil(cache.load())
        // Another projection: a build whose notes would look different.
        XCTAssertNil(StudioLibraryCache(file: cacheFile, projection: StudioLibraryCache.projectionVersion + 1).load())

        let whole = try Data(contentsOf: cacheFile)
        try whole.prefix(whole.count - 3).write(to: cacheFile)
        XCTAssertNil(cache.load())
        try Data("not a cache".utf8).write(to: cacheFile)
        XCTAssertNil(cache.load())
    }

    // MARK: - Launch

    func testLaunchReusesTheCacheAndBuildsOnlyChangedNotesAndTheHUD() async throws {
        let files = try makeLibrary()
        let cache = StudioLibraryCache(file: cacheFile)
        let first = store(cache: cache)
        let cold = await first.update()
        XCTAssertEqual(cold.decoded, 8)
        await first.waitForCacheWrite()

        // The next launch: only the HUD slice is built in full.
        let metadata = MetadataRepository()
        let warm = await store(cache: cache, metadata: metadata).update()
        XCTAssertEqual(warm.decoded, 3)
        let reads = await metadata.sidecarReadCount
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(summary(warm.entries), summary(cold.entries))
        XCTAssertEqual(warm.recent.map(\.fileURL), cold.recent.map(\.fileURL))
        XCTAssertEqual(Set(warm.notesByURLPath.keys), Set(cold.notesByURLPath.keys))
        XCTAssertEqual(Set(warm.notesByMetadataName.keys), Set(cold.notesByMetadataName.keys))

        // An old note edited, one removed and one added while Studio was not running.
        try "Invented edited text".write(to: files[0], atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: files[1])
        let added = try write("Wimm_2026-05-30_10-00-00.txt")
        let again = await store(cache: cache).update()
        XCTAssertEqual(again.decoded, 3 + 2)
        XCTAssertEqual(again.entries.count, 8)
        XCTAssertEqual(again.entries.first { $0.path == files[0].path }?.studioTitle, "Invented edited text")
        XCTAssertFalse(again.entries.contains { $0.path == files[1].path })
        XCTAssertEqual(again.entries.first?.path, added.path)
    }

    func testCacheOfAnotherProjectionVersionIsRebuilt() async throws {
        _ = try makeLibrary()
        let old = store(cache: StudioLibraryCache(file: cacheFile, projection: 1))
        _ = await old.update()
        await old.waitForCacheWrite()
        let newer = await store(cache: StudioLibraryCache(file: cacheFile, projection: 2)).update()
        XCTAssertEqual(newer.decoded, 8)
    }

    /// The HUD slice is the newest notes by date, not by name: an imported file
    /// named in Cyrillic sorts after every `Wimm_` name but is older.
    func testFirstLoadHandsOverTheNewestNotesFirst() async throws {
        let older = try write("Яблоко.txt")
        try write("Wimm_2099-01-01_10-00-00.txt")
        try write("Wimm_2099-01-02_10-00-00.txt")
        try write("Wimm_2001-01-01_10-00-00.txt")
        let previews = PreviewLog()
        let snapshot = await store(limit: 2).update(preview: { await previews.add($0) })
        let preview = await previews.first
        let shown = try XCTUnwrap(preview).recent.map(\.fileURL.lastPathComponent)
        XCTAssertEqual(shown, ["Wimm_2099-01-01_10-00-00.txt", "Wimm_2099-01-02_10-00-00.txt"])
        XCTAssertEqual(snapshot.recent.map(\.fileURL.lastPathComponent), shown)
        XCTAssertEqual(snapshot.entries.count, 4)
        XCTAssertTrue(snapshot.entries.contains { $0.path == older.path })
    }

    // MARK: - Saves

    /// A save moves the changed notes in place; the list and both indexes end
    /// as a fresh reconcile of the same folder makes them.
    func testSavesPatchTheProjectionAsAReconcileWouldBuildIt() async throws {
        let files = try makeLibrary()
        let live = store()
        _ = await live.update()

        func assertMatchesFresh(_ snapshot: StudioLibraryStore.Snapshot, line: UInt = #line) async {
            let fresh = await store().update()
            XCTAssertEqual(snapshot.entries.map(\.path), fresh.entries.map(\.path), line: line)
            XCTAssertEqual(snapshot.entries.map(\.studioTitle), fresh.entries.map(\.studioTitle), line: line)
            XCTAssertEqual(snapshot.recent.map(\.fileURL), fresh.recent.map(\.fileURL), line: line)
            XCTAssertEqual(snapshot.notesByURLPath.mapValues(\.path), StudioNoteLink.index(snapshot.entries).mapValues(\.path),
                           line: line)
            XCTAssertEqual(snapshot.notesByMetadataName.mapValues(\.path),
                           StudioNoteLink.indexByMetadataName(snapshot.entries).mapValues(\.path), line: line)
        }

        try "Invented edited text".write(to: files[3], atomically: true, encoding: .utf8)
        let edited = await live.update(changedFiles: [files[3]])
        XCTAssertEqual(edited.decoded, 1)
        XCTAssertTrue(edited.entriesChanged)
        await assertMatchesFresh(edited)

        let added = try write("Wimm_2026-06-20_10-00-00.txt")
        let withNew = await live.update(changedFiles: [added])
        XCTAssertEqual(withNew.recent.last?.fileURL, added)
        await assertMatchesFresh(withNew)

        try FileManager.default.removeItem(at: files[7])
        let removed = await live.update(changedFiles: [files[7]])
        XCTAssertFalse(removed.entries.contains { $0.path == files[7].path })
        await assertMatchesFresh(removed)

        FileStore.upsertMetadata(for: files[5], updates: ["isCanceled": true])
        let canceled = await live.update(changedFiles: [files[5]])
        XCTAssertFalse(canceled.entries.contains { $0.path == files[5].path })
        await assertMatchesFresh(canceled)

        let unchanged = await live.update(changedFiles: [files[2]])
        XCTAssertEqual(unchanged.decoded, 0)
        XCTAssertFalse(unchanged.entriesChanged)
    }

    // MARK: - Builds left for later

    /// A reconcile with a bulk priority builds the HUD slice and leaves the
    /// rest to `buildMore`; a save in between is built at once and is not
    /// built again by a step.
    func testReconcileLeavesTheRestToStepsASaveGetsBetween() async throws {
        let files = try makeLibrary()
        let live = store(bulk: .utility)
        let first = await live.update()
        XCTAssertEqual(first.decoded, 3)
        XCTAssertEqual(first.unbuilt, 5)
        XCTAssertEqual(first.recent.map(\.fileURL), Array(files.suffix(3)))

        // A save while the rest is unbuilt: a new note and an old one edited.
        let added = try write("Wimm_2026-06-20_10-00-00.txt")
        try "Invented edited text".write(to: files[0], atomically: true, encoding: .utf8)
        let saved = await live.update(changedFiles: [added, files[0]])
        XCTAssertEqual(saved.decoded, 2)
        XCTAssertEqual(saved.unbuilt, 4)
        XCTAssertEqual(saved.recent.last?.fileURL, added)
        XCTAssertTrue(saved.entries.contains { $0.path == files[0].path })

        let step = await live.buildMore()
        XCTAssertEqual(step.decoded, 4)
        XCTAssertEqual(step.unbuilt, 0)
        XCTAssertTrue(step.entriesChanged)
        let fresh = await store().update()
        XCTAssertEqual(summary(step.entries), summary(fresh.entries))
        XCTAssertEqual(step.notesByURLPath.mapValues(\.path), StudioNoteLink.index(step.entries).mapValues(\.path))
        XCTAssertEqual(step.recent.map(\.fileURL), fresh.recent.map(\.fileURL))

        let nothing = await live.buildMore()
        XCTAssertEqual(nothing.decoded, 0)
        XCTAssertEqual(nothing.unbuilt, 0)
    }

    /// Two updates asked at once (a view task restarted while its first update
    /// still runs) run one after the other: the second sees the first's work.
    func testUpdatesAskedTogetherRunOneAfterTheOther() async throws {
        _ = try makeLibrary()
        let trash = StudioLibraryStore(limit: 0, repository: FileRepository(directory: directory), today: { nil })
        async let a = trash.update()
        async let b = trash.update()
        let (one, two) = await (a, b)
        XCTAssertEqual(one.entries.count, 8)
        XCTAssertEqual(two.entries.count, 8)
        XCTAssertEqual(one.decoded + two.decoded, 8)
        let again = await trash.update()
        XCTAssertEqual(again.entries.count, 8)
        XCTAssertEqual(again.decoded, 0)
    }

    /// The drain builds the rest after the reconcile: `waitUntilCurrent` ends
    /// with the reconcile, `waitUntilLoaded` with the whole library.
    @MainActor func testRecentNotesBuildsTheRestAfterTheRequests() async throws {
        let files = try makeLibrary()
        let recent = RecentNotes(limit: 3, store: store(bulk: .utility))
        recent.reload()
        await recent.waitUntilCurrent()
        XCTAssertEqual(recent.notes.map(\.fileURL), Array(files.suffix(3)))
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.allNotes.count, 8)
        XCTAssertEqual(recent.lastDecodedCount, 8)
        XCTAssertEqual(Set(recent.notesByURLPath.values.map(\.path)), Set(files.map(\.path)))
        XCTAssertFalse(recent.isLoading)
    }

    // MARK: - Activation gate

    func testGateOpensOnlyWhenTheFolderMovedOrTooLongAgo() async throws {
        let files = try makeLibrary()
        let live = store()
        let before = await live.libraryMoved()
        XCTAssertTrue(before, "no reconcile yet")
        _ = await live.update()
        var moved = await live.libraryMoved()
        XCTAssertFalse(moved)

        // A note added by another process.
        try write("Wimm_2026-06-21_10-00-00.txt")
        moved = await live.libraryMoved()
        XCTAssertTrue(moved)
        _ = await live.update()
        moved = await live.libraryMoved()
        XCTAssertFalse(moved)

        // A sidecar written the usual way (atomic rename).
        FileStore.upsertMetadata(for: files[0], updates: ["manualTitle": "Invented"])
        moved = await live.libraryMoved()
        XCTAssertTrue(moved)
        _ = await live.update()

        // A save names its files: it does not close or open the gate.
        _ = await live.update(changedFiles: [files[1]])
        moved = await live.libraryMoved()
        XCTAssertFalse(moved)

        // A file rewritten in place moves neither: it is seen once the gate is old.
        let handle = try FileHandle(forWritingTo: files[2])
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" appended".utf8))
        try handle.close()
        moved = await live.libraryMoved()
        XCTAssertFalse(moved)
        moved = await live.libraryMoved(now: Date().addingTimeInterval(StudioLibraryStore.gateMaxAge + 1))
        XCTAssertTrue(moved)
    }

    @MainActor func testActivationReloadRunsOnlyWhenTheLibraryMoved() async throws {
        _ = try makeLibrary()
        let recent = RecentNotes(limit: 3, store: store())
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.allNotes.count, 8)
        let revision = recent.revision

        recent.reloadIfLibraryMoved()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.revision, revision)
        XCTAssertFalse(recent.isLoading)

        // A note another process wrote while Studio was in the background.
        let outside = try write("Wimm_2026-06-30_10-00-00.txt")
        recent.reloadIfLibraryMoved()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.allNotes.count, 9)
        XCTAssertEqual(recent.notes.last?.fileURL, outside)
        XCTAssertGreaterThan(recent.revision, revision)
    }
}

private actor PreviewLog {
    private var snapshots: [StudioLibraryStore.Snapshot] = []
    func add(_ snapshot: StudioLibraryStore.Snapshot) { snapshots.append(snapshot) }
    var first: StudioLibraryStore.Snapshot? { snapshots.first }
}
