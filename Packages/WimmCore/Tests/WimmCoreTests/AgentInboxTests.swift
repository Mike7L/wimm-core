import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// `wimm-cli inbox --hook` on an invented library: when the real core's digest is printed and
/// when a reader's cursor moves. What the digest says is tested in `inbox.rs`.
final class AgentInboxTests: XCTestCase {
    private var dir: URL!
    private let now = Date().addingTimeInterval(5)
    private var printed: [String] = []

    override func setUpWithError() throws {
        dir = try openTestLibrary()
        setPrivate(false)
        addTeardownBlock { unsetenv("WIMM_PRIVATE_MODE") }
    }

    private func setPrivate(_ isPrivate: Bool) { setenv("WIMM_PRIVATE_MODE", isPrivate ? "1" : "0", 1) }

    @discardableResult
    private func note(_ name: String, _ text: String, changed: Date) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.creationDate: changed, .modificationDate: changed], ofItemAtPath: url.path)
        return url
    }

    private func run(_ reader: String? = "session-a", at date: Date? = nil,
                     write: ((String) throws -> Void)? = nil) throws -> AgentInbox.Outcome {
        try AgentInbox.run(reader: reader, now: date ?? now, core: XCTUnwrap(RustCore.current),
                           write: write ?? { self.printed.append($0) })
    }

    private var cursors: URL { AgentMarkStore().directory.appendingPathComponent("inbox-cursors.json") }

    func testANewNoteIsReportedOnceToEachReader() throws {
        try note("Wimm_2026-11-18_09-00-00_AAAA0001.txt", "Старая заметка", changed: now.addingTimeInterval(-7200))
        let fresh = try note("Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Купить рассаду\nи позвонить Вымышленову",
                             changed: now.addingTimeInterval(-600))
        XCTAssertEqual(try run(), .reported(1))
        let text = try XCTUnwrap(printed.first)
        XCTAssertTrue(text.contains("[\(fresh.stableUUID)]"), text)
        XCTAssertTrue(text.contains("· new — Купить рассаду и позвонить Вымышленову"), text)
        XCTAssertFalse(text.contains("Старая заметка"))

        XCTAssertEqual(try run(at: now.addingTimeInterval(60)), .nothingNew)
        XCTAssertEqual(printed.count, 1)
        XCTAssertEqual(try run("session-b", at: now.addingTimeInterval(60)), .reported(1))
    }

    /// The cursor moves then too: the next window starts where this one ended.
    func testNothingNewPrintsNothingAndMovesTheCursor() throws {
        try note("Wimm_2026-11-18_09-00-00_AAAA0001.txt", "Старая заметка про огород", changed: now.addingTimeInterval(-7200))
        XCTAssertEqual(try run(), .nothingNew)
        XCTAssertEqual(printed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cursors.path))
    }

    func testFailedOutputLeavesTheCursorSoTheChangeComesAgain() throws {
        try note("Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Новая мысль", changed: now.addingTimeInterval(-600))
        XCTAssertEqual(try run { _ in throw POSIXError(.EPIPE) }, .outputFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cursors.path))
        XCTAssertEqual(try run(at: now.addingTimeInterval(60)), .reported(1))
    }

    func testPrivateModePrintsNothingAndKeepsTheCursor() throws {
        try note("Wimm_2026-11-20_10-00-00_BBBB0002.txt", "Личное", changed: now.addingTimeInterval(-600))
        setPrivate(true)
        XCTAssertEqual(try run(), .privateMode)
        XCTAssertEqual(printed, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: AgentMarkStore().directory.path))
        setPrivate(false)
        XCTAssertEqual(try run(), .reported(1))
    }

    func testAnUnreadableLibraryIsAnErrorAndNotNothingNew() throws {
        struct NoCore: Error {}
        func core() throws -> RustCore { throw NoCore() }
        XCTAssertThrowsError(try AgentInbox.run(reader: "session-a", core: core()) { self.printed.append($0) }) { XCTAssertTrue($0 is NoCore) }
        XCTAssertEqual(printed, [])
    }

    func testReaderComesFromFlagThenEnvironmentThenHookInput() {
        let input = Data(#"{"session_id":"from-stdin","hook_event_name":"UserPromptSubmit"}"#.utf8)
        XCTAssertEqual(AgentInbox.reader(explicit: "flag", environment: ["CLAUDE_CODE_SESSION_ID": "env"], hookInput: input), "flag")
        XCTAssertEqual(AgentInbox.reader(explicit: nil, environment: ["WIMM_INBOX_READER": "own", "CLAUDE_CODE_SESSION_ID": "env"],
                                         hookInput: input), "own")
        XCTAssertEqual(AgentInbox.reader(explicit: nil, environment: ["CLAUDE_CODE_SESSION_ID": "env"], hookInput: input), "env")
        XCTAssertEqual(AgentInbox.reader(explicit: nil, environment: [:], hookInput: input), "from-stdin")
        XCTAssertNil(AgentInbox.reader(explicit: " ", environment: [:], hookInput: Data("not json".utf8)))
    }

    func testMissingReaderIsSilent() throws {
        XCTAssertEqual(try run(nil), .noReader)
        XCTAssertEqual(printed, [])
    }
}
