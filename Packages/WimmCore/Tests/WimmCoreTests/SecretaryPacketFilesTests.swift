import Foundation
import XCTest
import WimmDomain
@testable import WimmInfrastructure
@testable import WimmSecretary

final class SecretaryPacketFilesTests: XCTestCase {
    private var root: URL!
    private var marks: AgentMarkStore!
    private var core: RustCore!
    private var document: URL { root.appendingPathComponent("docs/me.md") }
    private var registry: URL { document.deletingPathExtension().appendingPathExtension("sources.json") }
    private var files: [URL] { ["one", "two"].map { root.appendingPathComponent("library/Recordings/\($0).txt") } }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("secretary-files-\(UUID().uuidString)")
        for path in ["docs", "secretary/protocol"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        (marks, core) = try makeLinkedLibrary(in: root)
        for (i, file) in files.enumerated() {
            try "Источник \(i): «Ёж 🦔»; это план, не исполненное действие.\n".write(to: file, atomically: true, encoding: .utf8)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { $0["recordingId"] = "note-\(i)"; return true }
        }
        try "# Личный документ\n\n## Маяк\n\nСтарый факт [S1].\n\n## Другая тема\n\nСтарый факт [S2].\n\n[S1]: ../recordings/one.meta.json\n[S2]: ../recordings/two.meta.json\n".write(to: document, atomically: true, encoding: .utf8)
        try "Сохранять все варианты и различать планы и факты.".write(to: root.appendingPathComponent("secretary/protocol/packet.md"), atomically: true, encoding: .utf8)
        try "## Открытые вопросы\n\nНет.\n".write(to: root.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)
        let rows = files.enumerated().map { i, file in
            ["source_id": "S\(i + 1)", "path": "../recordings/\(file.deletingPathExtension().lastPathComponent).meta.json",
             "note_file": file.lastPathComponent, "status": "pending", "reason": "unread"]
        }
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": 2, "counts": ["pending": 2], "batches": []]).write(to: registry)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }
    private func prepare() async throws -> [String: Any] {
        try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks))
    }

    func testUnreadPendingAdmitsOldUnchangedMarkedNoteWithoutReopeningReadNote() async throws {
        var data = try object(Data(contentsOf: registry))
        var rows = data["sources"] as! [[String: Any]]
        rows[0]["primary_text_read"] = false
        rows[1]["primary_text_read"] = true
        data["sources"] = rows
        try JSONSerialization.data(withJSONObject: data).write(to: registry)
        let fp = NoteFingerprint.read(forRecordingURL: files[0])
        try marks.update([files[0].lastPathComponent: .init(status: .pending, source: "S1", markedAt: Date(),
            noteId: "note-0", text: fp.text, analysis: fp.analysis)])
        try marks.setPass(.init(asOf: .distantFuture, cursor: nil, comment: nil, setAt: Date()))
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, unreadPending: true))
        XCTAssertEqual(m["source_count"] as? Int, 1)
        let input = try object(Data(contentsOf: URL(fileURLWithPath: m["input"] as! String)))
        XCTAssertEqual((input["sources"] as? [[String: Any]])?.compactMap { $0["source"] as? String }, ["S1"])
        XCTAssertEqual(try marks.mark(forFile: files[0].lastPathComponent)?.status, .pending)
    }

    func testUnreadPendingLeavesOverflowForLaterPackets() async throws {
        for file in files {
            try String(repeating: "A", count: 45_000).write(to: file, atomically: true, encoding: .utf8)
        }
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, unreadPending: true))
        XCTAssertEqual(m["source_count"] as? Int, 1)
        XCTAssertTrue(try marks.marks().isEmpty)
        let rows = try object(Data(contentsOf: registry))["sources"] as! [[String: Any]]
        XCTAssertEqual(rows.filter { $0["status"] as? String == "pending" }.count, 2)
    }

    func testTwoHundredKBIsNotRoundedTo192() async throws {
        for file in files {
            try String(repeating: "A", count: 99_000).write(to: file, atomically: true, encoding: .utf8)
        }
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 200, core: core, marks: marks, unreadPending: true))
        XCTAssertEqual(m["source_budget_bytes"] as? Int, 200_000)
        XCTAssertEqual(m["source_count"] as? Int, 2)
        XCTAssertGreaterThan(m["source_text_bytes"] as! Int, 192_000)
        XCTAssertLessThanOrEqual(m["source_text_bytes"] as! Int, 200_000)
    }

    func testExpandedContextBudgetReadsLongSectionWithoutChangingSourcesOrMarks() async throws {
        let paragraphs = (0..<14).map { "Paragraph \($0): " + String(repeating: "long document context ", count: 600) }.joined(separator: "\n\n")
        try ("# Document\n\n## Long section\n\n" + paragraphs + "\n").write(to: document, atomically: true, encoding: .utf8)
        let original = try Data(contentsOf: document)
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, contextKB: 256))
        XCTAssertEqual(m["document_read_budget_bytes"] as? Int, 256_000)
        let id = m["run_id"] as! String
        var offset = 0, complete = false
        for _ in 0..<20 {
            let result = try read(id, "section", "Long section", offset: offset, limit: 24_000)
            let item = (result["read_results"] as! [[String: Any]])[0]
            if item["status"] as? String == "complete" { complete = true; break }
            let next = item["next_offset"] as? Int ?? offset
            XCTAssertGreaterThan(next, offset)
            if next <= offset { break }
            offset = next
        }
        XCTAssertTrue(complete)
        XCTAssertTrue(try marks.marks().isEmpty)
        XCTAssertEqual(try Data(contentsOf: document), original)
    }

    func testAnUnreadAttachmentIsOfferedAndMarkedAsItself() async throws {
        let attachment = root.appendingPathComponent("library/Recordings/one_Attach_Text.txt")
        try "Полный текст вложения, который журнал группирует с родителем.".write(to: attachment, atomically: true, encoding: .utf8)
        let sidecar = FileStore.metadataURL(forRecordingURL: attachment)
        try FileStore.mutateSidecar(at: sidecar) { $0["recordingId"] = "attachment-fixture"; return true }
        let row: [String: Any] = ["source_id": "S3", "note_file": attachment.lastPathComponent,
                                  "path": "../recordings/" + sidecar.lastPathComponent, "status": "pending"]
        // A picture of a PDF's page is no source of its own, even with a row.
        for name in ["preview.pdf", "preview.heic"] {
            try Data("invented".utf8).write(to: root.appendingPathComponent("library/Recordings/\(name)"))
        }
        try FileStore.mutateSidecar(at: root.appendingPathComponent("library/Recordings/preview.meta.json")) { $0["recordingId"] = "preview"; return true }
        let page: [String: Any] = ["source_id": "S4", "note_file": "preview.heic", "path": "../recordings/preview.meta.json", "status": "pending"]
        let packetRows = try object(Data(contentsOf: registry))["sources"] as! [[String: Any]]
        try JSONSerialization.data(withJSONObject: ["sources": packetRows + [row, page], "source_count": 4, "counts": ["pending": 4], "batches": []]).write(to: registry)
        let result = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, unreadPending: true))
        XCTAssertEqual(Set(result["source_ids"] as! [String]), ["S1", "S2", "S3"])
        XCTAssertTrue(try marks.marks().isEmpty)
        let body = try JSONSerialization.data(withJSONObject: ["done_no_additions": ["S1", "S2", "S3"].map { ["source": $0, "reason": "Повтор."] }])
        let applied = try object(await SecretaryPacketFiles.apply(runID: result["run_id"] as! String, response: body,
            core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(Set(applied["stored_sources"] as! [String]), ["S1", "S2", "S3"])
        XCTAssertEqual(try marks.marks()[attachment.lastPathComponent]?.source, "S3")
        XCTAssertEqual(try marks.marks()[files[0].lastPathComponent]?.source, "S1")
        XCTAssertEqual(applied["findings"] as! [String], ["S4: Wimm mark does not match registry status."], "the page has no mark of its own")
    }

    func testRetryFeedbackIsBoundToItsSourcesAndNeverAppliesRejectedEdits() async throws {
        let manifest = try await prepare(), id = manifest["run_id"] as! String
        let before = try Data(contentsOf: document)
        let body = try JSONSerialization.data(withJSONObject: ["edits": [["operation": "insert_after", "block": "b0", "match": "invalid extra field", "text": "Новый факт [S1].", "sources": ["S1"]]]])
        let result = try object(await SecretaryPacketFiles.apply(runID: id, response: body, core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(result["accepted"] as? Bool, false)
        let directory = root.appendingPathComponent("secretary/runs/" + id)
        let feedback = SecretaryPacketFiles.priorValidationFeedback(directory: directory, sourceIDs: ["S1", "S2"])
        XCTAssertTrue(feedback?.contains("HOST VALIDATION FEEDBACK") == true)
        XCTAssertNil(SecretaryPacketFiles.priorValidationFeedback(directory: directory, sourceIDs: ["S9"]))
        XCTAssertTrue(try marks.marks().isEmpty)
        XCTAssertEqual(try Data(contentsOf: document), before)
    }

    private func read(_ id: String, _ operation: String, _ query: String = "", offset: Int = 0, limit: Int = 8000, refresh: Bool = false, tail: Bool = false) throws -> [String: Any] {
        try object(SecretaryPacketFiles.read(runID: id, operation: operation, query: query, offset: offset,
            limit: limit, refresh: refresh, tail: tail, core: core, marks: marks))
    }
    /// A diary-like section: one heading and `count` paragraphs of about 4.4 KB each.
    private func prepareLongSection(_ count: Int) async throws -> String {
        let paragraphs = (0..<count).map { "Entry \($0): " + String(repeating: "long document context ", count: 200) }.joined(separator: "\n\n")
        try ("# Document\n\n## Long section\n\n" + paragraphs + "\n").write(to: document, atomically: true, encoding: .utf8)
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks))
        return m["run_id"] as! String
    }
    private func sectionResult(_ value: [String: Any]) -> (item: [String: Any], ids: [String], texts: [String]) {
        let item = (value["read_results"] as! [[String: Any]])[0]
        return (item, item["block_ids"] as? [String] ?? [], (value["document_blocks"] as? [[String: String]] ?? []).compactMap { $0["text"] })
    }

    func testSectionTailReturnsHeadingAndLastBlocksInOneCall() async throws {
        let id = try await prepareLongSection(28)
        let tail = sectionResult(try read(id, "section", "Long section", tail: true))
        XCTAssertEqual(tail.item["status"] as? String, "partial")
        XCTAssertEqual(tail.item["total_blocks"] as? Int, 29)
        XCTAssertNil(tail.item["next_offset"])
        XCTAssertEqual(tail.texts.count, tail.ids.count)
        XCTAssertTrue(tail.texts.first?.hasPrefix("## Long section") ?? false)
        XCTAssertTrue(tail.texts.last?.hasPrefix("Entry 27:") ?? false)
        XCTAssertLessThanOrEqual(tail.texts.reduce(0) { $0 + $1.utf8.count }, 8000)
        let first = try XCTUnwrap(tail.item["tail_offset"] as? Int)
        XCTAssertGreaterThan(first, 1)
        XCTAssertEqual(tail.ids.count, 1 + 29 - first)
        XCTAssertEqual(tail.item["skipped_blocks"] as? Int, first - 1)
        XCTAssertTrue(tail.texts[1].hasPrefix("Entry \(first - 1):"))
        // The returned blocks are the document's own, in order, and are admitted for edits.
        let page = sectionResult(try read(id, "section", "Long section", offset: first, limit: 24_000))
        XCTAssertEqual(page.item["status"] as? String, "complete")
        XCTAssertEqual(page.ids, Array(tail.ids.dropFirst()))
        let state = try SecretaryPacketFiles.load(id, marks: marks)
        let admitted = Set(((try object(state.input))["document_blocks"] as! [[String: String]]).compactMap { $0["id"] })
        XCTAssertTrue(admitted.isSuperset(of: tail.ids))
        XCTAssertThrowsError(try read(id, "section", "Long section", offset: 2, tail: true))
        XCTAssertThrowsError(try read(id, "find", "Entry 27", tail: true))
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testSectionTailOfShortSectionMatchesPlainRead() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let plain = sectionResult(try read(id, "section", "Маяк")), tail = sectionResult(try read(id, "section", "Маяк", tail: true))
        XCTAssertEqual(plain.item["status"] as? String, "complete")
        XCTAssertEqual(tail.item["status"] as? String, "complete")
        XCTAssertEqual(tail.ids, plain.ids); XCTAssertEqual(tail.texts, plain.texts)
        XCTAssertFalse(tail.ids.isEmpty)
        XCTAssertNil(tail.item["tail_offset"]); XCTAssertNil(tail.item["skipped_blocks"])
    }

    func testSectionTailStaysWithinDocumentReadBudget() async throws {
        let id = try await prepareLongSection(40)
        // Spend the 96 KB document read budget from the start of the section.
        var offset = 0
        for _ in 0..<20 {
            let item = sectionResult(try read(id, "section", "Long section", offset: offset, limit: 24_000)).item
            guard let next = item["next_offset"] as? Int, next > offset else { break }
            offset = next
        }
        let spent = try SecretaryPacketFiles.load(id, marks: marks).documentReadBytes
        XCTAssertLessThanOrEqual(spent, 96_000); XCTAssertGreaterThan(spent, 96_000 - 4_500)
        XCTAssertLessThan(offset, 40)
        let tail = sectionResult(try read(id, "section", "Long section", limit: 24_000, tail: true))
        // The unread last entry does not fit what is left: only the already-read heading comes back.
        XCTAssertEqual(tail.item["status"] as? String, "partial")
        XCTAssertEqual(tail.ids.count, 1)
        XCTAssertTrue(tail.texts.first?.hasPrefix("## Long section") ?? false)
        XCTAssertEqual(tail.item["tail_offset"] as? Int, 41)
        XCTAssertNotNil(tail.item["next_block_bytes"])
        XCTAssertEqual(try SecretaryPacketFiles.load(id, marks: marks).documentReadBytes, spent)
    }
    func testUnreadableMarksStopPrepareAndApply() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let body = try response(m), text = try Data(contentsOf: document), rows = try Data(contentsOf: registry)
        let file = marks.directory.appendingPathComponent("marks.json"), bad = Data("{\"marks\":".utf8)
        try bad.write(to: file, options: .atomic)
        do {
            _ = try await SecretaryPacketFiles.apply(runID: id, response: body, core: core, marks: marks, recordings: { self.files })
            XCTFail("expected apply to refuse")
        } catch { XCTAssertTrue(error is AgentMarkStore.Unreadable, "\(error)") }
        do {
            _ = try await prepare()
            XCTFail("expected prepare to refuse")
        } catch { XCTAssertTrue(error is AgentMarkStore.Unreadable, "\(error)") }
        XCTAssertEqual(try Data(contentsOf: document), text)
        XCTAssertEqual(try Data(contentsOf: registry), rows)
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }

    private func response(_ manifest: [String: Any]) throws -> Data {
        let input = try object(Data(contentsOf: URL(fileURLWithPath: manifest["input"] as! String)))
        let blocks = input["document_blocks"] as! [[String: String]]
        let first = try XCTUnwrap(blocks.first { $0["text"] == "Старый факт [S1].\n\n" })
        let second = try XCTUnwrap(blocks.first { $0["text"] == "Старый факт [S2].\n\n" })
        return try JSONSerialization.data(withJSONObject: [
            "summary": "UNTRUSTED GLOBAL CLAIM: everything finished",
            "edits": [
                ["operation": "replace_text", "block": first["id"]!, "match": "Старый факт", "text": "Новый план [S1].", "sources": ["S1"]],
                ["operation": "replace_text", "block": second["id"]!, "match": "Старый факт", "text": "Новый план [S2].", "sources": ["S2"]]
            ],
            "done_no_additions": [],
            "unfinished": [],
            "not_a_note": [],
            "questions": []
        ])
    }

    /// The queue is computed once, by `prepare`, from the library; `apply` only subtracts what it marked.
    /// A canceled recording is in no library, so it is neither offered nor left waiting.
    func testApplyTakesTheQueueFromPrepareAndACanceledRecordingDoesNotPinTheBoundary() async throws {
        let canceled = root.appendingPathComponent("library/Recordings/canceled.m4a")
        try Data([0]).write(to: canceled)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: canceled)) { $0["isCanceled"] = true; return true }
        let hourAgo = Date().addingTimeInterval(-3600)
        for url in [canceled, FileStore.metadataURL(forRecordingURL: canceled)] {
            try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: url.path)
        }
        let canceledAt = try XCTUnwrap(LibraryRecallSource.lastChange(of: canceled))
        let m = try await prepare(), id = m["run_id"] as! String
        let state = try SecretaryPacketFiles.loadTracked(id, marks: marks).state
        XCTAssertEqual(try state.packet().receipts.map { URL(fileURLWithPath: $0.file).lastPathComponent }.sorted(), ["one.txt", "two.txt"])
        XCTAssertEqual(state.waiting?.map(\.file).sorted(), ["one.txt", "two.txt"], "the saved queue is exactly what the packet offers")
        let applied = try object(await SecretaryPacketFiles.apply(runID: id, response: try response(m), core: core, marks: marks,
                                                                  recordings: { self.files + [canceled] }))
        XCTAssertEqual(applied["findings"] as? [String], [])
        XCTAssertEqual(applied["remaining_notes"] as? Int, 0)
        XCTAssertEqual(Set(try marks.marks().keys), ["one.txt", "two.txt"])
        XCTAssertGreaterThan(try XCTUnwrap(marks.pass()?.asOf), canceledAt, "the boundary reached the start of the pass")
    }

    /// A note that did not fit the packet stays in the saved queue and holds the boundary at its change.
    func testNoteLeftOutOfThePacketHoldsTheBoundary() async throws {
        // Only S1 is registered and cited; two.txt is an older new note that the one-source packet leaves out.
        try "# Личный документ\n\n## Маяк\n\nСтарый факт [S1].\n\n[S1]: ../recordings/one.meta.json\n".write(to: document, atomically: true, encoding: .utf8)
        let row = ["source_id": "S1", "path": "../recordings/one.meta.json", "note_file": "one.txt", "status": "pending", "reason": "unread"]
        try JSONSerialization.data(withJSONObject: ["sources": [row], "source_count": 1, "counts": ["pending": 1], "batches": []]).write(to: registry)
        let older = Date().addingTimeInterval(-600)
        try setChanged(files[1], older)
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, maxSources: 1)), id = m["run_id"] as! String
        let state = try SecretaryPacketFiles.loadTracked(id, marks: marks).state
        XCTAssertEqual(try state.packet().selected, ["S1"])
        XCTAssertEqual(state.waiting?.map(\.file).sorted(), ["one.txt", "two.txt"])
        let input = try object(Data(contentsOf: URL(fileURLWithPath: m["input"] as! String)))
        let block = try XCTUnwrap((input["document_blocks"] as! [[String: String]]).first { $0["text"] == "Старый факт [S1].\n\n" }?["id"])
        let body = try JSONSerialization.data(withJSONObject: [
            "summary": "s",
            "edits": [["operation": "replace_text", "block": block, "match": "Старый факт", "text": "Новый план [S1].", "sources": ["S1"]]],
            "done_no_additions": [], "unfinished": [], "not_a_note": [], "questions": []
        ])
        let applied = try object(await SecretaryPacketFiles.apply(runID: id, response: body, core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(applied["findings"] as? [String], [])
        XCTAssertEqual(applied["remaining_notes"] as? Int, 1)
        XCTAssertEqual(Array(try marks.marks().keys), ["one.txt"])
        // The mark store keeps whole seconds; the boundary may sit just before the note, never after it.
        let boundary = try XCTUnwrap(marks.pass()?.asOf)
        XCTAssertLessThanOrEqual(boundary, older)
        XCTAssertLessThan(older.timeIntervalSince(boundary), 1)
    }

    /// The header's "ждут после этой порции" is the saved queue without this portion, the number
    /// `apply` reports next. A held note is in neither (2026-11-17: the header said 52, apply 50).
    func testPacketHeaderPromisesWhatApplyReportsAndAHeldNoteDoesNotCount() async throws {
        let heldFile = root.appendingPathComponent("library/Recordings/held.txt")
        try "Удержанная запись.\n".write(to: heldFile, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: heldFile)) { $0["recordingId"] = "note-held"; return true }
        try "# Личный документ\n\n## Маяк\n\nСтарый факт [S1].\n\n[S1]: ../recordings/one.meta.json\n".write(to: document, atomically: true, encoding: .utf8)
        let rows: [[String: Any]] = [
            ["source_id": "S1", "path": "../recordings/one.meta.json", "note_file": "one.txt", "status": "pending", "reason": "unread"],
            ["source_id": "S3", "path": "../recordings/held.meta.json", "note_file": "held.txt", "status": "pending", "reason": "unread",
             "user_exclusion": ["active": true, "authority": "user", "scope": "source", "resume": "explicit_user_release", "reason": "не сейчас"]]]
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": 2, "counts": ["pending": 2], "batches": []]).write(to: registry)
        let older = Date().addingTimeInterval(-600)
        // The hold's own bookkeeping mark is older than the note's text, so the note is in the pass queue.
        try marks.update(["held.txt": .init(status: .pending, source: "S3", markedAt: older, noteId: "note-held",
                                            text: "old", analysis: "old", wording: "old")])
        try setChanged(files[0], older.addingTimeInterval(300)); try setChanged(files[1], older)
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, maxSources: 1)), id = m["run_id"] as! String
        let state = try SecretaryPacketFiles.loadTracked(id, marks: marks).state
        XCTAssertEqual(try state.packet().selected, ["S1"])
        XCTAssertEqual(state.waiting?.map(\.file).sorted(), ["one.txt", "two.txt"])
        let input = try object(Data(contentsOf: URL(fileURLWithPath: m["input"] as! String)))
        let unadmitted = try object(try XCTUnwrap(state.unadmitted))
        XCTAssertEqual((unadmitted["held_sources"] as? [[String: String]])?.map { $0["source"] }, ["S3"], "the held note was met and set aside")
        XCTAssertEqual(input["remaining"] as? Int, 1, "two.txt waits; held.txt is not in the queue")
        XCTAssertTrue(try XCTUnwrap(SecretaryPacketFiles.packetPages(state).first).contains("ждут после этой порции: 1 "))
        let block = try XCTUnwrap((input["document_blocks"] as! [[String: String]]).first { $0["text"] == "Старый факт [S1].\n\n" }?["id"])
        let body = try JSONSerialization.data(withJSONObject: [
            "summary": "s",
            "edits": [["operation": "replace_text", "block": block, "match": "Старый факт", "text": "Новый план [S1].", "sources": ["S1"]]],
            "done_no_additions": [], "unfinished": [], "not_a_note": [], "questions": []
        ])
        let applied = try object(await SecretaryPacketFiles.apply(runID: id, response: body, core: core, marks: marks, recordings: { self.files + [heldFile] }))
        XCTAssertEqual(applied["findings"] as? [String], [])
        XCTAssertEqual(applied["remaining_notes"] as? Int, input["remaining"] as? Int)
    }

    /// One total for the whole `apply`, the session save included, in the output, in
    /// apply-report.json and in the timing file (2026-11-17: 10.2 s printed, 14.1 s on file).
    func testApplyReportsTheSameFullTotalItWritesToTheTimingFile() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let applied = try object(await SecretaryPacketFiles.apply(runID: id, response: try response(m), core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(applied["findings"] as? [String], [])
        let printed = try XCTUnwrap(applied["timings_ms"] as? [String: Double])
        XCTAssertNotNil(printed["session_save"])
        let directory = marks.directory.appendingPathComponent("SecretaryFileSessions/\(id).timings")
        let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .map { try object(Data(contentsOf: $0)) }.filter { $0["operation"] as? String == "apply" }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?["timings_ms"] as? [String: Double], printed)
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        let report = try object(Data(contentsOf: workspace.runsDirectory.appendingPathComponent("\(id)/apply-report.json")))
        XCTAssertEqual(report["timings_ms"] as? [String: Double], printed)
        // A replay returns the report stored with the session; the new timing record is its own.
        let replayed = try object(await SecretaryPacketFiles.apply(runID: id, response: try response(m), core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(replayed["remaining_notes"] as? Int, applied["remaining_notes"] as? Int)
    }

    func testPrepareRoundTripsAcrossCallsWithoutModelMarksOrDocumentWrites() async throws {
        let before = try Data(contentsOf: document), originalRegistry = try Data(contentsOf: registry)
        let m = try await prepare(), id = m["run_id"] as! String
        XCTAssertEqual(m["source_budget_bytes"] as? Int, 64000)
        XCTAssertEqual(m["source_count"] as? Int, 2)
        XCTAssertLessThanOrEqual(m["source_text_bytes"] as! Int, 64000)
        XCTAssertEqual(try Data(contentsOf: document), before)
        XCTAssertEqual(try Data(contentsOf: registry), originalRegistry)
        XCTAssertTrue(try marks.marks().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("secretary/runs/.lock").path))
        let outline = try read(id, "outline")
        XCTAssertNotNil(outline["read_results"])
        let policy = try read(id, "part", "policy", limit: 8000)
        XCTAssertTrue((policy["text"] as? String)?.contains("No provider session") == true)
        XCTAssertThrowsError(try read("../escape", "outline"))
        XCTAssertThrowsError(try read(id, "part", "../../recordings/one.txt"))
    }

    func testPacketPagesCarryPolicyBlocksAndEverySourceWhole() async throws {
        let m = try await prepare()
        let order = try XCTUnwrap(m["read_order"] as? [String])
        XCTAssertEqual(order.first.map { URL(fileURLWithPath: $0).lastPathComponent }, "packet-001.md")
        let pages = try order.map { try String(contentsOfFile: $0, encoding: .utf8) }
        let all = pages.joined()
        XCTAssertTrue(pages[0].contains("Прочитай файл целиком."))
        XCTAssertTrue(all.contains("Сохранять все варианты и различать планы и факты."))
        XCTAssertTrue(all.contains("Старый факт [S1].\n\n"))
        XCTAssertTrue(all.contains("## Открытые вопросы"))
        let sources = URL(fileURLWithPath: m["sources"] as! String)
        for id in ["S1", "S2"] {
            let text = try String(contentsOf: sources.appendingPathComponent("\(id).txt"), encoding: .utf8)
            XCTAssertTrue(all.contains("===== источник \(id) =====\n"))
            XCTAssertTrue(all.contains(SecretaryPacketFiles.compactSourceHeader(text)), id)
            XCTAssertTrue(all.contains("===== конец источника \(id) ====="), id)
        }
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testPagesMaskKeysInExportedFiles() async throws {
        for file in files { try "Ключ GEMINI_API_KEY=AIzaSyA1b2C3d4E5f6G7h8I9j0KLmnop и тот же текст.\n".write(to: file, atomically: true, encoding: .utf8) }
        let first = try await prepare()
        let firstPages = try XCTUnwrap(first["read_order"] as? [String]).map { try String(contentsOfFile: $0, encoding: .utf8) }.joined()
        XCTAssertTrue(firstPages.contains("Сохранять все варианты и различать планы и факты."))
        for path in [first["input"], first["sources"].map { "\($0)/S1.txt" }] {
            let text = try String(contentsOfFile: path as! String, encoding: .utf8)
            XCTAssertFalse(text.contains("AIzaSyA1b2"), "key leaked into \(path!)")
            XCTAssertTrue(text.contains("GEMINI_API_KEY=[скрыто]"))
        }
        XCTAssertFalse(firstPages.contains("AIzaSyA1b2"))
        XCTAssertEqual(SecretaryPacketFiles.masked("token sk-ant-api03abcdefghijklmnopqrstuv end"), "token sk-ant-ap…[скрыто] end")
        XCTAssertEqual(SecretaryPacketFiles.masked("обычный текст: token = короткий"), "обычный текст: token = короткий")
        XCTAssertEqual(SecretaryPacketFiles.masked("private var toggleToken: NSObjectProtocol?"), "private var toggleToken: NSObjectProtocol?")
    }

    func testHeaderLinesStopAtTheFirstTextLabel() {
        let header = SecretaryPacketFiles.headerLines("""
        speech: speech
        retranscription: done 2026-11-03 (parakeet:ultra): no_speech
        coverage: ~6 s text for 139 s audio — the transcript likely misses most of the recording
        --- transcript (parakeet/ultra, 3 words) ---
        coverage: no_speech в тексте пользователя
        """)
        XCTAssertEqual(header.map { $0.prefix(while: { $0 != ":" }) }, ["speech", "retranscription", "coverage"])
    }

    func testUtf8PagingReassemblesEveryByteAndNeverAcknowledgesSource() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let path = URL(fileURLWithPath: m["sources"] as! String).appendingPathComponent("S1.txt")
        let expected = try Data(contentsOf: path)
        var offset = 0, assembled = Data()
        repeat {
            let page = try read(id, "source", "S1", offset: offset, limit: 17)
            let text = try XCTUnwrap(page["text"] as? String)
            XCTAssertFalse(text.contains("\u{FFFD}"))
            XCTAssertLessThanOrEqual(text.utf8.count, 17)
            assembled.append(Data(text.utf8))
            guard let next = page["next_offset"] as? Int else { break }
            XCTAssertGreaterThan(next, offset); offset = next
        } while true
        XCTAssertEqual(assembled, expected)
        XCTAssertTrue(try marks.marks().isEmpty)
        XCTAssertThrowsError(try read(id, "source", "S1", offset: expected.count + 1))
        XCTAssertThrowsError(try read(id, "source", "S1", limit: 0))
    }

    func testRepeatedSectionReadReturnsExistingBlocksAndWorkspaceChangesFailClosed() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let first = try read(id, "section", "Маяк"), second = try read(id, "section", "Маяк")
        let texts = { (value: [String: Any]) in (value["document_blocks"] as? [[String: String]])?.compactMap { $0["text"] } }
        XCTAssertEqual(texts(first), texts(second)); XCTAssertFalse(texts(first)?.isEmpty ?? true)
        try "new user edit".write(to: document, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try read(id, "section", "Маяк"))
        do { _ = try await SecretaryPacketFiles.apply(runID: id, response: response(m), core: core, marks: marks, recordings: { self.files }); XCTFail("stale workspace accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("workspace/policy changed")) }
        XCTAssertEqual(try String(contentsOf: document, encoding: .utf8), "new user edit")
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testRefreshRendersNewVersionAndRetainsAllVariantsWithoutIncreasingBudget() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: files[0])) {
            $0["transcription"] = ["transcript": "Fresh cloud text", "provider": "gemini", "localTranscript": "Different realtime text",
                                   "previousRuns": [["transcript": "Older local text", "provider": "parakeet"]]]; return true
        }
        _ = try read(id, "source", "S1", refresh: true)
        let exported = try String(contentsOf: URL(fileURLWithPath: m["sources"] as! String).appendingPathComponent("S1.txt"), encoding: .utf8)
        XCTAssertTrue(exported.contains("Fresh cloud text")); XCTAssertTrue(exported.contains("Different realtime text"))
        XCTAssertTrue(exported.contains("Older local text"))
        let preview = try object(await SecretaryPacketFiles.apply(runID: id, response: response(m), dryRun: true, core: core, marks: marks))
        XCTAssertEqual((preview["edits"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(preview["accepted"] as? Bool, true)
        try String(repeating: "large", count: 20_000).write(to: files[0], atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try read(id, "source", "S1", refresh: true))
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: m["sources"] as! String).appendingPathComponent("S1.txt"), encoding: .utf8), exported)
    }

    func testEditedWorkspaceExportsCannotAuthorizeEditsOrChangeReceipts() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let body = try response(m)
        try "{}".write(to: URL(fileURLWithPath: m["input"] as! String), atomically: true, encoding: .utf8)
        try "FAKE".write(to: URL(fileURLWithPath: m["sources"] as! String).appendingPathComponent("S1.txt"), atomically: true, encoding: .utf8)
        let page = try read(id, "source", "S1")
        XCTAssertTrue((page["text"] as! String).contains("Источник")); XCTAssertFalse((page["text"] as! String).contains("FAKE"))
        let result = try object(await SecretaryPacketFiles.apply(runID: id, response: body, core: core, marks: marks, recordings: { self.files }))
        XCTAssertEqual(result["stored_sources"] as? [String], ["S1", "S2"])
        XCTAssertEqual(try marks.marks().count, 2)
    }

    func testPrivateModeRejectsStoredTextAndApplyBeforeMutation() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let old = ProcessInfo.processInfo.environment["WIMM_PRIVATE_MODE"]
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        defer { if let old { setenv("WIMM_PRIVATE_MODE", old, 1) } else { unsetenv("WIMM_PRIVATE_MODE") } }
        XCTAssertThrowsError(try read(id, "source", "S1"))
        XCTAssertThrowsError(try SecretaryPacketFiles.sessionSnapshot(runID: id, marks: marks))
        XCTAssertThrowsError(try SecretaryPacketFiles.checkpointSnapshot(file: root.appendingPathComponent("unused.json.lzfse")))
        do { _ = try await SecretaryPacketFiles.apply(runID: id, response: Data("{}".utf8), core: core, marks: marks); XCTFail("private apply accepted") }
        catch { XCTAssertEqual(error as? SecretaryError, .privateMode) }
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testCachedContextReadsDoNotRewriteExportsOrStateAndRecordTimings() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let exported = URL(fileURLWithPath: m["input"] as! String).deletingLastPathComponent()
        let state = marks.directory.appendingPathComponent("SecretaryFileSessions/\(id).json")
        let paths = ["input.json", "manifest.json", "policy.md", "response.schema.json", "sources/S1.txt", "sources/S2.txt"].map { exported.appendingPathComponent($0) } + [state]
        let old = Date(timeIntervalSince1970: 1234)
        for path in paths { try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path.path) }
        let inodes = try paths.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as! NSNumber }
        for (op, query) in [("outline", ""), ("section", "Маяк"), ("find", "Старый факт")] {
            let result = try read(id, op, query)
            let timing = try XCTUnwrap(result["timings_ms"] as? [String: Double])
            XCTAssertGreaterThanOrEqual(timing["total"]!, 0)
            XCTAssertEqual((result["work_counts"] as! [String: Int])["export_files_written"] ?? 0, 0)
            XCTAssertNil((result["work_counts"] as! [String: Int])["library_note_count"])
        }
        for (index, path) in paths.enumerated() {
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            XCTAssertEqual(attributes[.modificationDate] as? Date, old, path.path)
            XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, inodes[index], path.path)
        }
        let traces = try FileManager.default.contentsOfDirectory(at: marks.directory.appendingPathComponent("SecretaryFileSessions/\(id).timings"), includingPropertiesForKeys: nil)
        XCTAssertEqual(traces.count, 4) // prepare plus three reads
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testAdmittingDocumentContextWritesOnlyInputAndManifest() async throws {
        let original = try String(contentsOf: document, encoding: .utf8)
        let padding = (0..<60).map { "Paragraph \($0) " + String(repeating: "background ", count: 80) + "\n\n" }.joined()
        try (original + padding + "## Far section\n\nUnique distant evidence.\n\n").write(to: document, atomically: true, encoding: .utf8)
        let m = try await prepare(), id = m["run_id"] as! String
        let result = try read(id, "section", "Far section")
        XCTAssertTrue((result["document_blocks"] as! [[String: String]]).contains { $0["text"]!.contains("Unique distant") })
        XCTAssertEqual((result["work_counts"] as! [String: Int])["export_files_written"], 2)
        let again = try read(id, "section", "Far section")
        XCTAssertNil((again["work_counts"] as! [String: Int])["export_files_written"])
    }

    func testDryRunSuppliesTheSectionARefusedEditNeededAndReportsTheBoundary() async throws {
        let original = try String(contentsOf: document, encoding: .utf8)
        let padding = (0..<60).map { "Paragraph \($0) " + String(repeating: "background ", count: 80) + "\n\n" }.joined()
        try (original + padding + "## Far section\n\nUnique distant evidence.\n\n").write(to: document, atomically: true, encoding: .utf8)
        let m = try await prepare(), id = m["run_id"] as! String
        let input = try object(Data(contentsOf: URL(fileURLWithPath: m["input"] as! String)))
        let far = try XCTUnwrap((input["outline"] as! [[String: String]]).first { $0["title"]!.contains("Far section") }?["id"])
        let second = try XCTUnwrap((input["document_blocks"] as! [[String: String]]).first { $0["text"] == "Старый факт [S2].\n\n" }?["id"])
        let body = try JSONSerialization.data(withJSONObject: [
            "summary": "s",
            "edits": [
                ["operation": "insert_under_heading", "section": far, "text": "Новый план [S1].", "sources": ["S1"]],
                ["operation": "replace_text", "block": second, "match": "Старый факт", "text": "Новый план [S2].", "sources": ["S2"]]
            ],
            "done_no_additions": [], "unfinished": [], "not_a_note": [], "questions": []
        ])
        let first = try object(await SecretaryPacketFiles.apply(runID: id, response: body, dryRun: true, core: core, marks: marks))
        XCTAssertEqual((first["rejected_edits"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(first["sections_supplied"] as? [String], [far])
        XCTAssertEqual(first["read_sections_needed"] as? [String], [])
        XCTAssertTrue((first["supplied_blocks"] as! [[String: String]]).contains { $0["text"]!.contains("Unique distant") })
        let boundary = try XCTUnwrap(first["pass_boundary"] as? [String: Any])
        XCTAssertTrue(boundary["before"] is NSNull); XCTAssertTrue(boundary["after"] is NSNull)
        // The same answer now reaches the section: nothing is refused and nothing more is handed over.
        let again = try object(await SecretaryPacketFiles.apply(runID: id, response: body, dryRun: true, core: core, marks: marks))
        XCTAssertEqual((again["rejected_edits"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(again["sections_supplied"] as? [String], [])
        XCTAssertTrue(try marks.marks().isEmpty)
        XCTAssertEqual(try String(contentsOf: document, encoding: .utf8), original + padding + "## Far section\n\nUnique distant evidence.\n\n")
    }

    func testRefreshReadsOneNoteAndWritesOnlyItsSource() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        // An unrelated malformed sidecar must not be parsed during refresh.
        try "not json".write(to: root.appendingPathComponent("library/Recordings/unrelated.meta.json"), atomically: true, encoding: .utf8)
        try "Refreshed typed text".write(to: files[0], atomically: true, encoding: .utf8)
        let before = try SecretaryPacketFiles.load(id, marks: marks).receipts
        let result = try read(id, "source", "S1", refresh: true)
        XCTAssertTrue((result["text"] as! String).contains("Refreshed typed text"))
        XCTAssertEqual((result["work_counts"] as! [String: Int])["export_files_written"], 3)
        let state = try SecretaryPacketFiles.load(id, marks: marks), packet = try state.packet()
        let one = try XCTUnwrap(packet.selected.firstIndex(of: "S1"))
        XCTAssertNotEqual(packet.receipts[one].text, before[one].text)
        XCTAssertEqual(packet.receipts[1 - one].text, before[1 - one].text)
        XCTAssertTrue(try XCTUnwrap(packet.fullSourcesByID["S1"]).contains("Refreshed typed text"))
        XCTAssertThrowsError(try read(id, "source", "S999", refresh: true)) { XCTAssertTrue($0.localizedDescription.contains("Only an admitted source")) }
        try FileManager.default.removeItem(at: files[0])
        XCTAssertThrowsError(try read(id, "source", "S1", refresh: true)) { XCTAssertTrue($0.localizedDescription.contains("source is missing")) }
        XCTAssertEqual(try SecretaryPacketFiles.load(id, marks: marks).input, state.input, "a refused read changes nothing")
    }

    /// What the session has already is read without the Rust library.
    func testAPageOfTheSessionNeedsNoCore() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        func page(_ operation: String, _ query: String, refresh: Bool = false) throws -> Data {
            try SecretaryPacketFiles.read(runID: id, operation: operation, query: query, refresh: refresh,
                                          core: { () throws -> RustCore in throw SecretaryCore.Failure.missing }(), marks: marks)
        }
        XCTAssertNoThrow(try page("part", "manifest"))
        XCTAssertNoThrow(try page("source", "S1"))
        XCTAssertThrowsError(try page("source", "S1", refresh: true))
        XCTAssertThrowsError(try page("section", "Маяк"))
    }

    func testRefreshRefusesALinkOutOfTheLibrary() async throws {
        let m = try await prepare(), id = m["run_id"] as! String
        let outside = root.appendingPathComponent("outside.txt")
        try "Must not be read".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: files[0])
        try FileManager.default.createSymbolicLink(at: files[0], withDestinationURL: outside)
        XCTAssertThrowsError(try read(id, "source", "S1", refresh: true)) { XCTAssertTrue($0.localizedDescription.contains("outside its owned library")) }
    }

    /// A note outside the packet joins the session whole, with its receipt, and an answer may then use it.
    func testAReadAdmitsANoteOutsideThePacketWithinTheBudget() async throws {
        let m = try object(await SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"),
            sourceKB: 64, core: core, marks: marks, maxSources: 1)), id = m["run_id"] as! String
        let first = try XCTUnwrap((m["source_ids"] as? [String])?.first), other = first == "S1" ? "S2" : "S1"
        let file = files[other == "S1" ? 0 : 1], short = try String(contentsOf: file, encoding: .utf8)
        try String(repeating: "Длинный текст. ", count: 4_000).write(to: file, atomically: true, encoding: .utf8)
        let refused = try XCTUnwrap((read(id, "source", other)["read_results"] as? [[String: Any]])?.first)
        XCTAssertEqual(refused["status"] as? String, "source_budget_exceeded")
        XCTAssertGreaterThan(try XCTUnwrap(refused["required_bytes"] as? Int), 64_000)
        XCTAssertEqual(try SecretaryPacketFiles.load(id, marks: marks).packet().selected, [first])
        try short.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue((try read(id, "source", other)["text"] as! String).contains("«Ёж 🦔»"))
        let packet = try SecretaryPacketFiles.load(id, marks: marks).packet()
        XCTAssertEqual(packet.selected, [first, other])
        XCTAssertEqual(packet.receipts.map { URL(fileURLWithPath: $0.file).lastPathComponent }.last, file.lastPathComponent)
        XCTAssertEqual(packet.payload["selected_count"] as? Int, 2)
        XCTAssertTrue(try marks.marks().isEmpty)
    }

    func testFlaggedSourceIsExplicitlyBlockedWithoutStoppingIndependentPacket() async throws {
        var value = try object(Data(contentsOf: registry))
        var rows = value["sources"] as! [[String: Any]]
        rows[0]["wimm_unindexed"] = "Original media missing; attachment is not the original"
        value["sources"] = rows
        let original = try JSONSerialization.data(withJSONObject: value)
        try original.write(to: registry)
        let manifest = try await prepare()
        XCTAssertEqual(manifest["source_ids"] as? [String], ["S2"])
        XCTAssertEqual((manifest["blocked_sources"] as! [[String: String]]).map { $0["source"]! }, ["S1"])
        XCTAssertEqual(try Data(contentsOf: registry), original)
        XCTAssertTrue(try marks.marks().isEmpty)
        let input = try object(Data(contentsOf: URL(fileURLWithPath: manifest["input"] as! String)))
        XCTAssertEqual(input["remaining"] as? Int, 1)
        XCTAssertNil(input["blocked_sources"], "the model input never lists unadmitted sources")
        rows[1]["removed_from_wimm"] = true; value["sources"] = rows
        try JSONSerialization.data(withJSONObject: value).write(to: registry)
        do { _ = try await prepare(); XCTFail("all-blocked queue reported as an empty queue") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Nothing acknowledged")) }
        XCTAssertTrue(try marks.marks().isEmpty)
    }
}
