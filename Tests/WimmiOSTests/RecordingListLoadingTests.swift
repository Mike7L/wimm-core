import XCTest
import WimmDomain
@testable import WimmiOSApp

@MainActor
final class RecordingListLoadingTests: XCTestCase {
    private var base: URL!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    private func writeNote(_ name: String) throws -> URL {
        let url = FileStore.recordingsDirectory().appendingPathComponent(name + ".txt")
        try name.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testCaptureDuringLoadKeepsBothExistingLibraryAndNewNote() async throws {
        let old = try writeNote("old")
        let other = try writeNote("other")
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        let load = Task { await state.reload() }
        await fulfillment(of: [reader.paused], timeout: 2)

        let new = try writeNote("new")
        await state.publish(at: new)
        XCTAssertEqual(state.recordings.map(\.fileURL), [new])
        reader.resume()
        await load.value

        XCTAssertEqual(Set(state.recordings.map(\.fileURL)), Set([old, other, new]))
        XCTAssertEqual(Set(state.allURLs), Set([old, other, new]))
        XCTAssertFalse(state.isLoading)
    }

    func testFirstBatchIsVisibleBeforeWholeLibraryFinishes() async throws {
        for index in 0..<51 { _ = try writeNote("note-\(index)") }
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        reader.pauseAt = 51
        let load = Task { await state.reload() }
        await fulfillment(of: [reader.paused], timeout: 5)
        XCTAssertEqual(state.recordings.count, 50)
        XCTAssertTrue(state.isLoading)
        reader.resume()
        await load.value
        XCTAssertEqual(state.recordings.count, 51)
        XCTAssertFalse(state.isLoading)
    }

    /// Crash of 1.29 (2026-12-24): a deleted note stayed in the data until the reload ended.
    func testDeletedNoteLeavesAtOnceAndAnOlderLoadCannotBringItBack() async throws {
        let kept = try writeNote("kept")
        let deleted = try writeNote("deleted")
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        reader.pauseAt = 3
        await state.publish(at: deleted)
        let load = Task { await state.reload() }
        await fulfillment(of: [reader.paused], timeout: 2)

        state.withdraw(deleted.lastPathComponent)
        XCTAssertFalse(state.recordings.contains { $0.fileURL == deleted })
        reader.resume()
        await load.value
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept], "the load that saw the file does not show it")
        await state.publish(at: deleted)
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept], "nor does a late transcript")

        try FileManager.default.removeItem(at: deleted)
        await state.reloadAfterMoving(deleted.lastPathComponent)
        XCTAssertEqual(state.recordings.map(\.fileURL), [kept])
        let restored = try writeNote("deleted")
        await state.reload()
        XCTAssertEqual(Set(state.recordings.map(\.fileURL)), Set([kept, restored]))
    }

    func testNoteThatCouldNotBeMovedComesBack() async throws {
        let url = try writeNote("stays")
        let state = RecordingListModel()
        await state.reload()
        state.withdraw(url.lastPathComponent)
        XCTAssertTrue(state.recordings.isEmpty)
        await state.reloadAfterMoving(url.lastPathComponent)
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
    }

    func testNewerReloadWinsOverSuspendedOldSnapshot() async throws {
        let old = try writeNote("old")
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        let load = Task { await state.reload() }
        await fulfillment(of: [reader.paused], timeout: 2)
        try FileManager.default.removeItem(at: old)
        let replacement = try writeNote("replacement")
        await state.reload()
        reader.resume()
        await load.value
        XCTAssertEqual(state.recordings.map(\.fileURL), [replacement])
        XCTAssertFalse(state.isLoading)
    }

    /// Heat 2026-11-26: a cold launch built a row (one sidecar read) for every
    /// note of the library. Only the newest page is built; scrolling adds a
    /// page, a search loads the rest.
    func testListBuildsOnlyTheNewestPageUntilAskedForMore() async throws {
        let total = RecordingListModel.pageSize * 2 + 5
        for index in 0..<total { _ = try writeNote(String(format: "note-%04d", index)) }
        let state = RecordingListModel()
        await state.reload()
        XCTAssertEqual(state.recordings.count, RecordingListModel.pageSize)
        XCTAssertEqual(state.listItemBuilds, RecordingListModel.pageSize)
        XCTAssertEqual(state.allURLs.count, total, "the folder is listed whole, without sidecar reads")
        XCTAssertTrue(state.hasMore)

        await state.showMore()
        XCTAssertEqual(state.recordings.count, RecordingListModel.pageSize * 2)
        XCTAssertEqual(state.listItemBuilds, RecordingListModel.pageSize * 2, "rows already built are reused")
        XCTAssertTrue(state.hasMore)

        await state.setScope(.search)
        XCTAssertEqual(state.recordings.count, total)
        XCTAssertFalse(state.hasMore)
        await state.showMore()
        XCTAssertEqual(state.recordings.count, total)
    }

    func testFilterPagesOlderMatchesWithoutBuildingUnrelatedRows() async throws {
        let folder = FileStore.recordingsDirectory()
        for index in 0..<70 {
            try Data().write(to: folder.appendingPathComponent(String(format: "a-%04d.jpg", index)))
        }
        for index in 0..<900 { _ = try writeNote(String(format: "z-%04d", index)) }
        let state = RecordingListModel()
        await state.reload()
        XCTAssertEqual(state.recordings.filter { $0.facets.kind == .photo }.count, 0)
        let start = ContinuousClock.now
        await state.setScope(.browse(.photo))
        print("First photo page (970 notes): \(start.duration(to: .now))")
        XCTAssertEqual(state.listItemBuilds, RecordingListModel.pageSize + 50)
        XCTAssertEqual(state.recordings.filter { $0.facets.kind == .photo }.count, 50)
        XCTAssertTrue(state.hasMore)
        await state.showMore()
        XCTAssertEqual(state.recordings.filter { $0.facets.kind == .photo }.count, 70)
        XCTAssertFalse(state.hasMore)
        await state.setScope(.browse(.voice))
        XCTAssertEqual(state.recordings.count, RecordingListModel.pageSize)
        XCTAssertFalse(state.hasMore)
        await state.setScope(.browse(.all))
        XCTAssertTrue(state.hasMore)
        XCTAssertEqual(state.listItemBuilds, RecordingListModel.pageSize + 70)
        let baseline = RecordingListModel()
        await baseline.reload()
        let searchStart = ContinuousClock.now
        await baseline.setScope(.search)
        print("Full load (970 notes): \(searchStart.duration(to: .now))")
        XCTAssertEqual(baseline.listItemBuilds, 970)
        await state.setScope(.search)
        XCTAssertEqual(state.recordings.count, 970)
    }

    func testUnchangedLoadDoesNotRepublishCachedBatches() async throws {
        for index in 0..<120 { _ = try writeNote("note-\(index)") }
        let state = RecordingListModel()
        await state.reload()
        XCTAssertEqual(state.recordings.count, 120)
        let revision = state.revision
        await state.reload()
        XCTAssertEqual(state.revision, revision)
        XCTAssertEqual(state.listItemBuilds, 120)
    }

    /// A repeat load reuses rows whose file and sidecar are unchanged and
    /// rebuilds only the changed ones.
    func testRepeatLoadReusesUnchangedRowsAndRebuildsChangedOnes() async throws {
        for index in 0..<30 { _ = try writeNote("note-\(index)") }
        let state = RecordingListModel()
        await state.reload()
        XCTAssertEqual(state.listItemBuilds, 30)

        await state.reload()
        XCTAssertEqual(state.listItemBuilds, 30, "nothing changed, nothing rebuilt")

        let edited = FileStore.recordingsDirectory().appendingPathComponent("note-7.txt")
        try "edited body text".write(to: edited, atomically: true, encoding: .utf8)
        let added = try writeNote("added")
        try FileManager.default.removeItem(at: FileStore.recordingsDirectory().appendingPathComponent("note-3.txt"))
        await state.reload()
        XCTAssertEqual(state.listItemBuilds, 32, "only the edited and the added note")
        XCTAssertEqual(state.recordings.count, 30)
        XCTAssertEqual(state.recordings.first { $0.fileURL == edited }?.titlePreview, "edited body text")
        XCTAssertTrue(state.recordings.contains { $0.fileURL == added })

        try RecordingMetadata(recordingURL: added, duration: 12.5, isComplete: true).save()
        await state.reload()
        XCTAssertEqual(state.listItemBuilds, 33, "a sidecar change rebuilds its row")
        XCTAssertEqual(state.recordings.first { $0.fileURL == added }?.durationSeconds, 12.5)
    }

    func testRepublishWinsOverOlderRowAlreadyReadByReload() async throws {
        let url = try writeNote("before")
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        let load = Task { await state.reload() }
        await fulfillment(of: [reader.paused], timeout: 2)
        try "after".write(to: url, atomically: true, encoding: .utf8)
        await state.publish(at: url)
        reader.resume()
        await load.value
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["after"])
        await state.reload()
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["after"])
    }

    func testOlderPublicationCannotOverwriteNewerEdit() async throws {
        let url = try writeNote("original")
        let reader = PausedReader()
        let state = RecordingListModel { await reader.read($0) }
        let older = Task { await state.publish(at: url) }
        await fulfillment(of: [reader.paused], timeout: 2)
        try "edited".write(to: url, atomically: true, encoding: .utf8)
        await state.publish(at: url)
        reader.resume()
        await older.value
        XCTAssertEqual(state.recordings.map(\.titlePreview), ["edited"])
        XCTAssertEqual(state.allURLs, [url])
    }

    func testImportedNoteUsesCaptureDateBeforeAndAfterReload() async throws {
        let url = try writeNote("Wimm_2024-04-02_10-20-30_12345678")
        let captured = try XCTUnwrap(FileStore.recordingDateFromFileName(url))
        let state = RecordingListModel()
        await state.publish(at: url)
        XCTAssertEqual(state.recordings.first?.timestamp, captured)
        await state.reload()
        XCTAssertEqual(state.recordings.first?.timestamp, captured)
    }

    func testPublishedAudioHasTheSameDurationAndFilterStateAsReload() async throws {
        let url = FileStore.recordingsDirectory().appendingPathComponent("audio.aac")
        try Data().write(to: url)
        FileStore.upsertMetadata(for: url, updates: ["transcription": [
            "transcript": "file text", "provider": "parakeet", "audioDurationSec": 8.5
        ]])
        let state = RecordingListModel()
        await state.publish(at: url)
        let first = try XCTUnwrap(state.recordings.first)
        XCTAssertEqual(first.durationSeconds, 8.5)
        XCTAssertEqual(first.facets, RecordingFacets(kind: .voice, needsRun: false))
        XCTAssertEqual(first.titlePreview, "file text")
        await state.reload()
        let reloaded = try XCTUnwrap(state.recordings.first)
        XCTAssertEqual(first.facets, reloaded.facets)
        XCTAssertEqual(first.timestamp, reloaded.timestamp)
        XCTAssertEqual(first.durationSeconds, reloaded.durationSeconds)
        XCTAssertEqual(first.titlePreview, reloaded.titlePreview)
    }

    func testAudioListUsesStoredDurationEvenWhenAudioCannotBeOpened() async throws {
        let url = FileStore.recordingsDirectory().appendingPathComponent("unfinished.m4a")
        try Data().write(to: url)
        try RecordingMetadata(recordingURL: url, duration: 42, isComplete: true).save()
        let state = RecordingListModel()
        await state.reload()
        XCTAssertEqual(state.recordings.map(\.fileURL), [url])
        XCTAssertEqual(state.recordings.first?.durationSeconds, 42)
    }
}

@MainActor
private final class PausedReader {
    private let reader = RecordingReader()
    let paused = XCTestExpectation(description: "List scan paused")
    var pauseAt = 1
    private var count = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func read(_ url: URL) async -> Recording {
        let row = await reader.read(url)
        count += 1
        if count == pauseAt {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                paused.fulfill()
            }
        }
        return row
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
