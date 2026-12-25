import XCTest
import WimmDomain
@testable import WimmInfrastructure
@testable import WimmSecretary

/// Where the boundary goes. The scan of the library is Rust's
/// (`src/waiting.rs`, `tests/waiting_parity.rs`); here only that its answer arrives whole and that
/// it counts the notes a packet queues.
final class SecretaryPassPlannerTests: XCTestCase {
    private var directory: URL!
    private var store: AgentMarkStore!
    private let boundary = Date(timeIntervalSince1970: 1_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("planner-\(UUID().uuidString)")
        store = AgentMarkStore(directory: directory.appendingPathComponent("AgentState"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testUnreadableMarksAreNoEmptyQueue() throws {
        try store.setPass(.init(asOf: boundary, cursor: nil, comment: nil, setAt: boundary))
        try Data("{\"marks\":".utf8).write(to: store.directory.appendingPathComponent("marks.json"), options: .atomic)
        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: directory))
        XCTAssertThrowsError(try SecretaryPassPlanner.scan(document: directory.appendingPathComponent("docs/me.md"), fromStart: true, core: core)) {
            guard case SecretaryCore.Failure.refused(let reason)? = $0 as? SecretaryCore.Failure else { return XCTFail("\($0)") }
            XCTAssertTrue(reason.contains("AgentState/marks.json cannot be read"), reason)
        }
    }

    /// The boundary moves by the scan and the packet by its own queue: a note that one of them counts
    /// and the other does not would be skipped or would hold the boundary for good.
    func testTheScanCountsTheNotesAPacketQueues() throws {
        let recordings = directory.appendingPathComponent("Recordings"), document = directory.appendingPathComponent("docs/me.md")
        for name in ["Recordings", "docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "# Документ\n\nСводка [S1].\n\n[S1]: ../Recordings/new.meta.json\n".write(to: document, atomically: true, encoding: .utf8)
        for path in ["secretary/protocol/packet.md", SecretaryWorkspaceFiles.editsPolicyPath] {
            try "Пиши только сказанное.".write(to: directory.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try "## Открытые вопросы\n\nНет.\n".write(to: directory.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)

        // Seconds after the boundary; `then` is the text the mark was set on.
        let notes: [(name: String, text: String, changed: Double, then: String?, status: AgentMarkStore.Mark.Status)] = [
            ("new", "Маяк покрасили.", 500, nil, .applied), ("old", "До границы.", -500, nil, .applied),
            ("read", "Прочитано.", 600, "Прочитано.", .applied), ("edited", "Стало иначе.", 400, "Было так.", .applied),
            ("comma", "Маяк, лодка.", 300, "Маяк лодка", .noise), ("waits", "Маяк, лодка.", 700, "Маяк лодка", .pending),
            ("held", "Удержано.", 200, nil, .applied),
        ]
        var rows: [[String: Any]] = [], marks: [String: AgentMarkStore.Mark?] = [:]
        for (index, note) in notes.enumerated() {
            let file = recordings.appendingPathComponent(note.name + ".md"), sidecar = FileStore.metadataURL(forRecordingURL: file)
            try Data(#"{"recordingId":"\#(note.name)"}"#.utf8).write(to: sidecar)
            if let then = note.then {
                try Data(then.utf8).write(to: file)
                let now = NoteFingerprint.read(forRecordingURL: file)
                marks[file.lastPathComponent] = .init(status: note.status, source: nil, markedAt: boundary, noteId: note.name,
                                                      text: now.text, analysis: now.analysis, wording: now.wording)
            }
            try Data(note.text.utf8).write(to: file)
            let changed = boundary.addingTimeInterval(note.changed)
            for url in [file, sidecar] { try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: url.path) }
            var row: [String: Any] = ["source_id": "S\(index + 1)", "path": "../Recordings/\(note.name).meta.json",
                                      "note_file": file.lastPathComponent, "status": "pending", "reason": "unread"]
            if note.name == "held" {
                row["user_exclusion"] = ["active": true, "authority": "user", "scope": "source", "resume": "explicit_user_release", "reason": "не сейчас"]
            }
            rows.append(row)
        }
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": rows.count, "counts": ["pending": rows.count], "batches": []])
            .write(to: SecretaryRegistry.url(document: document))
        try store.update(marks)

        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: directory))
        XCTAssertNil(try SecretaryPassPlanner.scan(document: document, core: core), "no pass has ended yet")
        let first = try XCTUnwrap(try SecretaryPassPlanner.scan(document: document, fromStart: true, core: core))
        XCTAssertEqual(first.boundary, .distantPast)
        XCTAssertEqual(first.unmarked, 2, "new and old; a note on hold waits for its release")

        try store.setPass(.init(asOf: boundary, cursor: nil, comment: nil, setAt: boundary))
        let scan = try XCTUnwrap(try SecretaryPassPlanner.scan(document: document, core: core))
        let expected = ["new", "edited", "waits"]
        XCTAssertEqual(scan, .init(boundary: boundary, pending: 3, unmarked: 1, oldestPending: boundary.addingTimeInterval(400),
                                   pendingBytes: notes.filter { expected.contains($0.name) }.reduce(0) { $0 + $1.text.utf8.count }))
        let prepared = try XCTUnwrap(JSONSerialization.jsonObject(with: SecretaryPacketFiles.prepare(
            document: document, cli: URL(fileURLWithPath: "/unused-cli"), core: core, sourceKB: 64)) as? [String: Any])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: SecretaryPacketFiles.sessionSnapshot(
            runID: XCTUnwrap(prepared["run_id"] as? String), core: core)) as? [String: Any])
        let receipts = try XCTUnwrap(session["receipts"] as? [[String: Any]])
        XCTAssertEqual(Set(receipts.compactMap { ($0["file"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } }), Set(expected.map { $0 + ".md" }))
    }

    func testBoundaryAdvancesToStartButNeverPastAPendingNote() {
        let clean = SecretaryPassScan(boundary: boundary, pending: 0, oldestPending: nil)
        XCTAssertEqual(SecretaryPassPlanner.advancedBoundary(after: clean, started: Date(timeIntervalSince1970: 3_000_000)),
                       Date(timeIntervalSince1970: 3_000_000))
        let left = SecretaryPassScan(boundary: boundary, pending: 1, oldestPending: Date(timeIntervalSince1970: 2_000_000))
        XCTAssertEqual(SecretaryPassPlanner.advancedBoundary(after: left, started: Date(timeIntervalSince1970: 3_000_000)),
                       Date(timeIntervalSince1970: 2_000_000))
        XCTAssertNil(SecretaryPassPlanner.advancedBoundary(after: clean, started: Date(timeIntervalSince1970: 500_000)),
                     "never backwards")
    }
}
