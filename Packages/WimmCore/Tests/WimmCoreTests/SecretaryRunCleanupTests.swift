import Foundation
import XCTest
@testable import WimmSecretary

final class SecretaryRunCleanupTests: XCTestCase {
    private var root: URL!
    private var workspace: SecretaryWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("runcleanup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("secretary/runs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        let doc = root.appendingPathComponent("docs/me.md")
        try Data("# T\n".utf8).write(to: doc)
        workspace = try XCTUnwrap(SecretaryWorkspace(document: doc))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeRun(_ id: String, outcome: SecretaryRunRecord.Outcome?, runJSON: Bool = true) throws {
        let dir = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("export/sources"), withIntermediateDirectories: true)
        if runJSON {
            var record = SecretaryRunRecord(id: id, kind: .pass, doc: "docs/me.md", executor: "claude-code", model: "haiku",
                                            workflow: "file-packet", threadIDs: [], startedAt: "2026-11-04T10:00:00Z", finishedAt: nil)
            record.outcome = outcome
            try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("run.json"))
        }
        let blob = Data(repeating: 7, count: 1000)
        for name in [SecretaryRegistryRevision.snapshotName, "response.json", "result.json", "registry-before-host.json",
                     "packet-queue-before.md", "export/manifest.json", "export/input.json", "export/packet-001.md",
                     "export/sources/S1.txt"] {
            try blob.write(to: dir.appendingPathComponent(name))
        }
    }

    private func exists(_ id: String, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: workspace.runDirectory(id).appendingPathComponent(name).path)
    }

    func testRemovesOnlyHeavyCopiesOfOldFinishedRuns() throws {
        try makeRun("20261101-100000-aaaa", outcome: .failed)
        try makeRun("20261102-100000-bbbb", outcome: nil)                 // open session
        try makeRun("20261103-100000-cccc", outcome: nil, runJSON: false) // prepared, never run
        try makeRun("20261104-100000-dddd", outcome: .succeeded)          // newest, kept

        let plan = SecretaryRunCleanup.plan(in: workspace, keepLatest: 1)
        XCTAssertEqual(plan.runIDs, ["20261101-100000-aaaa"])
        XCTAssertEqual(plan.bytes, 4000)

        let freed = try SecretaryRunCleanup.apply(plan, in: workspace)
        XCTAssertEqual(freed, 4000)
        let old = "20261101-100000-aaaa"
        XCTAssertFalse(exists(old, SecretaryRegistryRevision.snapshotName))
        XCTAssertFalse(exists(old, "export/input.json"))
        XCTAssertFalse(exists(old, "export/packet-001.md"))
        XCTAssertFalse(exists(old, "export/sources"))
        for kept in ["run.json", "response.json", "result.json", "registry-before-host.json",
                     "packet-queue-before.md", "export/manifest.json"] {
            XCTAssertTrue(exists(old, kept), kept)
        }
        for id in ["20261102-100000-bbbb", "20261103-100000-cccc", "20261104-100000-dddd"] {
            XCTAssertTrue(exists(id, SecretaryRegistryRevision.snapshotName), id)
            XCTAssertTrue(exists(id, "export/input.json"), id)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.runsDirectory.appendingPathComponent(".lock").path))
        XCTAssertTrue(SecretaryRunCleanup.plan(in: workspace, keepLatest: 1).runIDs.isEmpty)
    }

    func testRefusesWhileAPassHoldsTheLock() throws {
        try makeRun("20261101-100000-aaaa", outcome: .failed)
        try makeRun("20261104-100000-dddd", outcome: .succeeded)
        let plan = SecretaryRunCleanup.plan(in: workspace, keepLatest: 1)
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: "20261104-100000-dddd")
        defer { lock.release() }
        XCTAssertThrowsError(try SecretaryRunCleanup.apply(plan, in: workspace))
        XCTAssertTrue(exists("20261101-100000-aaaa", SecretaryRegistryRevision.snapshotName))
    }
}
