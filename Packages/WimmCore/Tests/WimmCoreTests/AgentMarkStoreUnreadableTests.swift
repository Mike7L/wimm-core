import XCTest
@testable import WimmInfrastructure

/// A marks file that is there but cannot be read is not "no marks": treating it so
/// let the next change write an almost empty file over every mark.
final class AgentMarkStoreUnreadableTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("marks.json") }
    private var store: AgentMarkStore { AgentMarkStore(directory: directory) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("marks-unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func mark(_ status: AgentMarkStore.Mark.Status) -> AgentMarkStore.Mark {
        .init(status: status, source: "S1", comment: nil, markedAt: Date(timeIntervalSince1970: 1_000), noteId: "n",
              sidecarSHA256: nil, text: "t", analysis: "a")
    }

    func testNothingIsWrittenOverAFileThatCannotBeRead() throws {
        try store.update(["a.m4a": mark(.applied), "b.m4a": mark(.pending)])
        let good = try String(contentsOf: file, encoding: .utf8)
        let bad: [(String, String)] = [
            ("cut short", String(good.prefix(good.count / 2))),
            ("empty", ""),
            ("a status this version does not know", good.replacingOccurrences(of: "\"pending\"", with: "\"postponed\"")),
            ("a date with a fraction", good.replacingOccurrences(of: "00:16:40Z", with: "00:16:40.5Z")),
        ]
        for (name, text) in bad {
            XCTAssertNotEqual(text, good, name)
            let bytes = Data(text.utf8)
            try bytes.write(to: file, options: .atomic)

            XCTAssertThrowsError(try store.marks(), name) { error in
                XCTAssertTrue(error is AgentMarkStore.Unreadable, name)
                XCTAssertTrue(error.localizedDescription.contains("AgentState/marks.json"), name)
                XCTAssertFalse(error.localizedDescription.contains(self.directory.path), "no path of this computer")
            }
            XCTAssertThrowsError(try store.mark(forFile: "a.m4a"), name)
            XCTAssertThrowsError(try store.pass(), name)
            XCTAssertThrowsError(try store.update(["c.m4a": mark(.noise)]), name)
            XCTAssertThrowsError(try store.clear(ifUnchanged: ["a.m4a": mark(.applied)]), name)
            XCTAssertThrowsError(try store.setPass(.init(asOf: Date(), cursor: nil, comment: nil, setAt: Date())), name)
            XCTAssertTrue(store.marksForDisplay().isEmpty, name)
            XCTAssertEqual(try Data(contentsOf: file), bytes, "\(name): the file stays as it was")
        }
        // A whole marks file from another device is the one deliberate replacement.
        try store.importData(Data(good.utf8))
        XCTAssertEqual(try store.marks().count, 2)
    }

    func testAMissingFileStillMeansNoMarks() throws {
        XCTAssertTrue(try store.marks().isEmpty)
        XCTAssertNil(try store.pass())
        try store.update(["a.m4a": mark(.applied)])
        XCTAssertEqual(try store.mark(forFile: "a.m4a")?.status, .applied)
    }
}
