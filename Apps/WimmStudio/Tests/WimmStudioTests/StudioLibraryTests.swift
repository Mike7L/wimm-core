import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// The loop of `RecentNotes` over the real core, on invented libraries.
@MainActor
final class StudioLibraryTests: XCTestCase {
    /// Named notes, one a day in June 2026 unless told otherwise.
    @discardableResult
    private func write(_ names: [String], in library: URL) throws -> [URL] {
        try names.map { name in
            let file = library.appendingPathComponent(name)
            try "Invented note \(name)".write(to: file, atomically: true, encoding: .utf8)
            return file
        }
    }

    private func june(_ days: ClosedRange<Int>) -> [String] { days.map { String(format: "Wimm_2026-06-%02d_10-00-00.txt", $0) } }

    private func names(_ notes: [StudioLibraryNote]) -> [String] { notes.map(\.fileName) }

    func testReloadsCoalesceAndLaterChangesUpdate() async throws {
        let library = try openTestLibrary()
        let file = try write(june(1...1), in: library)[0]
        let recent = RecentNotes(limit: 1)
        for _ in 0..<20 { recent.reload(changedFiles: [file]) }
        await recent.waitUntilLoaded()
        XCTAssertFalse(recent.isLoading)
        XCTAssertEqual(recent.allNotes.count, 1)
        XCTAssertEqual(recent.revision, 1)
        try "two".write(to: file, atomically: true, encoding: .utf8)
        recent.reload(changedFiles: [file])
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.first?.shownText, "two")
        XCTAssertEqual(recent.allNotes.first?.studioTitle, "two")
    }

    func testTheListIsOldestFirstAndItsLinksFollowEverySave() async throws {
        let library = try openTestLibrary()
        let files = try write(june(1...8), in: library)
        for file in files { try putSidecar(["inventedFixture": true], for: file) }
        let recent = RecentNotes(limit: 3)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(names(recent.allNotes), june(1...8))
        XCTAssertEqual(recent.notes.map(\.file), june(6...8))
        XCTAssertEqual(StudioNoteLink.resolve(files[0], in: recent.notesByURLPath)?.fileName, files[0].lastPathComponent)
        XCTAssertEqual(StudioNoteLink.resolve(FileStore.metadataURL(forRecordingURL: files[0]), in: recent.notesByURLPath)?.fileName,
                       files[0].lastPathComponent)
        XCTAssertEqual(recent.notesByMetadataName["Wimm_2026-06-01_10-00-00.meta.json"]?.fileURL, files[0])

        let added = try write(["Wimm_2026-06-20_10-00-00.txt"], in: library)[0]
        try FileManager.default.removeItem(at: files[1])
        try putSidecar(["isCanceled": true], for: files[2])
        recent.reload(changedFiles: [added, files[1], files[2]])
        await recent.waitUntilCurrent()
        XCTAssertEqual(names(recent.allNotes), june(1...1) + june(4...8) + [added.lastPathComponent])
        XCTAssertEqual(recent.notes.last?.fileURL, added)
        XCTAssertNotNil(StudioNoteLink.resolve(added, in: recent.notesByURLPath))
        XCTAssertNil(StudioNoteLink.resolve(files[1], in: recent.notesByURLPath))
        XCTAssertNil(recent.notesByMetadataName["Wimm_2026-06-03_10-00-00.meta.json"])
    }

    func testTheHUDGrowsByPagesAndGoesBack() async throws {
        let library = try openTestLibrary()
        try write(june(1...5), in: library)
        let recent = RecentNotes(limit: 2)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), june(4...5))
        XCTAssertTrue(recent.hasOlderHUDNotes)
        recent.showOlderInHUD()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), june(1...5))
        XCTAssertFalse(recent.hasOlderHUDNotes)
        recent.resetHUDWindow()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), june(4...5))
        XCTAssertTrue(recent.hasOlderHUDNotes)
    }

    func testTheHUDKeepsEveryNoteOfToday() async throws {
        let library = try openTestLibrary()
        let day = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let today = (0..<5).map { String(format: "Wimm_%04d-%02d-%02d_00-00-%02d.txt", day.year!, day.month!, day.day!, $0) }
        try write(june(1...3) + today, in: library)
        let recent = RecentNotes(limit: 2)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), today)
    }

    func testALightStudioKeepsOnlyTheNewestNotes() async throws {
        let library = try openTestLibrary()
        let files = try write(june(2...4), in: library)
        try putSidecar(["isCanceled": true], for: files[0])
        let recent = RecentNotes(limit: 2, keep: .newest)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), june(3...4))
        // Only a canceled note is older: nothing to scroll back to.
        XCTAssertFalse(recent.hasOlderHUDNotes)

        let older = try write(june(1...1), in: library)
        recent.reload(changedFiles: older)
        await recent.waitUntilLoaded()
        XCTAssertTrue(recent.hasOlderHUDNotes)
        recent.showOlderInHUD()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.notes.map(\.file), june(1...1) + june(3...4))
        XCTAssertFalse(recent.hasOlderHUDNotes)
        XCTAssertTrue(recent.allNotes.isEmpty)
        XCTAssertTrue(recent.notesByURLPath.isEmpty)
        XCTAssertTrue(recent.notesByMetadataName.isEmpty)
    }

    /// More notes than two steps read: whoever waits for a saved note waits for that note only.
    func testASaveGetsInBeforeTheRestOfTheLibrary() async throws {
        let library = try openTestLibrary()
        let files = try write((0..<400).map { String(format: "Wimm_2026-05-%02d_%02d-%02d-00.txt", 1 + $0 / 100, $0 % 100 / 10, $0 % 10) }, in: library)
        let recent = RecentNotes(limit: 3)
        recent.reload()
        // The oldest one, as when a light Studio hands a note over to the full one.
        recent.reload(changedFiles: [files[0]])
        await recent.waitUntilCurrent()
        XCTAssertNotNil(StudioNoteLink.resolve(files[0], in: recent.notesByURLPath))
        XCTAssertEqual(recent.notes.count, 3)
        XCTAssertEqual(names(recent.allNotes.suffix(3)), recent.notes.map(\.file))

        let added = try write(june(1...1), in: library)
        recent.reload(changedFiles: added)
        await recent.waitUntilCurrent()
        XCTAssertEqual(recent.notes.last?.fileURL, added[0])
        XCTAssertNotNil(StudioNoteLink.resolve(added[0], in: recent.notesByURLPath))

        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.allNotes.count, 401)
        XCTAssertEqual(Set(names(recent.allNotes)).count, 401)
        XCTAssertFalse(recent.isLoading)
    }

    func testComingToTheFrontReadsOnlyWhatOthersWrote() async throws {
        let library = try openTestLibrary()
        try write(june(1...3), in: library)
        let recent = RecentNotes(limit: 3)
        recent.reload()
        await recent.waitUntilLoaded()
        let revision = recent.revision
        recent.reloadIfLibraryMoved()
        XCTAssertFalse(recent.isLoading)
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.revision, revision)

        let outside = try write(june(9...9), in: library)[0]
        recent.reloadIfLibraryMoved()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.allNotes.count, 4)
        XCTAssertEqual(recent.notes.last?.fileURL, outside)
        XCTAssertGreaterThan(recent.revision, revision)
    }

    /// A folder that is away for a moment is not an empty library.
    func testAFailureKeepsTheNotesAndSaysSo() async throws {
        let library = try openTestLibrary()
        try write(june(1...2), in: library)
        let recent = RecentNotes(limit: 1)
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertNil(recent.errorMessage)

        let away = library.deletingLastPathComponent().appendingPathComponent("Away")
        try FileManager.default.moveItem(at: library, to: away)
        recent.reload()
        await recent.waitUntilCurrent()
        XCTAssertNotNil(recent.errorMessage)
        XCTAssertFalse(recent.isLoading)
        XCTAssertEqual(names(recent.allNotes), june(1...2))
        XCTAssertEqual(recent.notes.map(\.file), june(2...2))

        try FileManager.default.moveItem(at: away, to: library)
        let added = try write(june(3...3), in: library)
        recent.reloadIfLibraryMoved()
        await recent.waitUntilLoaded()
        XCTAssertNil(recent.errorMessage)
        XCTAssertEqual(recent.notes.last?.fileURL, added[0])
        XCTAssertEqual(recent.allNotes.count, 3)
    }

    /// A new view tells the newest rows first: the list on the screen must not shrink to them.
    func testAViewThatIsGoneIsReplacedWithoutEmptyingTheList() async throws {
        struct Nothing: Decodable {}
        let library = try openTestLibrary()
        let files = try write((0..<300).map { String(format: "Wimm_2026-05-%02d_%02d-%02d-00.txt", 1 + $0 / 100, $0 % 100 / 10, $0 % 10) }, in: library)
        let recent = RecentNotes(limit: 3)
        recent.reload()
        await recent.waitUntilLoaded()
        let _: Nothing = try XCTUnwrap(RustCore.current).ask("library_close", ["view": 1])
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertNotNil(recent.errorMessage)
        XCTAssertEqual(recent.allNotes.count, 300)

        try FileManager.default.removeItem(at: files[0])
        let added = try write(june(1...1), in: library)[0]
        recent.reload()
        await recent.waitUntilCurrent()
        XCTAssertGreaterThanOrEqual(recent.allNotes.count, 300)
        await recent.waitUntilLoaded()
        XCTAssertNil(recent.errorMessage)
        XCTAssertEqual(names(recent.allNotes), files.dropFirst().map(\.lastPathComponent) + [added.lastPathComponent])
    }

    /// The first Studio leaves its rows on the disk. The next one starts to read before anybody asks, and still knows
    /// what was written before it was asked.
    func testAnEarlyStartKnowsWhatWasWrittenMeanwhile() async throws {
        let library = try openTestLibrary()
        let files = try write(june(1...8), in: library)
        let first = RecentNotes(limit: 3)
        first.reload()
        await first.waitUntilLoaded()
        let rows = StoragePaths.baseDirectory().appendingPathComponent("Cache/StudioLibrary/rows.json")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: rows.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: rows.path))

        try write(["Wimm_2026-06-20_10-00-00.txt"], in: library)
        try FileManager.default.removeItem(at: files[0])
        let next = RecentNotes(limit: 3)
        next.listEarly()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(next.allNotes.isEmpty && !next.isLoading, "nothing is shown before it is asked for")
        try write(["Wimm_2026-06-21_10-00-00.txt"], in: library)
        next.reload()
        await next.waitUntilLoaded()
        let expected = june(2...8) + ["Wimm_2026-06-20_10-00-00.txt", "Wimm_2026-06-21_10-00-00.txt"]
        XCTAssertEqual(names(next.allNotes), expected)
        XCTAssertEqual(next.notes.map(\.file), Array(expected.suffix(3)))
        XCTAssertNil(next.errorMessage)
    }

    func testWithoutACoreTheListSaysSo() async {
        RustCore.current = nil
        let recent = RecentNotes()
        recent.reload()
        await recent.waitUntilLoaded()
        XCTAssertEqual(recent.errorMessage, NoteReadError(code: "no_core").localizedDescription)
        let early = RecentNotes()
        early.listEarly()
        early.reload()
        await early.waitUntilLoaded()
        XCTAssertEqual(early.errorMessage, recent.errorMessage)
    }

    func testDocumentCitedNotesIgnoresUncitedRecordingsAndUpdatesCitedOnes() async throws {
        let id = UUID(), date = Date(timeIntervalSince1970: 1_800_000_000)
        let citedPath = "/tmp/Recordings/Wimm_2026-11-01_10-00-00_CITED.aac"
        let citedV1 = StudioLibraryNote.sample(citedPath, at: date, preview: "First cited text", id: id)
        let uncitedV1 = StudioLibraryNote.sample("/tmp/Recordings/Wimm_2026-12-01_17-45-17_NEW.aac", at: date, preview: "Brand new recording")
        let citedV2 = StudioLibraryNote.sample(citedPath, at: date, preview: "Updated cited text", id: id)

        let markdown = """
        # Test

        A paragraph citing one note [S1].

        [S1]: Recordings/Wimm_2026-11-01_10-00-00_CITED.meta.json
        """
        try useBuiltCore()
        let document = try await PersonalDocument(text: markdown)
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
