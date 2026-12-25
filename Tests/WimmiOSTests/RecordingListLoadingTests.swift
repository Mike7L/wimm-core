import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmiOSApp

/// The list against the linked core on an invented library.
@MainActor
final class RecordingListLoadingTests: XCTestCase {
    private var core: RustCore!
    private var folder: URL { FileStore.recordingsDirectory() }

    override func setUp() async throws { core = try openTestLibrary() }
    override func tearDown() async throws { core = nil }

    @discardableResult
    private func writeNote(_ name: String, _ text: String? = nil) throws -> URL {
        let url = folder.appendingPathComponent(name + ".txt")
        try (text ?? name).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The first question of a load lists the folder, each later one reads up to 128 notes.
    private func makeList(_ device: Device? = nil) -> RecordingListModel {
        RecordingListModel(core: core, isRecording: { device?.asked() == true }, isInBackground: { device?.isInBackground == true })
    }

    func testCaptureDuringLoadShowsTheNewNoteAtOnceAndKeepsTheOthers() async throws {
        for index in 0..<290 { try writeNote("note-\(index)") }
        let device = Device(), state = makeList(device)
        var published: Task<Void, Never>?, isShown = false, new: URL?
        device.act = { turn in
            if turn == 2 {
                new = try? self.writeNote("new")
                published = Task { await state.publish(at: [new!]) }
            } else if turn == 4 {
                isShown = state.isLoading && state.recordings.contains { $0.fileURL == new }
            }
        }
        await state.reload()
        await published?.value

        XCTAssertTrue(isShown)
        XCTAssertEqual(state.recordings.count, 291)
        XCTAssertEqual(state.recordings.filter { $0.fileURL == new }.count, 1)
        XCTAssertFalse(state.isLoading)
    }

    func testFirstNotesAreVisibleBeforeTheWholePageIsRead() async throws {
        for index in 0..<200 { try writeNote("note-\(index)") }
        let device = Device(), state = makeList(device)
        var counts: [Int] = []
        device.act = { _ in counts.append(state.recordings.count) }
        XCTAssertTrue(state.isLoading)
        await state.reload()
        XCTAssertEqual(counts, [0, 0, 128])
        XCTAssertEqual(state.recordings.count, 200)
        XCTAssertFalse(state.isLoading)
    }

    /// Crash of 1.29 (2026-12-24): a deleted note stayed in the data until the reload ended.
    func testDeletedNoteLeavesAtOnceAndAnOlderLoadCannotBringItBack() async throws {
        let kept = try writeNote("kept"), deleted = try writeNote("deleted")
        let device = Device(), state = makeList(device)
        await state.publish(at: [deleted])
        device.act = { turn in
            guard turn == 2 else { return }
            state.withdraw(deleted.lastPathComponent)
            XCTAssertFalse(state.recordings.contains { $0.fileURL == deleted })
        }
        await state.reload()
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept], "the load that saw the file does not show it")
        await state.publish(at: [deleted])
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept], "nor does a late transcript")

        try FileManager.default.removeItem(at: deleted)
        await state.publishAfterMoving(deleted)
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept])
        let restored = try writeNote("deleted")
        await state.reload()
        XCTAssertEqual(Set(state.recordings.map(\.fileURL)), [kept, restored])
    }

    func testAPageThatEndsDuringTheMoveDoesNotShowTheDeletedNote() async throws {
        let urls = try (0..<(RecordingListModel.pageSize + 5)).map { try writeNote(String(format: "note-%04d", $0)) }
        let device = Device(), state = makeList(device)
        await state.reload()
        let deleted = try XCTUnwrap(state.recordings.first)
        state.withdraw(deleted.id)
        try FileManager.default.removeItem(at: deleted.fileURL)
        var moved: Task<Void, Never>?
        device.act = { _ in if moved == nil { moved = Task { await state.publishAfterMoving(deleted.fileURL) } } }
        await state.showMore()
        XCTAssertFalse(state.recordings.contains { $0.id == deleted.id })
        await moved?.value
        XCTAssertEqual(state.recordings.count, urls.count - 1)
        XCTAssertFalse(state.recordings.contains { $0.id == deleted.id })
    }

    func testNoteThatCouldNotBeMovedComesBack() async throws {
        let url = try writeNote("stays"), state = makeList()
        await state.reload()
        state.withdraw(url.lastPathComponent)
        XCTAssertTrue(state.recordings.isEmpty)
        await state.publishAfterMoving(url)
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
    }

    func testNewerReloadWinsOverTheOneItInterrupts() async throws {
        let old = try writeNote("old")
        let device = Device(), state = makeList(device)
        var newer: Task<Void, Never>?, replacement: URL?
        device.act = { turn in
            guard turn == 2 else { return }
            try? FileManager.default.removeItem(at: old)
            replacement = try? self.writeNote("replacement")
            newer = Task { await state.reload() }
        }
        await state.reload()
        await newer?.value
        XCTAssertEqual(state.recordings.map(\.fileURL), [replacement])
        XCTAssertFalse(state.isLoading)
    }

    /// Heat 2026-11-26: a cold launch read every note of the library. Only the newest page is
    /// read; scrolling adds a page, a search reads the rest.
    func testListReadsOnlyTheNewestPageUntilAskedForMore() async throws {
        let page = RecordingListModel.pageSize, total = page * 2 + 5
        let ids = try Set((0..<total).map { try writeNote(String(format: "note-%04d", $0)).lastPathComponent })
        let state = makeList()
        await state.reload()
        XCTAssertEqual(state.recordings.count, page)
        XCTAssertEqual(state.notes(ids).count, page + 1, "one more says that there is another page")
        XCTAssertTrue(state.hasMore)

        await state.showMore()
        XCTAssertEqual(state.recordings.count, page * 2)
        XCTAssertEqual(state.notes(ids).count, page * 2 + 1)
        XCTAssertTrue(state.hasMore)

        await state.setScope(.search)
        XCTAssertEqual(state.recordings.count, total)
        XCTAssertFalse(state.hasMore)
        await state.showMore()
        XCTAssertEqual(state.recordings.count, total)
    }

    func testFilterPagesOlderMatchesWithoutReadingOtherNotes() async throws {
        let page = RecordingListModel.pageSize
        for index in 0..<(page + 10) {
            try Data().write(to: folder.appendingPathComponent(String(format: "Wimm_2025-01-01_10-00-00_%08d.jpg", index)))
        }
        let texts = try Set((0..<400).map {
            try writeNote(String(format: "Wimm_2025-02-01_10-00-00_%08d", $0)).lastPathComponent
        })
        let state = makeList()
        func photos() -> Int { state.recordings.filter { $0.facets.kind == .photo }.count }
        await state.reload()
        XCTAssertEqual(photos(), 0)
        await state.setScope(.browse(.photo))
        XCTAssertEqual(photos(), page)
        XCTAssertEqual(state.notes(texts).count, page + 1, "no text beyond the first page is opened")
        XCTAssertTrue(state.hasMore)
        await state.showMore()
        XCTAssertEqual(photos(), page + 10)
        XCTAssertFalse(state.hasMore)
        await state.setScope(.browse(.voice))
        XCTAssertEqual(state.recordings.count, page)
        XCTAssertFalse(state.hasMore)
        await state.setScope(.browse(.all))
        XCTAssertTrue(state.hasMore)
        await state.setScope(.search)
        XCTAssertEqual(state.recordings.count, page + 410)
    }

    func testUnchangedLoadDoesNotPublishTheListAgain() async throws {
        for index in 0..<140 { try writeNote("note-\(index)") }
        let state = makeList()
        await state.reload()
        XCTAssertEqual(state.recordings.count, 140)
        let revision = state.revision
        await state.reload()
        await state.reload(all: true)
        XCTAssertEqual(state.revision, revision)
    }

    func testRepeatLoadTakesWhatChanged() async throws {
        for index in 0..<30 { try writeNote("note-\(index)") }
        let state = makeList()
        await state.reload()
        let edited = try writeNote("note-7", "edited body text"), added = try writeNote("added")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("note-3.txt"))
        await state.reload()
        XCTAssertEqual(state.recordings.count, 30)
        XCTAssertEqual(state.recordings.first { $0.fileURL == edited }?.titlePreview, "edited body text")
        XCTAssertTrue(state.recordings.contains { $0.fileURL == added })
        XCTAssertFalse(state.recordings.contains { $0.id == "note-3.txt" })
    }

    func testRepublishWinsOverARowThatALoadHasRead() async throws {
        let url = try writeNote("note", "before")
        let device = Device(), state = makeList(device)
        var published: Task<Void, Never>?
        device.act = { turn in
            guard turn == 2 else { return }
            published = Task {
                _ = try? self.writeNote("note", "after")
                await state.publish(at: [url])
            }
        }
        await state.reload()
        await published?.value
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["after"])
        await state.reload()
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["after"])
    }

    func testOlderPublicationCannotOverwriteNewerEdit() async throws {
        let url = try writeNote("note", "original"), state = makeList()
        let older = Task { await state.publish(at: [url]) }
        await Task.yield()
        try writeNote("note", "edited")
        await state.publish(at: [url])
        await older.value
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["edited"])
    }

    func testImportedNoteUsesCaptureDateBeforeAndAfterReload() async throws {
        let url = try writeNote("Wimm_2024-04-02_10-20-30_12345678")
        let captured = try XCTUnwrap(FileStore.recordingDateFromFileName(url))
        let state = makeList()
        await state.publish(at: [url])
        XCTAssertEqual(state.recordings.first?.timestamp, captured)
        await state.reload()
        XCTAssertEqual(state.recordings.first?.timestamp, captured)
    }

    func testPublishedAudioIsTheSameAfterAReload() async throws {
        let url = folder.appendingPathComponent("audio.aac")
        try Data().write(to: url)
        try putSidecar(["transcription": ["transcript": "file text", "provider": "parakeet", "audioDurationSec": 8.5]], for: url)
        let state = makeList()
        await state.publish(at: [url])
        let first = try XCTUnwrap(state.recordings.first)
        XCTAssertEqual(first.durationSeconds, 8.5)
        XCTAssertEqual(first.facets, RecordingFacets(kind: .voice, needsRun: false))
        XCTAssertEqual(first.titlePreview, "file text")
        await state.reload()
        XCTAssertEqual(state.recordings, [first])
    }

    func testAudioListUsesStoredDurationEvenWhenAudioCannotBeOpened() async throws {
        let url = folder.appendingPathComponent("unfinished.m4a")
        try Data().write(to: url)
        try putFinishedRecording(url, duration: 42)
        let state = makeList()
        await state.reload()
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
        XCTAssertEqual(state.recordings.first?.durationSeconds, 42)
    }

    /// Reading the library beside a recording is the CPU burst iOS kills the app for.
    func testNothingButASavedNoteIsReadBesideARecording() async throws {
        let old = try writeNote("old")
        let device = Device(), state = makeList(device)
        device.isRecording = true
        await state.reload()
        XCTAssertTrue(state.recordings.isEmpty)
        XCTAssertTrue(state.isWaiting)
        XCTAssertTrue(state.isLoading, "not an empty library")
        do {
            _ = try await state.untranscribed()
            XCTFail("Expected a refusal")
        } catch {}

        let new = try writeNote("new")
        await state.publish(at: [new])
        XCTAssertEqual(state.recordings.map(\.fileURL), [new])
        device.isRecording = false
        await state.recordingEnded()
        XCTAssertEqual(Set(state.recordings.map(\.fileURL)), [old, new])
        XCTAssertFalse(state.isWaiting)
        XCTAssertFalse(state.isLoading)
    }

    func testTheRestIsReadWhenTheAppIsOpenAgain() async throws {
        for index in 0..<200 { try writeNote("note-\(index)") }
        let device = Device(), state = makeList(device)
        device.act = { turn in if turn == 3 { device.isInBackground = true } }
        await state.reload()
        XCTAssertEqual(state.recordings.count, 128)
        XCTAssertTrue(state.isLoading)
        XCTAssertFalse(state.isWaiting)
        device.isInBackground = false
        await state.reload()
        XCTAssertEqual(state.recordings.count, 200)
        XCTAssertFalse(state.isLoading)
    }

    func testAFailedLoadIsToldAndKeepsTheList() async throws {
        let without = RecordingListModel(core: nil)
        await without.reload()
        XCTAssertNotNil(without.failure)
        XCTAssertFalse(without.isLoading)

        let url = try writeNote("note"), state = makeList()
        await state.reload()
        let away = folder.deletingLastPathComponent().appendingPathComponent("Away")
        try FileManager.default.moveItem(at: folder, to: away)
        await state.reload()
        XCTAssertNotNil(state.failure)
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
        try FileManager.default.moveItem(at: away, to: folder)
        await state.reload()
        XCTAssertNil(state.failure)
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
    }

    /// A row has only the start of a note; a search looks through all of its text.
    func testAnEditDeepInANoteIsSearchedAgain() async throws {
        let start = String(repeating: "слово ", count: 100)
        let url = try writeNote("note", start + "ПРИСТАНЬ"), state = makeList()
        await state.setScope(.search)
        let before = try await state.find("пристань")
        XCTAssertEqual(before, [url.lastPathComponent])

        let revision = state.revision
        try writeNote("note", start + "маяк")
        await state.publish(at: [url])
        XCTAssertGreaterThan(state.revision, revision)
        let gone = try await state.find("пристань"), after = try await state.find("маяк")
        XCTAssertEqual(gone, [])
        XCTAssertEqual(after, [url.lastPathComponent])
    }

    func testTrashIsGroupedByTheDayOfTheDeletion() async throws {
        let trash = FileStore.trashDirectory()
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let deleted = [("a", "2026-12-20T10:00:00Z"), ("b", "2026-12-22T10:00:00Z"), ("c", "2026-12-22T10:05:00Z")]
        for (name, date) in deleted {
            let url = trash.appendingPathComponent("Wimm_2026-12-01_10-00-00_\(name)0000000.txt")
            try name.write(to: url, atomically: true, encoding: .utf8)
            try putSidecar(["trashed": true, "trashedAt": date], for: url)
        }
        let groups = try await TrashDayGroup.load(with: core)
        XCTAssertEqual(groups.map { $0.items.map(\.recording.titlePreview) }, [["c", "b"], ["a"]])
        XCTAssertEqual(groups.first?.items.first?.deletedAt, ISO8601.parseEither("2026-12-22T10:05:00Z"))
        do {
            _ = try await TrashDayGroup.load(with: nil)
            XCTFail("A Trash that cannot be read is not an empty one")
        } catch {}
    }
}

/// What the list asks the phone before each question to the core. `act` gets the question's number, from 1.
@MainActor
private final class Device {
    var isRecording = false
    var isInBackground = false
    var act: ((Int) -> Void)?
    private var turn = 0

    func asked() -> Bool {
        turn += 1
        act?(turn)
        return isRecording
    }
}
