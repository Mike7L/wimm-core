import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// Open matters as `**[D12]**` markers (docs/Open_Items_Markers_Plan_2026-11-25.md). Invented text only.
final class SecretaryOpenItemsTests: XCTestCase {
    private let document = """
    # Документ

    ## Ведомства

    ### Машина

    13 ноября написал в ведомство; ответа нет [S41] **[D2]**

    Старая запись без дел [S3].

    ## Деньги

    Вернуть залог за склад [S8] **[D1]**

    [S3]: ../recordings/a.meta.json

    """
    private let queue = "## Открытые вопросы\n\n- Q4. Куда записать склад? [S8]\n"

    func testMarkersPlaceholdersAndStripping() {
        XCTAssertEqual(SecretaryOpenItems.numbers(in: document), [2, 1])
        XCTAssertEqual(SecretaryOpenItems.numbers(in: "Два дела сразу [S1] **[D7]** **[D9]** и снова **[D7]**"), [7, 9])
        XCTAssertEqual(SecretaryOpenItems.numbers(in: "Ссылка [D5] без звёздочек и [S12]"), [])
        XCTAssertEqual(SecretaryOpenItems.placeholders(in: "Одно **[D]**, другое **[D]**"), 2)
        XCTAssertEqual(SecretaryOpenItems.placeholders(in: "Пометка **[D3]** не заготовка"), 0)
        XCTAssertEqual(SecretaryOpenItems.stripping("Ответа нет [S41] **[D12]** **[Q58]**"), "Ответа нет [S41] **[Q58]**")
        XCTAssertEqual(SecretaryOpenItems.stripping("Новое дело [S2] **[D]**\n\nДальше"), "Новое дело [S2]\n\nДальше")
        XCTAssertEqual(SecretaryOpenItems.number("D12"), 12)
        XCTAssertEqual(SecretaryOpenItems.number("12"), 12)
        XCTAssertNil(SecretaryOpenItems.number("Q12"))
        XCTAssertNil(SecretaryOpenItems.number("D"))
    }

    func testNumbersANoteNames() {
        XCTAssertEqual(SecretaryOpenItems.named(in: "По D12 — сделано. И Д7 тоже, а по дэ 3 ещё нет."), [12, 7, 3])
        XCTAssertEqual(SecretaryOpenItems.named(in: "По делу 19 позвонили, код ABCD12, [S12]"), [])
    }

    func testTwoPlaceholdersGetTheNextNumbersTopDown() {
        let text = document.replacingOccurrences(of: "Старая запись без дел [S3].", with: "Записаться в сервис [S3] **[D]**")
            + "\nЕщё одно [S9] **[D]**\n"
        let settled = SecretaryOpenItems.settle(document: text, queue: queue, date: "2026-11-26")
        XCTAssertEqual(settled.opened, [3, 4])
        XCTAssertTrue(settled.document.contains("Записаться в сервис [S3] **[D3]**"))
        XCTAssertTrue(settled.document.contains("Ещё одно [S9] **[D4]**"))
        XCTAssertEqual(settled.queue, queue, "nothing closed: the queue file is untouched")
        XCTAssertEqual(settled.closed, []); XCTAssertEqual(settled.vanished, [])
    }

    func testPlaceholderAndMarkerInOneParagraph() {
        let text = "## Дом\n\nПочинить кран [S1] **[D5]** и купить смеситель [S2] **[D]**\n"
        let journal = "## Закрытые дела\n\n- D4 · 2026-11-01 · S1 · Дом\n- D3 · 2026-11-01 · S1 · Дом\n- D2 · 2026-11-01 · S1 · Дом\n- D1 · 2026-11-01 · S1 · Дом\n"
        let settled = SecretaryOpenItems.settle(document: text, queue: journal, date: "2026-11-26")
        XCTAssertEqual(settled.opened, [6])
        XCTAssertTrue(settled.document.contains("[S1] **[D5]** и купить смеситель [S2] **[D6]**"))
        XCTAssertEqual(SecretaryOpenItems.items(in: settled.document).map(\.number), [5, 6])
    }

    func testClosingRemovesTheMarkerAndWritesTheJournalOnTop() {
        let settled = SecretaryOpenItems.settle(document: document, queue: queue,
            closing: [.init(number: 2, source: "S57"), .init(number: 2, source: "S58"), .init(number: 40, source: "S57")], date: "2026-11-26")
        XCTAssertEqual(settled.closed, [2], "a number without a marker is not closed; a repeat is ignored")
        XCTAssertTrue(settled.document.contains("ответа нет [S41]\n"))
        XCTAssertFalse(settled.document.contains("[D2]"))
        XCTAssertTrue(settled.document.contains("**[D1]**"))
        XCTAssertEqual(settled.queue, queue + "\n## Закрытые дела\n\n- D2 · 2026-11-26 · S57 · Ведомства › Машина\n")
        // The next closing goes above it; the questions' section stays as it was.
        let again = SecretaryOpenItems.settle(document: settled.document, queue: settled.queue,
                                              closing: [.init(number: 1, source: nil)], date: "2026-11-27")
        XCTAssertTrue(again.queue.hasSuffix("## Закрытые дела\n\n- D1 · 2026-11-27 · без источника · Деньги\n- D2 · 2026-11-26 · S57 · Ведомства › Машина\n"))
        XCTAssertTrue(again.queue.hasPrefix(queue))
        XCTAssertEqual(SecretaryOpenItems.closedNumbers(in: again.queue), [1, 2])
        XCTAssertEqual(SecretaryOpenItems.lastNumber(document: again.document, queue: again.queue), 2)
        // A closed number is never given again.
        let next = SecretaryOpenItems.settle(document: again.document + "\nНовое [S60] **[D]**\n", queue: again.queue, date: "2026-11-28")
        XCTAssertEqual(next.opened, [3])
    }

    func testErasedMarkerIsJournaledWithoutASource() {
        let erased = document.replacingOccurrences(of: " **[D1]**", with: "")
        let settled = SecretaryOpenItems.settle(document: erased, queue: queue, date: "2026-11-26")
        XCTAssertEqual(settled.vanished, [1])
        XCTAssertEqual(settled.document, erased)
        XCTAssertTrue(settled.queue.hasSuffix("## Закрытые дела\n\n- D1 · 2026-11-26 · без источника · —\n"))
        // With the text before the edit the host knows where the marker stood, and that the
        // highest number was in use even when it is the one erased.
        let top = document.replacingOccurrences(of: " **[D2]**", with: "") + "\nНовое [S60] **[D]**\n"
        XCTAssertEqual(SecretaryOpenItems.settle(document: top, queue: queue, date: "2026-11-26").opened, [2],
                       "without the earlier text an erased top number is not known to have existed")
        let known = SecretaryOpenItems.settle(document: top, queue: queue, date: "2026-11-26", previous: document)
        XCTAssertEqual(known.vanished, [2]); XCTAssertEqual(known.opened, [3])
        XCTAssertTrue(known.queue.contains("- D2 · 2026-11-26 · без источника · Ведомства › Машина"))
    }

    func testEmptyQueueMissingSectionAndRepeatedSettle() {
        let empty = SecretaryOpenItems.settle(document: document, queue: "", closing: [.init(number: 1, source: "S9")], date: "2026-11-26")
        XCTAssertEqual(empty.queue, "## Закрытые дела\n\n- D1 · 2026-11-26 · S9 · Деньги\n")
        let bare = SecretaryOpenItems.settle(document: document, queue: "## Открытые вопросы\n\nНет.\n\n## Закрытые дела\n",
                                             closing: [.init(number: 1, source: "S9")], date: "2026-11-26")
        XCTAssertEqual(bare.queue, "## Открытые вопросы\n\nНет.\n\n## Закрытые дела\n\n- D1 · 2026-11-26 · S9 · Деньги\n")
        // A section in the middle of the file keeps the one after it apart.
        let middle = SecretaryOpenItems.settle(document: document, queue: "## Закрытые дела\n\n## Открытые вопросы\n\nНет.\n",
                                               closing: [.init(number: 1, source: "S9")], date: "2026-11-26")
        XCTAssertEqual(middle.queue, "## Закрытые дела\n\n- D1 · 2026-11-26 · S9 · Деньги\n\n## Открытые вопросы\n\nНет.\n")
        for settled in [empty, bare, middle] {
            let again = SecretaryOpenItems.settle(document: settled.document, queue: settled.queue, date: "2026-11-30")
            XCTAssertEqual(again.document, settled.document); XCTAssertEqual(again.queue, settled.queue)
            XCTAssertEqual(again.opened + again.closed + again.vanished, [])
        }
        let untouched = SecretaryOpenItems.settle(document: "## Дом\n\nБез дел [S1].\n", queue: queue, date: "2026-11-26")
        XCTAssertEqual(untouched.document, "## Дом\n\nБез дел [S1].\n"); XCTAssertEqual(untouched.queue, queue)
    }

    func testJournalDoesNotTouchQuestions() {
        let closed = SecretaryOpenItems.settle(document: document, queue: queue, closing: [.init(number: 2, source: "S57")], date: "2026-11-26").queue
        XCTAssertEqual(SecretaryReviewQueue.lastNumber(in: closed), 4, "a D12 line is not a question number")
        XCTAssertEqual(SecretaryReviewQueue.openQuestions(in: closed).map(\.number), [4])
        XCTAssertEqual(SecretaryPacket.openQuestions(closed), "## Открытые вопросы\n\n- Q4. Куда записать склад? [S8]\n\n")
        // A queue that lists the journal first still shows only its questions.
        let first = "## Закрытые дела\n\n- D2 · 2026-11-26 · S57 · Ведомства\n\n" + queue
        XCTAssertEqual(SecretaryReviewQueue.openQuestions(in: first).map(\.number), [4])
        XCTAssertEqual(SecretaryPacket.openQuestions(first), queue)
    }

    func testItemsCarryBlockPathTextAndSources() {
        let items = SecretaryOpenItems.items(in: document)
        XCTAssertEqual(items.map(\.number), [2, 1])
        XCTAssertEqual(items[0].path, "# Документ › ## Ведомства › ### Машина")
        XCTAssertEqual(items[0].text, "13 ноября написал в ведомство; ответа нет [S41] **[D2]**")
        XCTAssertEqual(items[0].sources, ["S41"])
        XCTAssertEqual(items[1].path, "# Документ › ## Деньги")
        let blocks = SecretaryDocumentReader.blocks(document: document, ids: items.map(\.id))
        XCTAssertEqual(blocks.map(\.path), items.map(\.path), "the same path the document reader gives")
        XCTAssertEqual(SecretaryOpenItems.items(in: "## Дом\n\nБез дел [S1] **[D]**\n"), [])
    }

    func testWorkspaceSettleWritesOnlyChangedFilesUnderTheRunLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("open-items-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["docs", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let file = root.appendingPathComponent("docs/me.md"), queueFile = root.appendingPathComponent("secretary/review_queue.md")
        let text = document.replacingOccurrences(of: " **[D1]**", with: "") + "\nНовое [S60] **[D]**\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try queue.write(to: queueFile, atomically: true, encoding: .utf8)

        let lock = try SecretaryRunLock.acquire(in: root.appendingPathComponent("secretary/runs"), runID: "busy")
        XCTAssertThrowsError(try SecretaryOpenItems.settleLocked(document: file), "a running pass owns the document")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        lock.release()

        let settled = try SecretaryOpenItems.settleLocked(document: file)
        XCTAssertEqual(settled.opened, [3]); XCTAssertEqual(settled.vanished, [1])
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("Новое [S60] **[D3]**"))
        XCTAssertTrue(try String(contentsOf: queueFile, encoding: .utf8).contains("- D1 · "))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("docs/.backups").path).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("secretary/runs/.lock").path))

        let stamp = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        let again = try SecretaryOpenItems.settleLocked(document: file)
        XCTAssertEqual(again.opened + again.closed + again.vanished, [])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, stamp)
        XCTAssertThrowsError(try SecretaryOpenItems.settleLocked(document: root.appendingPathComponent("elsewhere.md")))
    }

    func testQueueWithABrokenByteStopsSettlingBeforeAnyWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("open-items-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["docs", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let file = root.appendingPathComponent("docs/me.md"), queueFile = root.appendingPathComponent("secretary/review_queue.md")
        let text = document.replacingOccurrences(of: " **[D1]**", with: "") + "\nНовое [S60] **[D]**\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let broken = Data(queue.utf8) + Data([0xFF, 0x0A])
        try broken.write(to: queueFile)

        XCTAssertThrowsError(try SecretaryOpenItems.settleLocked(document: file))
        XCTAssertEqual(try Data(contentsOf: queueFile), broken)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)

        try FileManager.default.removeItem(at: queueFile)
        XCTAssertEqual(try SecretaryOpenItems.settleLocked(document: file).vanished, [1], "a missing queue is an empty one")
    }
}
