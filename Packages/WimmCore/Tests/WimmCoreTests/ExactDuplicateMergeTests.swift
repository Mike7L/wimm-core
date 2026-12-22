import XCTest
import WimmDomain
@testable import WimmInfrastructure
@testable import WimmSecretary

final class ExactDuplicateMergeTests: XCTestCase {
    var root: URL!
    var rec: URL!
    var state: URL!
    var me: URL!
    private var previousBaseDir: String?

    let kept = "Wimm_2026-03-01_10-00-00_AAAA0001.jpg"
    let dupName = "02. Bild Kopie.jpg"
    let other = "Wimm_2026-03-02_10-00-00_AAAA0002.jpg"
    let pdf = "Vertrag.pdf"
    let pdfCopy = "Vertrag_2.pdf"
    let replyA = "Wimm_2026-03-03_10-00-00_AAAA0003.txt"
    let replyB = "Wimm_2026-03-03_10-00-01_AAAA0004.txt"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dedupe-exact-\(UUID().uuidString)")
        rec = root.appendingPathComponent("Recordings")
        state = root.appendingPathComponent("AgentState")
        me = root.appendingPathComponent("_ME")
        for dir in [rec!, state!, me.appendingPathComponent("docs/wimm")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        previousBaseDir = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        try makeLibrary()
    }

    override func tearDown() {
        if let previousBaseDir { setenv("WIMM_BASE_DIR", previousBaseDir, 1) } else { unsetenv("WIMM_BASE_DIR") }
        try? FileManager.default.removeItem(at: root)
    }

    private func sidecar(_ name: String) -> URL { FileStore.metadataURL(forRecordingURL: rec.appendingPathComponent(name)) }
    private func base(_ name: String) -> String { (name as NSString).deletingPathExtension }
    private func write(_ dict: [String: Any], _ url: URL) throws {
        try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]).write(to: url)
    }
    private func mark(_ name: String, _ source: String?, _ status: AgentMarkStore.Mark.Status) -> AgentMarkStore.Mark {
        AgentMarkStore.Mark(status: status, source: source, markedAt: Date(timeIntervalSince1970: 1_700_000_000),
                            noteId: rec.appendingPathComponent(name).stableUUID.uuidString,
                            sidecarSHA256: nil, text: "t", analysis: "a", wording: nil)
    }

    private func makeLibrary() throws {
        let image = Data("same image bytes".utf8)
        try image.write(to: rec.appendingPathComponent(kept))
        try image.write(to: rec.appendingPathComponent(dupName))
        try Data("another image".utf8).write(to: rec.appendingPathComponent(other))
        try Data("%PDF same".utf8).write(to: rec.appendingPathComponent(pdf))
        try Data("%PDF same".utf8).write(to: rec.appendingPathComponent(pdfCopy))
        try Data("preview".utf8).write(to: rec.appendingPathComponent(base(pdfCopy) + ".heic"))
        try Data("Ответ: да".utf8).write(to: rec.appendingPathComponent(replyA))
        try Data("Ответ: да".utf8).write(to: rec.appendingPathComponent(replyB))
        for name in [kept, dupName, other, pdf, pdfCopy] { try write(["ocr": ["text": "Rechnung"]], sidecar(name)) }
        // Only the capture device differs: still the same note.
        try write(["ocr": ["text": "Rechnung"], "origin": ["device": "iPhone15,2", "platform": "iOS"]], sidecar(dupName))
        try write(["origin": ["documentReply": ["block": "b1"]]], sidecar(replyA))
        try write(["origin": ["documentReply": ["block": "b2"]]], sidecar(replyB))
        try AgentMarkStore(directory: state).update([
            kept: mark(kept, "S1", .applied), dupName: mark(dupName, "S2", .noise), pdfCopy: mark(pdfCopy, nil, .noise),
        ])
        let registry: [String: Any] = ["sources": [
            ["source_id": "S1", "status": "applied", "path": "../recordings/\(base(kept)).meta.json", "note_file": kept],
            ["source_id": "S2", "status": "noise", "path": "../recordings/\(base(dupName)).meta.json", "note_file": dupName],
        ]]
        try write(registry, me.appendingPathComponent("docs/me_structured.sources.json"))
        try "Bild [S1][S2].\n\n[S1]: ../recordings/\(base(kept)).meta.json\n[S2]: ../recordings/02.%20Bild%20Kopie.meta.json\n"
            .write(to: me.appendingPathComponent("docs/me_structured.md"), atomically: true, encoding: .utf8)
    }

    private func options(apply: Bool) -> ExactDuplicateMerge.Options {
        .init(recordings: rec, agentState: state, workspace: me, backupDirectory: root.appendingPathComponent("repair-backups"),
              apply: apply, now: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testDryRunPlansAndWritesNothing() async throws {
        let registryBefore = try Data(contentsOf: me.appendingPathComponent("docs/me_structured.sources.json"))
        let report = try await ExactDuplicateMerge.run(options: options(apply: false))
        let byKeep = Dictionary(uniqueKeysWithValues: report.rows.map { ($0.keep.name, $0) })

        XCTAssertEqual(report.rows.count, 3)
        XCTAssertEqual(byKeep[kept]?.outcome, .wouldMerge)
        XCTAssertEqual(byKeep[kept]?.drop.map(\.name), [dupName])
        // The marked dupName wins over the older name.
        XCTAssertEqual(byKeep[pdfCopy]?.drop.map(\.name), [pdf])
        XCTAssertEqual(byKeep[replyA]?.outcome, .skipped("\(replyB): origin differs from the kept copy"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.appendingPathComponent(dupName).path))
        XCTAssertEqual(try Data(contentsOf: me.appendingPathComponent("docs/me_structured.sources.json")), registryBefore)
        XCTAssertNotNil(try AgentMarkStore(directory: state).marks()[dupName])
    }

    func testApplyTrashesCopyAndRepointsItsSource() async throws {
        let report = try await ExactDuplicateMerge.run(options: options(apply: true))
        XCTAssertEqual(report.rows.filter { $0.outcome == .merged }.count, 2)

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: rec.appendingPathComponent(kept).path))
        XCTAssertFalse(fm.fileExists(atPath: rec.appendingPathComponent(dupName).path))
        XCTAssertFalse(fm.fileExists(atPath: rec.appendingPathComponent(pdf).path))
        XCTAssertTrue(fm.fileExists(atPath: rec.appendingPathComponent(pdfCopy).path))
        XCTAssertTrue(fm.fileExists(atPath: rec.appendingPathComponent(other).path))
        XCTAssertTrue(fm.fileExists(atPath: rec.appendingPathComponent(replyB).path))
        XCTAssertTrue(fm.fileExists(atPath: FileStore.trashDirectory().appendingPathComponent(dupName).path))

        let marks = try AgentMarkStore(directory: state).marks()
        XCTAssertNil(marks[dupName])
        XCTAssertEqual(marks[kept]?.source, "S1")

        let registry = try XCTUnwrap(VoiceMemosMerge.loadRegistry(me))
        let rows = VoiceMemosMerge.registryRows(registry)
        let s1 = try XCTUnwrap(rows.first { $0["source_id"] as? String == "S1" })
        let s2 = try XCTUnwrap(rows.first { $0["source_id"] as? String == "S2" })
        XCTAssertNil(s1["removed_from_wimm"])
        XCTAssertEqual(s2["status"] as? String, "noise")
        XCTAssertEqual(s2["path"] as? String, "../recordings/\(base(kept)).meta.json")
        XCTAssertEqual(s2["note_file"] as? String, dupName)
        XCTAssertEqual(s2["merged_with"] as? [String], ["S1"])
        XCTAssertNotNil(s2["removed_from_wimm"])

        let document = try String(contentsOf: me.appendingPathComponent("docs/me_structured.md"), encoding: .utf8)
        XCTAssertTrue(document.contains("[S2]: ../recordings/\(base(kept)).meta.json"))
        XCTAssertTrue(document.contains("Bild [S1][S2]."))

        let log = try XCTUnwrap(report.trashLog)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: log)) as? [[String]])
        XCTAssertEqual(Set(entries.map { ($0[0] as NSString).lastPathComponent }), [dupName, pdf])

        // A rerun finds nothing left to merge.
        let again = try await ExactDuplicateMerge.run(options: options(apply: false))
        XCTAssertEqual(again.rows.map(\.outcome), [.skipped("\(replyB): origin differs from the kept copy")])
    }

    func testUnreadableMarksStopTheMergeBeforeAnythingMoves() async throws {
        let bytes = Data("{\"marks\":".utf8)
        try bytes.write(to: state.appendingPathComponent("marks.json"), options: .atomic)
        let document = try Data(contentsOf: me.appendingPathComponent("docs/me_structured.md"))
        do {
            _ = try await ExactDuplicateMerge.run(options: options(apply: true))
            XCTFail("expected the merge to refuse")
        } catch { XCTAssertTrue(error is AgentMarkStore.Unreadable, "\(error)") }
        for name in [kept, dupName, pdf, pdfCopy] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: rec.appendingPathComponent(name).path), name)
        }
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent("marks.json")), bytes)
        XCTAssertEqual(try Data(contentsOf: me.appendingPathComponent("docs/me_structured.md")), document)
    }
}
