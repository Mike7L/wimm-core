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
        XCTAssertEqual(HUDNoteWindow.count(notes, minimum: 2, today: now, calendar: calendar), 3)
        XCTAssertEqual(HUDNoteWindow.count(notes, minimum: 4, today: now, calendar: calendar), 4)
        XCTAssertEqual(HUDNoteWindow.count(notes, minimum: 9, today: now, calendar: calendar), 5)
        XCTAssertEqual(HUDNoteWindow.count(notes, minimum: 1, today: nil, calendar: calendar), 1)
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
}
