import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class NoteVersionStoreTests: XCTestCase {
    private let noteFile = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2026-10-24_10-00-00_AAAA.m4a")

    func testVersionsOfTheCoreAreRead() async throws {
        _ = try openTestLibrary()
        let store = NoteVersionStore(), start = Date()
        try store.keep("с телефона", for: noteFile)
        let history = try await store.record(previous: "было", new: "стало", source: .restored, for: noteFile)
        XCTAssertEqual(history.map(\.text), ["с телефона", "было", "стало"])
        XCTAssertEqual(history.map(\.source), [.baseline, .baseline, .restored])
        XCTAssertEqual(try XCTUnwrap(history.last).savedAt.timeIntervalSince(start), 0, accuracy: 5)
        let reloaded = await store.versions(for: noteFile)
        XCTAssertEqual(reloaded, history)
    }

    /// Whoever is about to replace a text must learn that it could not be kept.
    func testATextThatCannotBeKeptIsReported() async throws {
        XCTAssertThrowsError(try NoteVersionStore(core: nil).keep("текст", for: noteFile))
        _ = try openTestLibrary()
        try Data("a file".utf8).write(to: StoragePaths.baseDirectory().appendingPathComponent("NoteHistory"))
        XCTAssertThrowsError(try NoteVersionStore().keep("текст", for: noteFile)) {
            XCTAssertEqual($0 as? NoteEdit.Failure, .notSaved(code: "note_not_saved"))
        }
    }
}
