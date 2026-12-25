import WimmDomain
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

    /// Studio reads the matter a task belongs to from what the user typed.
    func testANumberIsReadWithAndWithoutItsLetter() {
        XCTAssertEqual(["D12", "d12", " 7 ", "0"].map(SecretaryOpenItems.number), [12, 12, 7, 0])
        XCTAssertEqual(["", "D", "D1a", "-1", "DD1", "٣"].map(SecretaryOpenItems.number), [Int?](repeating: nil, count: 6))
    }

    func testMarkersPlaceholdersAndStripping() {
        XCTAssertEqual(SecretaryOpenItems.numbers(in: document), [2, 1])
        XCTAssertEqual(SecretaryOpenItems.numbers(in: "Два дела сразу [S1] **[D7]** **[D9]** и снова **[D7]**"), [7, 9])
        XCTAssertEqual(SecretaryOpenItems.numbers(in: "Ссылка [D5] без звёздочек и [S12]"), [])
        XCTAssertEqual(SecretaryOpenItems.stripping("Ответа нет [S41] **[D12]** **[Q58]**"), "Ответа нет [S41] **[Q58]**")
        XCTAssertEqual(SecretaryOpenItems.stripping("Новое дело [S2] **[D]**\n\nДальше"), "Новое дело [S2]\n\nДальше")
    }

    func testJournalDoesNotTouchQuestions() {
        let closed = queue + "\n## Закрытые дела\n\n- D12 · 2026-11-26 · S57 · Ведомства › Машина\n"
        XCTAssertEqual(SecretaryReviewQueue.lastNumber(in: closed), 4, "a D12 line is not a question number")
        XCTAssertEqual(SecretaryReviewQueue.openQuestions(in: closed).map(\.number), [4])
        // A queue that lists the journal first still shows only its questions.
        let first = "## Закрытые дела\n\n- D2 · 2026-11-26 · S57 · Ведомства\n\n" + queue
        XCTAssertEqual(SecretaryReviewQueue.openQuestions(in: first).map(\.number), [4])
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

    func testCoreNumbersTheDocumentUnderTheRunLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("open-items-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["docs", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let core = try XCTUnwrap(RustCore(builtCoreFunctions(), base: root))
        let file = root.appendingPathComponent("docs/me.md"), queueFile = root.appendingPathComponent("secretary/review_queue.md")
        let text = document.replacingOccurrences(of: " **[D1]**", with: "") + "\nНовое [S60] **[D]**\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try queue.write(to: queueFile, atomically: true, encoding: .utf8)

        let lock = try SecretaryRunLock.acquire(in: root.appendingPathComponent("secretary/runs"), runID: "busy")
        XCTAssertThrowsError(try SecretaryOpenItems.number(document: file, core: core), "a running pass owns the document")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        let settled = try SecretaryOpenItems.number(document: file, previous: document, run: "busy", core: core)
        XCTAssertEqual(settled, .init(opened: [3], vanished: [1]))
        lock.release()
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("Новое [S60] **[D3]**"))
        XCTAssertTrue(try String(contentsOf: queueFile, encoding: .utf8).hasSuffix(" · без источника · Деньги\n"))
        XCTAssertEqual(try SecretaryOpenItems.number(document: file, core: core), .init(opened: [], vanished: []))
        XCTAssertThrowsError(try SecretaryOpenItems.number(document: root.appendingPathComponent("elsewhere.md"), core: core))
    }
}
