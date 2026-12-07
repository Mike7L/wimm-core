import Foundation
import XCTest
@testable import WimmStudio

/// The importer remembers what each text note's header said, and reads no log beside a recording.
final class StudioSessionImportIndexTests: XCTestCase {
    private struct Library {
        let home: URL
        let recordings: URL
        let index: URL
        let codex: URL
    }

    private func makeLibrary() throws -> Library {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("session-index-\(UUID().uuidString)")
        addTeardownBlock { try? fm.removeItem(at: home) }
        let library = Library(home: home, recordings: home.appendingPathComponent("Recordings"),
                              index: home.appendingPathComponent("Cache/SessionImport/note-headers.json"),
                              codex: home.appendingPathComponent(".codex/sessions"))
        for directory in [library.recordings, library.codex] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return library
    }

    /// A Codex chat that went quiet two hours ago.
    private func writeIdleLog(_ id: UUID, in library: Library) throws {
        let log = library.codex.appendingPathComponent("rollout-\(id).jsonl")
        try Data("""
        {"type":"session_meta","payload":{"timestamp":"2026-11-05T10:00:00Z","source":"vscode"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Вопрос про сборку"}]}}
        """.utf8).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: log.path)
    }

    /// Whole seconds, so the same time can be put back after the file is rewritten.
    private let noteTime = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970)))

    private func write(_ text: String, to note: URL) throws {
        try Data(text.utf8).write(to: note)
        try FileManager.default.setAttributes([.modificationDate: noteTime], ofItemAtPath: note.path)
    }

    private func makeImporter(_ library: Library, index: Bool = true) -> StudioSessionImport {
        StudioSessionImport(home: library.home, recordings: library.recordings,
                            headerIndex: index ? library.index : nil)
    }

    private func storedIndex(_ library: Library) throws -> StudioSessionImport.HeaderIndex {
        try JSONDecoder().decode(StudioSessionImport.HeaderIndex.self, from: Data(contentsOf: library.index))
    }

    func testFirstRunRecordsEveryTextNoteHeader() async throws {
        let library = try makeLibrary()
        let id = UUID()
        try writeIdleLog(id, in: library)
        try write("# Codex — Раньше\n\nСессия Codex \(id)\n\n## Пользователь\n\nВопрос про сборку\n",
                  to: library.recordings.appendingPathComponent("journal.txt"))
        try write("Обычная заметка.\n", to: library.recordings.appendingPathComponent("plain.txt"))
        try Data([0]).write(to: library.recordings.appendingPathComponent("voice.m4a"))

        let files = await makeImporter(library).run()
        XCTAssertTrue(files.isEmpty)

        let index = try storedIndex(library)
        XCTAssertEqual(index.version, StudioSessionImport.HeaderIndex.currentVersion)
        XCTAssertEqual(index.recordings, library.recordings.path)
        XCTAssertEqual(Set(index.notes.keys), ["journal.txt", "plain.txt"])
        XCTAssertEqual(index.notes["journal.txt"]?.session, id)
        XCTAssertNil(index.notes["plain.txt"]?.session)
    }

    /// An unchanged note is not opened again: its header is taken from the index even
    /// when the file (same size, same time) no longer carries it.
    func testUnchangedNoteIsAnsweredByTheIndexAfterARestart() async throws {
        let library = try makeLibrary()
        let id = UUID()
        try writeIdleLog(id, in: library)
        let journal = library.recordings.appendingPathComponent("journal.txt")
        let header = "# Codex — Раньше\n\nСессия Codex \(id)\n"
        try write(header, to: journal)
        let first = await makeImporter(library).run()
        XCTAssertTrue(first.isEmpty)

        try write(String(repeating: "x", count: header.utf8.count), to: journal)
        let afterRestart = await makeImporter(library).run()
        XCTAssertTrue(afterRestart.isEmpty)

        // Without the index the header is read, the session is unknown and the chat is imported.
        let withoutIndex = await makeImporter(library, index: false).run()
        XCTAssertEqual(withoutIndex.count, 1)
    }

    func testChangedNoteIsReadAgain() async throws {
        let library = try makeLibrary()
        let id = UUID()
        try writeIdleLog(id, in: library)
        let note = library.recordings.appendingPathComponent("note.txt")
        try write("Обычная заметка.\n", to: note)
        let first = await makeImporter(library, index: true).run()
        XCTAssertEqual(first.count, 1)
        try FileManager.default.removeItem(at: XCTUnwrap(first.first))

        // The same name now holds the chat's journal: the index entry is for another file.
        try write("# Codex — Раньше\n\nСессия Codex \(id)\n\n## Пользователь\n\nВопрос про сборку\n", to: note)
        let afterRestart = await makeImporter(library).run()
        XCTAssertTrue(afterRestart.isEmpty)
        XCTAssertEqual(try storedIndex(library).notes["note.txt"]?.session, id)
    }

    /// An index that cannot be trusted says, for the very file on disk, "not a chat". Were
    /// it believed, the chat would be imported a second time.
    func testUnreadableIndexMeansEveryHeaderIsReadAgain() async throws {
        let library = try makeLibrary()
        let id = UUID()
        try writeIdleLog(id, in: library)
        let header = "# Codex — Раньше\n\nСессия Codex \(id)\n"
        try write(header, to: library.recordings.appendingPathComponent("journal.txt"))
        try FileManager.default.createDirectory(at: library.index.deletingLastPathComponent(), withIntermediateDirectories: true)

        let wrong = ["journal.txt": StudioSessionImport.HeaderIndex.Entry(
            size: Int64(header.utf8.count), modifiedSeconds: Int(noteTime.timeIntervalSince1970),
            modifiedNanoseconds: 0, session: nil)]
        var otherVersion = StudioSessionImport.HeaderIndex(recordings: library.recordings.path, notes: wrong)
        otherVersion.version = StudioSessionImport.HeaderIndex.currentVersion + 1
        let otherLibrary = StudioSessionImport.HeaderIndex(recordings: "/another/library", notes: wrong)
        let broken: [(String, Data)] = [
            ("not JSON", Data("{ not json".utf8)),
            ("another version", try JSONEncoder().encode(otherVersion)),
            ("another library", try JSONEncoder().encode(otherLibrary)),
        ]
        for (name, data) in broken {
            try data.write(to: library.index)
            let files = await makeImporter(library).run()
            XCTAssertTrue(files.isEmpty, name)
            XCTAssertEqual(try storedIndex(library).notes["journal.txt"]?.session, id, name)
        }
    }

    func testNoLogIsReadWhileRecording() async throws {
        let library = try makeLibrary()
        try writeIdleLog(UUID(), in: library)
        let importer = makeImporter(library)
        let whileRecording = await importer.run(isRecording: { true })
        XCTAssertTrue(whileRecording.isEmpty)
        let afterwards = await importer.run(isRecording: { false })
        XCTAssertEqual(afterwards.count, 1)
    }
}
