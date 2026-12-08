import XCTest
@testable import WimmInfrastructure

/// `SessionJournal.isJournal(_:sidecar:)` gives the same answer as the
/// reading form from a sidecar the caller has already parsed.
final class SessionJournalSidecarTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-sidecar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testOriginInTheSidecarMarksAJournalWithoutItsHeader() throws {
        let url = try write("plain.txt", "Просто заметка про сад.")
        let tagged: [String: Any] = ["origin": ["source": SessionJournal.originSource]]
        XCTAssertTrue(SessionJournal.hasJournalOrigin(tagged))
        XCTAssertTrue(SessionJournal.isJournal(url, sidecar: tagged))
        XCTAssertFalse(SessionJournal.isJournal(url, sidecar: [:]))
        XCTAssertFalse(SessionJournal.isJournal(url))
    }

    func testHeaderStillMarksAnOlderImport() throws {
        let id = UUID().uuidString.lowercased()
        let url = try write("old.txt", "# Codex — Сборка\n\nСессия Codex \(id)\n\n## Пользователь\n\nсобери")
        XCTAssertFalse(SessionJournal.hasJournalOrigin([:]))
        XCTAssertTrue(SessionJournal.isJournal(url, sidecar: [:]))
        XCTAssertTrue(SessionJournal.isJournal(url))
        XCTAssertFalse(SessionJournal.hasJournalOrigin(["origin": ["source": "agent-discussion"]]))
    }
}
