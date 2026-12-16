import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

final class VoiceNoteCreateTests: XCTestCase {
    private var root: URL!
    private var directory: URL { root.appendingPathComponent("Recordings") }
    private var receipts: URL { root.appendingPathComponent("Cache/receipts.json") }
    private let request = VoiceNoteCreate.Request(title: " Калитка ", markdown: "У зелёной калитки семь ступеней.\n")
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-create-\(UUID())")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func save(_ request: VoiceNoteCreate.Request? = nil, after seconds: TimeInterval = 0,
                      isPrivate: Bool = false) throws -> VoiceNoteCreate.Receipt {
        try VoiceNoteCreate.save(request ?? self.request, directory: directory, receipts: receipts,
                                 now: start.addingTimeInterval(seconds), isPrivate: { isPrivate })
    }

    private func notes() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
    }

    func testSavedNoteIsAnOrdinaryNoteAndReadsBackAtOnce() async throws {
        let receipt = try save()
        XCTAssertFalse(receipt.repeated)
        let file = try XCTUnwrap(notes().first)
        XCTAssertEqual(try Data(contentsOf: file), Data(request.markdown.utf8))
        let note = await NoteBuilder.build(file: file, index: 0, metaRepo: MetadataRepository(),
                                           transcriptRepo: TranscriptRepository())
        XCTAssertEqual(note.id.uuidString, receipt.id)
        XCTAssertEqual(note.title, "Калитка")
        let sidecar = try XCTUnwrap(RecallSidecar.load(forRecordingURL: file))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: sidecar.data) as? [String: Any])
        XCTAssertEqual(raw["origin"] as? [String: String], ["source": "agent-discussion", "channel": "phone-relay"])
        XCTAssertNotNil(raw["recordingId"])

        let read = try XCTUnwrap(VoiceNoteCreate.note(id: receipt.id.lowercased(), directory: directory, receipts: receipts))
        XCTAssertEqual(read.id, receipt.id)
        XCTAssertEqual(read.text, request.markdown)
        XCTAssertFalse(read.truncated)
        XCTAssertNil(VoiceNoteCreate.note(id: String(receipt.id.prefix(8)), directory: directory, receipts: receipts))
        let stored = try String(contentsOf: receipts, encoding: .utf8)
        XCTAssertFalse(stored.contains("калитк"), "the receipts file holds no note text")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any])
        XCTAssertEqual(json["status"] as? String, "saved")
    }

    func testRepeatInsideWindowReturnsTheSameNote() throws {
        let first = try save()
        let again = try save(after: 599)
        XCTAssertTrue(again.repeated)
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(try notes().count, 1)
        XCTAssertNotEqual(try save(.init(title: "Калитка", markdown: "Ступеней восемь."), after: 5).id, first.id)
        XCTAssertNotEqual(try save(after: 600).id, first.id, "after the window the same words are a new note")
        XCTAssertEqual(try notes().count, 3)
    }

    func testSaveCutOffAtAnyPointIsFinishedNotDuplicated() throws {
        let first = try save()
        let file = try XCTUnwrap(notes().first)
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipts)) as? [[String: Any]])
        entries[0]["note"] = nil
        let reserved = try JSONSerialization.data(withJSONObject: entries)

        // Died after the note and its sidecar, before the receipt.
        try reserved.write(to: receipts)
        XCTAssertEqual(try save(after: 3).id, first.id)
        // Died with half the text on disk and no sidecar.
        try reserved.write(to: receipts)
        try FileManager.default.removeItem(at: sidecar)
        try Data("У зелё".utf8).write(to: file)
        let resumed = try save(after: 6)
        XCTAssertEqual(resumed.id, first.id)
        XCTAssertTrue(resumed.repeated)
        XCTAssertEqual(try Data(contentsOf: file), Data(request.markdown.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        // Died right after the reservation.
        try reserved.write(to: receipts)
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try save(after: 9).id, first.id)
        XCTAssertEqual(try notes().count, 1)
    }

    func testDeletedNoteIsNotRevivedUnderItsOldIdentity() throws {
        let first = try save()
        let file = try XCTUnwrap(notes().first)
        try FileManager.default.removeItem(at: file)
        let second = try save(after: 30)
        XCTAssertFalse(second.repeated)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNotEqual(try XCTUnwrap(notes().first).lastPathComponent, file.lastPathComponent)
    }

    func testPrivateModeAndEmptyTextWriteNothing() throws {
        XCTAssertThrowsError(try save(isPrivate: true)) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        XCTAssertThrowsError(try save(.init(title: "T", markdown: " \n")))
        XCTAssertEqual(try notes().count, 0)
        XCTAssertNil(VoiceNoteCreate.note(id: UUID().uuidString, directory: directory, receipts: receipts))
    }

    func testParallelRepeatsMakeOneNote() throws {
        let lock = NSLock()
        nonisolated(unsafe) var ids: Set<String> = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            if let receipt = try? save() { lock.withLock { _ = ids.insert(receipt.id) } }
        }
        XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(try notes().count, 1)
    }

    func testOnlyTheNewestReceiptsAreKept() throws {
        let first = try save()
        for index in 1...VoiceNoteCreate.kept {
            _ = try save(.init(title: "T", markdown: "note \(index)"), after: Double(index))
        }
        XCTAssertNil(VoiceNoteCreate.note(id: first.id, directory: directory, receipts: receipts))
        XCTAssertEqual(try notes().count, VoiceNoteCreate.kept + 1)
    }
}
