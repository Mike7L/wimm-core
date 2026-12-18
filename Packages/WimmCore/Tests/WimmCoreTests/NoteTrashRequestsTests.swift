import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class NoteTrashRequestsTests: XCTestCase {
    private var base: URL!
    private var queue: URL { NoteTrashRequests.queueDirectory() }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-trash-requests-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    private func makeNote(_ name: String) throws -> URL {
        let url = FileStore.recordingsDirectory().appendingPathComponent(name)
        try Data("audio".utf8).write(to: url)
        try Data(#"{"duration":0.7}"#.utf8).write(to: FileStore.metadataURL(forRecordingURL: url))
        return url
    }

    /// A request as `wimm notes trash --apply` writes it.
    @discardableResult
    private func request(_ names: [String], id: String = UUID().uuidString.lowercased(),
                         expires: String = "2099-01-01T00:00:00+01:00") throws -> String {
        let body: [String: Any] = ["version": 1, "id": id, "createdAt": "2026-12-18T10:00:00+01:00",
                                   "expiresAt": expires, "names": names, "origin": "mac"]
        try JSONSerialization.data(withJSONObject: body).write(to: queue.appendingPathComponent("\(id).request"))
        return id
    }

    /// The real move with no sync engine (Studio passes its live one).
    private let realTrash: NoteTrashRequests.TrashOne = { url in
        await NoteTrash.moveToTrashReporting(url, cloudSync: nil)
    }

    func testOnlyListedNotesMoveWithSidecarsAndTheReceiptSaysSo() async throws {
        let a = try makeNote("Wimm_2026-01-02_03-04-05_AAAA0001.aac")
        let keep = try makeNote("Wimm_2026-01-02_03-04-06_AAAA0002.aac")
        let id = try request([a.lastPathComponent, "missing.aac"])

        let receipts = await NoteTrashRequests.runPending(trash: realTrash)

        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.id, id)
        XCTAssertEqual(receipt.status, "done")
        XCTAssertEqual(receipt.notes.map(\.name), [a.lastPathComponent, "missing.aac"])
        XCTAssertEqual(receipt.notes.map(\.result), ["trashed", "refused"])
        XCTAssertEqual(receipt.notes[1].reason, "not found in Recordings")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: a).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        let trashed = FileStore.trashDirectory().appendingPathComponent(a.lastPathComponent)
        let meta = try JSONSerialization.jsonObject(
            with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: trashed))) as? [String: Any]
        XCTAssertEqual(meta?["trashed"] as? Bool, true)

        // The request is used up; the receipt stays for the CLI.
        let left = try FileManager.default.contentsOfDirectory(atPath: queue.path).sorted()
        XCTAssertEqual(left, ["\(id).receipt.json"])
        let written = try JSONDecoder().decode(NoteTrashRequests.Receipt.self,
                                               from: Data(contentsOf: queue.appendingPathComponent(left[0])))
        XCTAssertEqual(written, receipt)
        let again = await NoteTrashRequests.runPending(trash: realTrash)
        XCTAssertTrue(again.isEmpty)
    }

    func testCancelledExpiredInvalidAndRecordingNotesAreNotMoved() async throws {
        let a = try makeNote("Wimm_2026-01-02_03-04-05_AAAA0003.aac")
        let live = try makeNote("Wimm_2026-01-02_03-04-05_AAAA0004.aac")
        // Cancelled by the CLI (the rename Studio's claim cannot follow).
        let cancelled = try request([a.lastPathComponent])
        try FileManager.default.moveItem(at: queue.appendingPathComponent("\(cancelled).request"),
                                         to: queue.appendingPathComponent("\(cancelled).cancelled"))
        let expired = try request([a.lastPathComponent], expires: "2020-01-01T00:00:00+01:00")
        let bad = UUID().uuidString.lowercased()
        try Data("{".utf8).write(to: queue.appendingPathComponent("\(bad).request"))
        let recording = try request([live.lastPathComponent])

        let liveName = live.lastPathComponent
        let receipts = await NoteTrashRequests.runPending(isRecording: { $0.lastPathComponent == liveName },
                                                          trash: { url in
            XCTFail("moved \(url.lastPathComponent)")
            return (url, .sent)
        })

        let byID = Dictionary(uniqueKeysWithValues: receipts.map { ($0.id, $0) })
        XCTAssertNil(byID[cancelled])
        XCTAssertEqual(byID[expired]?.status, "expired")
        XCTAssertEqual(byID[expired]?.notes.first?.reason, "request expired")
        XCTAssertEqual(byID[bad]?.status, "invalid")
        XCTAssertEqual(byID[recording]?.notes.first?.reason, "being recorded")
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }

    func testCloudOutcomeAndAnInterruptedClaimAreReported() async throws {
        let a = try makeNote("Wimm_2026-01-02_03-04-05_AAAA0005.aac")
        let id = try request([a.lastPathComponent])
        // Studio quit after claiming it.
        try FileManager.default.moveItem(at: queue.appendingPathComponent("\(id).request"),
                                         to: queue.appendingPathComponent("\(id).claimed"))
        let receipts = await NoteTrashRequests.runPending(trash: { url in
            let result = await NoteTrash.moveToTrashReporting(url, cloudSync: nil)
            return (result.trashed, .queued)
        })
        XCTAssertEqual(receipts.map(\.id), [id])
        XCTAssertEqual(receipts.first?.notes.first?.cloud, "queued")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.appendingPathComponent("\(id).claimed").path))
    }

    func testRejectsPathsSidecarsAndDuplicates() throws {
        let a = try makeNote("Wimm_2026-01-02_03-04-05_AAAA0006.aac")
        let plan = NoteTrashBatch.plan(names: [
            a.lastPathComponent, a.lastPathComponent,
            "../escape.aac",
            "Wimm_2026-01-02_03-04-05_AAAA0006.meta.json",
            "missing.aac",
            "",
        ])
        XCTAssertEqual(plan.notes.count, 1)
        XCTAssertEqual(plan.rejected.map(\.reason), [.duplicate, .notAName, .notANote, .notFound])
    }
}
