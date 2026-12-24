import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// `wimm-cli secretary hold`: Wimm sets explicit user holds on existing registry
/// rows; preparation then reports the source as held and never reads it.
final class SecretaryUserHoldTests: XCTestCase {
    private var root: URL!
    private var document: URL { root.appendingPathComponent("docs/me.md") }
    private var registry: URL { document.deletingPathExtension().appendingPathExtension("sources.json") }
    private var media: URL { root.appendingPathComponent("recordings/lost.txt") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hold-test-\(UUID().uuidString)")
        for name in ["library/Recordings", "docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        // As on the Mac: the workspace reaches the library's notes through a link.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("recordings"),
                                                   withDestinationURL: root.appendingPathComponent("library/Recordings"))
        // What lost-to-text leaves: an old sidecar, now beside a new .txt.
        try "[Расшифровка утраченной аудиозаписи · 1 мин · записано 2026-01-14 09:12]\n\nтекст".write(to: media, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: media)) { $0["recordingId"] = "lost"; return true }
        try "# Документ\n\nТекст.\n".write(to: document, atomically: true, encoding: .utf8)
        try "# Источники".write(to: root.appendingPathComponent("secretary/protocol/packet.md"), atomically: true, encoding: .utf8)
        try "## Открытые вопросы\n\nНет.\n".write(to: root.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)
        try writeRegistry([
            ["source_id": "S1", "path": "../recordings/lost.meta.json", "note_file": "lost.m4a", "status": "pending",
             "reason": "old", "wimm_unindexed": "2026-10-25: no media"],
            ["source_id": "S2", "path": "../recordings/other.meta.json", "note_file": "other.txt", "status": "applied", "reason": "kept"],
        ])
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func writeRegistry(_ sources: [[String: Any]]) throws {
        var counts: [String: Int] = [:]
        for source in sources { counts[source["status"] as! String, default: 0] += 1 }
        try JSONSerialization.data(withJSONObject: ["sources": sources, "source_count": sources.count, "counts": counts,
                                                    "batches": [["original": true]]], options: [.prettyPrinted, .sortedKeys]).write(to: registry)
    }

    private func rows() throws -> [String: [String: Any]] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as! [String: Any]
        return Dictionary(uniqueKeysWithValues: (root["sources"] as! [[String: Any]]).map { ($0["source_id"] as! String, $0) })
    }

    func testDryRunChangesNothingAndApplyHoldsTheExactFile() throws {
        let before = try Data(contentsOf: registry)
        let dry = try SecretaryUserHold.hold(document: document, files: ["lost.txt", "missing.txt"], reason: "user said hold", apply: false)
        XCTAssertEqual(dry.held, ["S1": "lost.txt"])
        XCTAssertEqual(dry.notInRegistry, ["missing.txt"])
        XCTAssertEqual(try Data(contentsOf: registry), before, "a dry run writes nothing")

        let applied = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "user said hold", apply: true)
        XCTAssertEqual(applied.held, ["S1": "lost.txt"])
        let row = try rows()["S1"]!
        let hold = row["user_exclusion"] as! [String: Any]
        XCTAssertEqual(hold["active"] as? Bool, true)
        XCTAssertEqual(hold["authority"] as? String, "user")
        XCTAssertEqual(hold["scope"] as? String, "source")
        XCTAssertEqual(hold["resume"] as? String, "explicit_user_release")
        XCTAssertEqual(hold["reason"] as? String, "user said hold")
        XCTAssertEqual(row["note_file"] as? String, "lost.txt")
        XCTAssertEqual((row["media_file_history"] as? [[String: Any]])?.first?["previous_file"] as? String, "lost.m4a")
        XCTAssertEqual(row["status"] as? String, "pending", "status untouched")
        XCTAssertEqual(row["wimm_unindexed"] as? String, "2026-10-25: no media", "other flags untouched")
        XCTAssertEqual(try rows()["S2"]!["reason"] as? String, "kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(applied.registryBackup!).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("secretary/runs/.lock").path))

        let again = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "user said hold", apply: true)
        XCTAssertEqual(again.alreadyHeld, ["S1"])
        XCTAssertTrue(again.held.isEmpty)
    }

    /// The hold is the one preparation honours: the note is listed as held, never read.
    func testPreparationReportsTheHeldNoteAndReadsNothing() throws {
        // Clear the old flag so only the hold can keep the note out.
        try writeRegistry([["source_id": "S1", "path": "../recordings/lost.meta.json", "note_file": "lost.m4a",
                            "status": "pending", "reason": "old"]])
        _ = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "user said hold", apply: true)
        let task = SecretaryTask(id: "hold-prepare", kind: .pass, workspace: SecretaryWorkspace(document: document)!,
                                 threads: [], wimmCLI: "/usr/bin/true", createdAt: Date(), packetMode: true)
        let library = RecallLibrary([RecallNote(id: "lost", date: Date(), kind: "text", title: nil, summary: nil,
                                                text: "x", filePath: media.path, updated: Date())])
        let store = AgentMarkStore(directory: root.appendingPathComponent("state"))
        XCTAssertThrowsError(try SecretaryPacket.prepare(task: task, library: library, marks: store)) {
            XCTAssertTrue($0.localizedDescription.contains("explicitly held"), $0.localizedDescription)
        }
        XCTAssertTrue(try store.marks().isEmpty)
    }

    func testTwoRowsForOneSidecarAreNotGuessed() throws {
        try writeRegistry([
            ["source_id": "S1", "path": "../recordings/lost.meta.json", "note_file": "lost.m4a", "status": "pending"],
            ["source_id": "S3", "path": "../recordings/lost.meta.json", "note_file": "lost_Attach_1.jpg", "status": "pending"],
        ])
        let before = try Data(contentsOf: registry)
        let report = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "r", apply: true)
        XCTAssertEqual(report.ambiguous, ["lost.txt"])
        XCTAssertEqual(try Data(contentsOf: registry), before)
    }

    func testUndoRestoresTheExactRowAndLeavesChangedRowsAlone() throws {
        let before = try rows()["S1"]!
        let held = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "r", apply: true)
        XCTAssertEqual(try SecretaryUserHold.heldFiles(document: document, runID: held.runID), ["lost.txt"])

        let dry = try SecretaryUserHold.undo(document: document, runID: held.runID, files: ["lost.txt", "other.txt"], apply: false)
        XCTAssertEqual(dry.held, ["S1": "lost.txt"])
        XCTAssertEqual(dry.notInRegistry, ["other.txt"], "S2 was not held by that run")

        let undone = try SecretaryUserHold.undo(document: document, runID: held.runID, files: ["lost.txt"], apply: true)
        XCTAssertEqual(undone.held, ["S1": "lost.txt"])
        XCTAssertTrue(SecretaryRegistryRevision.equal(try rows()["S1"]!, before), "row is back to its pre-hold copy")

        // Held again, then edited by someone: undo refuses that row.
        let again = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "r", apply: true)
        var root = try JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as! [String: Any]
        var sources = root["sources"] as! [[String: Any]]
        sources[0]["status"] = "applied"; root["sources"] = sources
        try JSONSerialization.data(withJSONObject: root).write(to: registry)
        let refused = try SecretaryUserHold.undo(document: document, runID: again.runID, files: ["lost.txt"], apply: true)
        XCTAssertEqual(refused.ambiguous, ["lost.txt"])
        XCTAssertEqual(try rows()["S1"]!["status"] as? String, "applied")
    }

    /// A held note is never offered, so it must not pin the pass boundary; releasing it
    /// moves a boundary that passed it back, so the next pass offers it again.
    func testHeldNoteDoesNotPinTheBoundaryAndReleaseBringsItBack() throws {
        try writeRegistry([["source_id": "S1", "path": "../recordings/lost.meta.json", "note_file": "lost.m4a",
                            "status": "noise", "reason": "old"]])
        _ = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "user said hold", apply: true)
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        let held = SecretaryUserHold.heldNotes(workspace: workspace)
        XCTAssertTrue(held(media))
        XCTAssertFalse(held(root.appendingPathComponent("recordings/other.txt")))

        let library = root.appendingPathComponent("library")
        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: library))
        let store = AgentMarkStore(directory: library.appendingPathComponent("AgentState"))
        let boundary = Date(timeIntervalSince1970: 1_000_000), changed = boundary.addingTimeInterval(10)
        try store.setPass(.init(asOf: boundary, cursor: nil, comment: nil, setAt: boundary))
        for url in [media, FileStore.metadataURL(forRecordingURL: media)] {
            try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: url.path)
        }
        let free = root.appendingPathComponent("docs/other.md")
        let pinned = try XCTUnwrap(try SecretaryPassPlanner.scan(document: free, core: core))
        XCTAssertEqual(pinned.oldestPending, changed, "without the hold the unmarked note waits")
        let scan = try XCTUnwrap(try SecretaryPassPlanner.scan(document: document, core: core))
        XCTAssertEqual(scan.pending, 0)
        let started = changed.addingTimeInterval(100)
        XCTAssertEqual(SecretaryPassPlanner.advancedBoundary(after: scan, started: started), started)
        try store.setPass(.init(asOf: started, cursor: nil, comment: nil, setAt: started))

        let mtime = Date(timeIntervalSince1970: 1_000_050)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: media.path)
        try FileManager.default.setAttributes([.modificationDate: mtime],
                                              ofItemAtPath: FileStore.metadataURL(forRecordingURL: media).path)
        let released = try SecretaryUserHold.release(document: document, files: ["lost.txt"], reason: "user resumed",
                                                     apply: true, marks: store)
        XCTAssertEqual(released.held, ["S1": "lost.txt"])
        XCTAssertFalse(SecretaryUserHold.heldNotes(workspace: workspace)(media))
        XCTAssertEqual(try store.pass()?.asOf, LibraryRecallSource.lastChange(of: media))
        XCTAssertLessThan(try XCTUnwrap(store.pass()?.asOf), started)
    }

    func testUnreadableMarksKeepTheHold() throws {
        _ = try SecretaryUserHold.hold(document: document, files: ["lost.txt"], reason: "user said hold", apply: true)
        let state = root.appendingPathComponent("state"), before = try Data(contentsOf: registry)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("{\"marks\":".utf8).write(to: state.appendingPathComponent("marks.json"))
        XCTAssertThrowsError(try SecretaryUserHold.release(document: document, files: ["lost.txt"], reason: "user resumed",
                                                           apply: true, marks: AgentMarkStore(directory: state))) {
            XCTAssertTrue($0 is AgentMarkStore.Unreadable, "\($0)")
        }
        XCTAssertEqual(try Data(contentsOf: registry), before)
    }
}
