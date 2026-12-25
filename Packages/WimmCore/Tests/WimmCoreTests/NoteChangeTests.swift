import XCTest
@testable import WimmDomain

/// The way of a change from Swift to the core and what callers learn of it. What each change does to a sidecar is
/// tested in Rust (`note_change/tests.rs`), the lock and the write in `sidecar.rs`.
final class NoteChangeTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        file = try openTestLibrary().appendingPathComponent("note.m4a")
        try Data().write(to: file)
    }

    private func sidecar() throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private final class Seen: @unchecked Sendable {
        var titles: [String?] = []
    }

    func testAWriteIsAnnouncedAndTheListenerMayWriteToo() throws {
        let expected = FileStore.metadataURL(forRecordingURL: file), seen = Seen(), file = file!
        let observer = NotificationCenter.default.addObserver(forName: FileStore.sidecarDidChange, object: nil, queue: nil) { event in
            guard event.object as? URL == expected else { return }
            seen.titles.append((try? JSONSerialization.jsonObject(with: Data(contentsOf: expected)) as? [String: Any])?["title"] as? String)
            // This would deadlock if the note were still locked. The second time nothing changes, and nobody is told.
            NoteChange.fields(["addedAt": "2026-12-01T10:00:00Z"], of: file)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertTrue(NoteChange.fields(["title": "Маяк"], of: file))
        XCTAssertEqual(seen.titles, ["Маяк", "Маяк"])
        XCTAssertEqual(try sidecar()["addedAt"] as? String, "2026-12-01T10:00:00Z")
        XCTAssertEqual(try sidecar()["fileExtension"] as? String, "m4a")

        FileStore.storeLiveText("   ", for: file)
        XCTAssertEqual(seen.titles.count, 2)
        XCTAssertNil(try sidecar()["transcription"])
    }

    /// Many callers have no one to tell, so a failure must be found in the log.
    func testAFailedWriteIsThrownAndLoggedAndChangesNothing() throws {
        let url = FileStore.metadataURL(forRecordingURL: file)
        let garbage = Data("{\"broken\": ".utf8)
        try garbage.write(to: url)
        XCTAssertThrowsError(try NoteChange.make("fields", ["set": ["title": "x"]], of: file))
        XCTAssertFalse(NoteChange.fields(["title": "x"], of: file))
        XCTAssertEqual(try Data(contentsOf: url), garbage)

        let events = UnifiedEventLogger.eventsDirectoryURL()
        let deadline = Date().addingTimeInterval(5)
        var found: [String: Any]?
        while found == nil, Date() < deadline {
            let files = (try? FileManager.default.contentsOfDirectory(at: events, includingPropertiesForKeys: nil)) ?? []
            found = files.filter { $0.pathExtension == "jsonl" }
                .flatMap { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").split(separator: "\n") }
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                .first { $0["kind"] as? String == "sidecar_write_failed" }
            if found == nil { Thread.sleep(forTimeInterval: 0.05) }
        }
        let event = try XCTUnwrap(found, "no sidecar_write_failed event in \(events.path)")
        XCTAssertEqual(event["message"] as? String, "note.m4a")
        XCTAssertNotNil(event["error"] as? String)
    }

    /// Handed to `JSONSerialization`, a value that is no JSON raises an Objective-C exception, which crashes.
    func testAValueThatIsNoJSONIsAnError() throws {
        XCTAssertThrowsError(try NoteChange.make("fields", ["set": ["title": Date()]], of: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path))
    }
}
