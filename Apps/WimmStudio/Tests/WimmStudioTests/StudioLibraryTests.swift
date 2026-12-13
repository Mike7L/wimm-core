import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioLibraryTests: XCTestCase {
    @MainActor func testIncrementalUpdatesDeletionAndBoundedProjection() async throws {
        let root = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = "StudioFixture_" + UUID().uuidString
        var files: [URL] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: file)) } }
        for i in 0..<5 {
            let file = root.appendingPathComponent("\(prefix)_\(i).txt")
            files.append(file)
            try String(repeating: "large text ", count: 10000).write(to: file, atomically: true, encoding: .utf8)
            FileStore.upsertMetadata(for: file, updates: ["manualTitle": "Old manual title", "noteCard": ["schema": Schemas.noteCard, "note_file": file.lastPathComponent, "title": "Title \(i)", "summary": "Summary \(i)"]])
        }
        let metadata = MetadataRepository()
        // Fixture notes are dated now: no "today" rule, or all five would stay.
        let store = StudioLibraryStore(limit: 2, metadata: metadata, today: { nil })
        let first = await store.update(changedFiles: Set(files))
        XCTAssertEqual(first.entries.count, 5)
        XCTAssertEqual(first.recent.count, 2)
        XCTAssertEqual(first.decoded, 5)
        let initialReads = await metadata.sidecarReadCount
        XCTAssertEqual(initialReads, 5)
        XCTAssertTrue(first.recent.allSatisfy { $0.metadataSearchText.isEmpty })
        XCTAssertTrue(first.entries.allSatisfy { $0.studioTitle.hasPrefix("large text ") && $0.studioTitle.hasSuffix("…") })
        XCTAssertTrue(first.entries.allSatisfy { $0.minutes > 1 })
        let unchanged = await store.update(changedFiles: Set(files))
        XCTAssertEqual(unchanged.decoded, 0)
        let unchangedReads = await metadata.sidecarReadCount
        XCTAssertEqual(unchangedReads, initialReads)
        try "Changed text".write(to: files[0], atomically: true, encoding: .utf8)
        let changed = await store.update(changedFiles: [files[0]])
        XCTAssertEqual(changed.decoded, 1)
        let changedReads = await metadata.sidecarReadCount
        XCTAssertEqual(changedReads - unchangedReads, 1)
        XCTAssertEqual(changed.entries.first(where: { $0.fileURL == files[0] })?.studioTitle, "Changed text")
        let victim = try XCTUnwrap(changed.recent.last?.fileURL)
        try FileManager.default.removeItem(at: victim)
        let deleted = await store.update(changedFiles: [victim])
        XCTAssertEqual(deleted.entries.count, 4)
        XCTAssertEqual(deleted.recent.count, 2)
        XCTAssertFalse(deleted.entries.contains { $0.fileURL == victim })
    }

    @MainActor func testReloadsCoalesceAndLaterChangesUpdate() async throws {
        let root = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("StudioCoalesce_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "one".write(to: file, atomically: true, encoding: .utf8)
        let recent = RecentNotes(limit: 1)
        for _ in 0..<20 { recent.reload(changedFiles: [file]) }
        await recent.waitUntilLoaded()
        XCTAssertFalse(recent.isLoading)
        XCTAssertEqual(recent.allNotes.count, 1)
        XCTAssertEqual(recent.revision, 1)
        try "two".write(to: file, atomically: true, encoding: .utf8)
        recent.reload(changedFiles: [file])
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.first?.text, "two")
        XCTAssertEqual(recent.lastDecodedCount, 1)
    }

    @MainActor func testHUDKeepsTodayOrTheLastThirtyAndGrowsByPages() async throws {
        let root = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = "StudioHUDWindow_" + UUID().uuidString
        var files: [URL] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        for i in 0..<5 {
            let file = root.appendingPathComponent("\(prefix)_\(i).txt")
            files.append(file)
            try "note \(i)".write(to: file, atomically: true, encoding: .utf8)
        }
        // Not today: only the minimum stays; scrolling back adds a page.
        let past = StudioLibraryStore(limit: 2, today: { Date().addingTimeInterval(86_400 * 3) })
        let first = await past.update(changedFiles: Set(files))
        XCTAssertEqual(first.recent.count, 2)
        let grown = await past.update(changedFiles: [], limit: 4)
        XCTAssertEqual(grown.recent.count, 4)
        XCTAssertEqual(grown.decoded, 2)
        XCTAssertEqual(grown.recent.map(\.fileURL), first.entries.suffix(4).map(\.fileURL))
        // Today: every note of the day stays, above the minimum.
        let today = StudioLibraryStore(limit: 2, today: { Date() })
        let todays = await today.update(changedFiles: Set(files))
        XCTAssertEqual(todays.recent.count, 5)
    }

    func testHUDWindowCountsTodayFromTheNewestEnd() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = calendar.startOfDay(for: now)
        let dates = [-86_400.0 * 2, -60, 60, 120, 180].map { start.addingTimeInterval($0) }
        let notes = dates.enumerated().map { i, date in
            StudioLibraryNote(Note(id: UUID(), index: i, fileURL: URL(fileURLWithPath: "/tmp/hud-\(i).txt"),
                                    fileCreated: date, start: 0, end: 0, text: "n", isFailed: false, hasRaw: false))
        }
        XCTAssertEqual(HUDNoteWindow(minimum: 2, today: now, calendar: calendar).count(notes, date: \.absoluteDate), 3)
        XCTAssertEqual(HUDNoteWindow(minimum: 4, today: now, calendar: calendar).count(notes, date: \.absoluteDate), 4)
        XCTAssertEqual(HUDNoteWindow(minimum: 9, today: now, calendar: calendar).count(notes, date: \.absoluteDate), 5)
        XCTAssertEqual(HUDNoteWindow(minimum: 1, today: nil, calendar: calendar).count(notes, date: \.absoluteDate), 1)
    }

    @MainActor func testLibraryStorePreindexesNotesAndReportsUnchangedEntries() async throws {
        let root = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("StudioIndex_\(UUID().uuidString).txt")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: file))
        }
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let store = StudioLibraryStore(limit: 2, today: { nil })
        let first = await store.update(changedFiles: [file])
        XCTAssertTrue(first.entriesChanged)
        XCTAssertNotNil(first.notesByURLPath[file.standardizedFileURL.path])
        let metaName = file.deletingPathExtension().lastPathComponent + ".meta.json"
        XCTAssertNotNil(first.notesByMetadataName[metaName])

        let second = await store.update(changedFiles: [file])
        XCTAssertFalse(second.entriesChanged)
        XCTAssertEqual(second.notesByMetadataName[metaName]?.fileURL, file)
    }

    func testDocumentCitedNotesIgnoresUncitedRecordingsAndUpdatesCitedOnes() {
        let citedURL = URL(fileURLWithPath: "/tmp/Recordings/Wimm_2026-11-01_10-00-00_CITED.aac")
        let citedMeta = URL(fileURLWithPath: "/tmp/Recordings/Wimm_2026-11-01_10-00-00_CITED.meta.json")
        let uncitedURL = URL(fileURLWithPath: "/tmp/Recordings/Wimm_2026-12-01_17-45-17_NEW.aac")
        let uncitedMeta = URL(fileURLWithPath: "/tmp/Recordings/Wimm_2026-12-01_17-45-17_NEW.meta.json")
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let citedV1 = StudioLibraryNote(Note(
            id: UUID(), index: 0, fileURL: citedURL,
            fileCreated: date, start: 0, end: 10, text: "First cited text",
            isFailed: false, metadataURL: citedMeta, hasRaw: false))
        let uncitedV1 = StudioLibraryNote(Note(
            id: UUID(), index: 1, fileURL: uncitedURL,
            fileCreated: date, start: 0, end: 10, text: "Brand new recording",
            isFailed: false, metadataURL: uncitedMeta, hasRaw: false))
        let citedV2 = StudioLibraryNote(Note(
            id: citedV1.id, index: 0, fileURL: citedURL,
            fileCreated: date, start: 0, end: 10, text: "Updated cited text",
            isFailed: false, metadataURL: citedMeta, hasRaw: false))

        let markdown = """
        # Test

        A paragraph citing one note [S1].

        [S1]: Recordings/Wimm_2026-11-01_10-00-00_CITED.meta.json
        """
        let document = PersonalDocument(text: markdown)
        let refs = StudioDocumentCitedNotes.References.extract(from: document, baseURL: URL(fileURLWithPath: "/tmp"))
        XCTAssertEqual(refs.metadataNames, ["Wimm_2026-11-01_10-00-00_CITED.meta.json"])

        let before = StudioDocumentCitedNotes.resolve(
            references: refs,
            notesByMetadataName: StudioNoteLink.indexByMetadataName([citedV1]),
            notesByURLPath: StudioNoteLink.index([citedV1])
        )
        let afterUncited = StudioDocumentCitedNotes.resolve(
            references: refs,
            notesByMetadataName: StudioNoteLink.indexByMetadataName([citedV1, uncitedV1]),
            notesByURLPath: StudioNoteLink.index([citedV1, uncitedV1])
        )
        // Adding a brand-new uncited recording produces an identical value, so
        // StudioDocumentView does not re-render when new notes are captured or transcribed.
        XCTAssertEqual(before, afterUncited)

        let afterCitedUpdate = StudioDocumentCitedNotes.resolve(
            references: refs,
            notesByMetadataName: StudioNoteLink.indexByMetadataName([citedV2, uncitedV1]),
            notesByURLPath: StudioNoteLink.index([citedV2, uncitedV1])
        )
        XCTAssertNotEqual(before, afterCitedUpdate)
        XCTAssertEqual(afterCitedUpdate.byMetadataName["Wimm_2026-11-01_10-00-00_CITED.meta.json"]?.studioTitle,
                       "Updated cited text")
    }

    // MARK: - HUD-only projection (light Studio)

    /// A flat fixture folder listed by its own `FileRepository`: named notes on
    /// fixed days of June 2026 (local time), one canceled, one dated by its
    /// creation time only. Invented texts.
    private struct HUDFixture {
        let directory: URL
        let plain: URL
        let canceled: URL

        static let reference: Date = {
            var parts = DateComponents(); parts.year = 2026; parts.month = 6; parts.day = 15; parts.hour = 12
            return Calendar.current.date(from: parts)!
        }()

        init() throws {
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("StudioHUDOnly_\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            // The listing names files by their real path (`/private/var`).
            directory = StoragePaths.listingForm(of: created)
            var stamps = (5...12).map { String(format: "2026-06-%02d_10-00-00", $0) }
            stamps += ["2026-06-15_09-00-00", "2026-06-15_10-00-00", "2026-06-15_11-00-00", "2026-06-15_11-30-00"]
            for stamp in stamps { try Self.write("Wimm_\(stamp).txt", in: directory) }
            canceled = directory.appendingPathComponent("Wimm_2026-06-15_11-30-00.txt")
            FileStore.upsertMetadata(for: canceled, updates: ["isCanceled": true])
            plain = try Self.write("plain-note.txt", in: directory)
        }

        @discardableResult
        static func write(_ name: String, in directory: URL) throws -> URL {
            let file = directory.appendingPathComponent(name)
            try "Invented note \(name)".write(to: file, atomically: true, encoding: .utf8)
            return file
        }

        func file(_ stamp: String) -> URL { directory.appendingPathComponent("Wimm_\(stamp).txt") }

        func store(_ projection: StudioLibraryStore.Projection, limit: Int,
                   today: @escaping @Sendable () -> Date? = { nil }) -> StudioLibraryStore {
            StudioLibraryStore(limit: limit, projection: projection,
                               repository: FileRepository(directory: directory), today: today)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private func assertSameHUD(_ hud: StudioLibraryStore.Snapshot, _ full: StudioLibraryStore.Snapshot,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(hud.recent.map(\.fileURL), full.recent.map(\.fileURL), file: file, line: line)
        XCTAssertEqual(hud.recent.map(\.text), full.recent.map(\.text), file: file, line: line)
        XCTAssertEqual(hud.recent.map(\.absoluteDate), full.recent.map(\.absoluteDate), file: file, line: line)
        XCTAssertEqual(hud.hasOlder, full.hasOlder, file: file, line: line)
        // No whole-library projection in the light Studio.
        XCTAssertTrue(hud.entries.isEmpty, file: file, line: line)
        XCTAssertFalse(hud.entriesChanged, file: file, line: line)
        XCTAssertTrue(hud.notesByURLPath.isEmpty, file: file, line: line)
        XCTAssertTrue(hud.notesByMetadataName.isEmpty, file: file, line: line)
    }

    func testHUDOnlyMatchesFullProjectionAndSkipsCanceledNotes() async throws {
        let fixture = try HUDFixture()
        defer { fixture.remove() }
        let full = fixture.store(.full, limit: 3)
        let hud = fixture.store(.hudOnly, limit: 3)
        let fullFirst = await full.update()
        let hudFirst = await hud.update()
        assertSameHUD(hudFirst, fullFirst)
        XCTAssertEqual(hudFirst.recent.map(\.fileURL),
                       [fixture.file("2026-06-15_10-00-00"), fixture.file("2026-06-15_11-00-00"), fixture.plain])
        XCTAssertFalse(hudFirst.recent.contains { $0.fileURL == fixture.canceled })
        XCTAssertTrue(hudFirst.hasOlder)
        // The three shown, the canceled one walked past, one probe behind them.
        XCTAssertEqual(hudFirst.decoded, 5)
        XCTAssertEqual(fullFirst.decoded, 13)

        let again = await hud.update()
        XCTAssertEqual(again.decoded, 0)
        XCTAssertEqual(again.revision, hudFirst.revision)
        XCTAssertEqual(again.recent.map(\.fileURL), hudFirst.recent.map(\.fileURL))
    }

    func testHUDOnlyKeepsEveryNoteOfToday() async throws {
        let fixture = try HUDFixture()
        defer { fixture.remove() }
        let today: @Sendable () -> Date? = { HUDFixture.reference }
        let fullSnapshot = await fixture.store(.full, limit: 1, today: today).update()
        let hudSnapshot = await fixture.store(.hudOnly, limit: 1, today: today).update()
        assertSameHUD(hudSnapshot, fullSnapshot)
        // Three named notes of the day (the canceled one left out) and the newer plain one.
        XCTAssertEqual(hudSnapshot.recent.count, 4)
    }

    func testHUDOnlyShowsOlderPagesBuildingOnlyTheNewNotes() async throws {
        let fixture = try HUDFixture()
        defer { fixture.remove() }
        let full = fixture.store(.full, limit: 3)
        let hud = fixture.store(.hudOnly, limit: 3)
        _ = await full.update()
        _ = await hud.update()
        let fullGrown = await full.update(changedFiles: [], limit: 6)
        let hudGrown = await hud.update(changedFiles: [], limit: 6)
        assertSameHUD(hudGrown, fullGrown)
        XCTAssertEqual(hudGrown.recent.count, 6)
        // 06-15 09:00 was the probe; 06-12 and 06-11 are new, 06-10 the new probe.
        XCTAssertEqual(hudGrown.decoded, 3)
        let fullAll = await full.update(changedFiles: [], limit: 20)
        let hudAll = await hud.update(changedFiles: [], limit: 20)
        assertSameHUD(hudAll, fullAll)
        XCTAssertEqual(hudAll.recent.count, 12)
        XCTAssertFalse(hudAll.hasOlder)
        let fullBack = await full.update(changedFiles: [], limit: 3)
        let hudBack = await hud.update(changedFiles: [], limit: 3)
        assertSameHUD(hudBack, fullBack)
        XCTAssertEqual(hudBack.decoded, 0)
    }

    func testHUDOnlyTargetedReloadAddsAndRemovesFiles() async throws {
        let fixture = try HUDFixture()
        defer { fixture.remove() }
        let full = fixture.store(.full, limit: 3)
        let hud = fixture.store(.hudOnly, limit: 3)
        _ = await full.update()
        _ = await hud.update()

        let added = try HUDFixture.write("Wimm_2026-06-16_08-00-00.txt", in: fixture.directory)
        let fullAdded = await full.update(changedFiles: [added])
        let hudAdded = await hud.update(changedFiles: [added])
        assertSameHUD(hudAdded, fullAdded)
        XCTAssertEqual(hudAdded.recent.map(\.fileURL),
                       [fixture.file("2026-06-15_11-00-00"), added, fixture.plain])
        // Only the new note is built; the one it pushed out is the probe now.
        XCTAssertEqual(hudAdded.decoded, 1)

        try FileManager.default.removeItem(at: fixture.plain)
        let fullDeleted = await full.update(changedFiles: [fixture.plain])
        let hudDeleted = await hud.update(changedFiles: [fixture.plain])
        assertSameHUD(hudDeleted, fullDeleted)
        XCTAssertFalse(hudDeleted.recent.contains { $0.fileURL == fixture.plain })
        XCTAssertGreaterThan(hudDeleted.revision, hudAdded.revision)

        try "Invented edited text".write(to: added, atomically: true, encoding: .utf8)
        let fullEdited = await full.update(changedFiles: [added])
        // A caller may name the file through the `/var` symlink; it is the same note.
        let viaSymlink = URL(fileURLWithPath: added.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        let hudEdited = await hud.update(changedFiles: [viaSymlink])
        assertSameHUD(hudEdited, fullEdited)
        XCTAssertEqual(hudEdited.recent.last?.text, "Invented edited text")
        XCTAssertEqual(hudEdited.decoded, 1)
    }

    @MainActor func testHUDOnlyRecentNotesReportsOlderNotesWithoutIndexes() async throws {
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioHUDOlder_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        let directory = StoragePaths.listingForm(of: created)
        defer { try? FileManager.default.removeItem(at: directory) }
        let canceled = try HUDFixture.write("Wimm_2026-06-02_10-00-00.txt", in: directory)
        FileStore.upsertMetadata(for: canceled, updates: ["isCanceled": true])
        try HUDFixture.write("Wimm_2026-06-03_10-00-00.txt", in: directory)
        try HUDFixture.write("Wimm_2026-06-04_10-00-00.txt", in: directory)
        let store = StudioLibraryStore(limit: 2, projection: .hudOnly,
                                       repository: FileRepository(directory: directory), today: { nil })
        let recent = RecentNotes(limit: 2, store: store)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.count, 2)
        // Only a canceled note is older: nothing to scroll back to.
        XCTAssertFalse(recent.hasOlderHUDNotes)
        XCTAssertTrue(recent.allNotes.isEmpty)
        XCTAssertTrue(recent.notesByURLPath.isEmpty)
        XCTAssertTrue(recent.notesByMetadataName.isEmpty)

        let older = try HUDFixture.write("Wimm_2026-06-01_10-00-00.txt", in: directory)
        recent.reload(changedFiles: [older])
        await recent.waitUntilLoaded()
        XCTAssertTrue(recent.hasOlderHUDNotes)
        recent.showOlderInHUD()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.fileURL).first, older)
        XCTAssertFalse(recent.hasOlderHUDNotes)
        XCTAssertTrue(recent.allNotes.isEmpty)
    }

    func testHUDOnlyNoteDateIsNoteBuildersDate() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioHUDDate_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let named = try HUDFixture.write("Wimm_2026-06-03_10-11-12.txt", in: directory)
        let plain = try HUDFixture.write("plain.txt", in: directory)
        for file in [named, plain] {
            let note = await NoteBuilder.build(file: file, index: 0, metaRepo: MetadataRepository(),
                                               transcriptRepo: TranscriptRepository(), includeSearchMetadata: false)
            let date = try XCTUnwrap(StudioLibraryStore.noteDate(of: file, checkExists: true))
            XCTAssertEqual(date.timeIntervalSinceReferenceDate, note.absoluteDate.timeIntervalSinceReferenceDate,
                           accuracy: 0.000_001)
        }
        XCTAssertEqual(StudioLibraryStore.noteDate(of: named, checkExists: false),
                       FileStore.recordingDateFromFileName(named))
        XCTAssertNil(StudioLibraryStore.noteDate(of: directory.appendingPathComponent("gone.txt"), checkExists: true))
    }
}
