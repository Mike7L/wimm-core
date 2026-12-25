import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmiOSApp

@MainActor
final class TextNoteTests: XCTestCase {
    func testWrittenEntryBecomesAPublishedTextNoteAndSyncs() async throws {
        let core = try openTestLibrary()
        let state = SyncRecordingAppState(audioRecorder: ReliableRecorder(), core: core, startServices: false)

        try await state.createTextNote("  Купить хлеб. И молоко.\n")
        await state.waitForSync()

        let note = try XCTUnwrap(state.recordings.first)
        XCTAssertEqual(note.fileURL.pathExtension, "txt")
        XCTAssertEqual(try String(contentsOf: note.fileURL, encoding: .utf8), "Купить хлеб. И молоко.")
        XCTAssertEqual(note.titlePreview, "Купить хлеб. И молоко.")
        let read = try XCTUnwrap(LibraryNote.read(note.fileURL, more: true, core: core))
        XCTAssertEqual(read.refined, "Купить хлеб. И молоко.")
        XCTAssertFalse(read.title?.isEmpty ?? true)
        XCTAssertEqual(state.syncedURLs.map(\.lastPathComponent), [note.fileURL.lastPathComponent])
    }

    func testBlankEntryCreatesNothing() async throws {
        let state = SyncRecordingAppState(audioRecorder: ReliableRecorder(), core: try openTestLibrary(), startServices: false)

        try await state.createTextNote(" \n\t ")

        XCTAssertTrue(state.recordings.isEmpty)
        XCTAssertEqual(state.syncedURLs, [])
    }
}

@MainActor
private final class SyncRecordingAppState: AppState {
    private(set) var syncedURLs: [URL] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    override func enqueueSync(for url: URL) async {
        syncedURLs.append(url)
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func waitForSync() async {
        guard syncedURLs.isEmpty else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
