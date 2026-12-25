import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// A delete, a restore and an agent's request, from Swift to the files. Which files go together, and what a request may
/// name, is tested in Rust (`trash_files.rs`, `trash.rs`).
final class NoteTrashTests: XCTestCase {
    private var base: URL!
    private let noteName = "Wimm_2026-01-02_03-04-05_AAAA0001.md"

    override func setUpWithError() throws {
        base = try openTestLibrary().deletingLastPathComponent()
    }

    private func note(_ name: String) throws -> URL {
        let file = FileStore.recordingsDirectory().appendingPathComponent(name)
        try Data("Старый список".utf8).write(to: file)
        return file
    }

    private func names(_ folder: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
    }

    func testANoteGoesToTrashAndComesBack() async throws {
        let file = try note(noteName)
        let trashed = await NoteTrash.moveToTrash(file, cloudSync: nil)
        XCTAssertEqual(trashed, FileStore.trashDirectory().appendingPathComponent(noteName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(names(FileStore.trashDirectory()).contains(noteName))

        let restored = await NoteTrash.restore(try XCTUnwrap(trashed), cloudSync: nil)
        XCTAssertEqual(restored, file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Старый список")
        XCTAssertFalse(names(FileStore.trashDirectory()).contains(noteName))
    }

    func testAFileElsewhereIsNoNote() async throws {
        let file = try note(noteName)
        let other = base.appendingPathComponent(noteName)
        try Data("Другое".utf8).write(to: other)
        let moved = await NoteTrash.moveToTrash(other, cloudSync: nil)
        XCTAssertNil(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testWithoutTheCoreNothingMoves() async throws {
        let file = try note(noteName)
        RustCore.current = nil
        let moved = await NoteTrash.moveToTrash(file, cloudSync: nil)
        XCTAssertNil(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testARequestTakesOnlyTheNotesThatItNames() async throws {
        let kept = "Wimm_2026-01-02_03-04-06_AAAA0002.md", recorded = "Wimm_2026-01-02_03-04-07_AAAA0003.m4a"
        _ = try note(noteName)
        _ = try note(kept)
        let live = try note(recorded)
        CaptureInProgress.insert(live)
        defer { CaptureInProgress.remove(live) }

        let queue = base.appendingPathComponent("Requests/trash")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), time = ISO8601DateFormatter()
        let request: [String: Any] = [
            "version": 1, "id": id, "createdAt": time.string(from: Date()),
            "expiresAt": time.string(from: Date().addingTimeInterval(3600)),
            "names": [noteName, recorded, "missing.md"], "origin": "mac",
        ]
        try JSONSerialization.data(withJSONObject: request).write(to: queue.appendingPathComponent(id + ".request"))

        let count = await NoteTrashRequests.runPending(cloudSync: nil)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(names(FileStore.recordingsDirectory()).isSuperset(of: [kept, recorded]))
        XCTAssertTrue(names(FileStore.trashDirectory()).contains(noteName))
        XCTAssertEqual(names(queue), [id + ".receipt.json"])
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: queue.appendingPathComponent(id + ".receipt.json"))) as? [String: Any])
        let notes = try XCTUnwrap(receipt["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.map { $0["result"] as? String }, ["trashed", "refused", "refused"])
        XCTAssertEqual(notes[1]["reason"] as? String, "being recorded")
    }
}
