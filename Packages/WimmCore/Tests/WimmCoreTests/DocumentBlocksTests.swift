import Foundation
import XCTest
@testable import WimmSecretary

final class DocumentBlocksTests: XCTestCase {
    func testHeadingRequestIncludesBodyThroughSubheadings() {
        let text = "# Документ\n\n## Люди\n\nВводная.\n\n### Давид\n\nБлизкий родственник.\n\n### Иван\n\nКоллега.\n\n## Работа\n\nЧужая тема.\n\n"
        let blocks = DocumentBlocks.blocks(text)
        let selected = DocumentBlocks.contextSelection(blocks: blocks, requests: ["Люди — действующие содержательные абзацы о знакомых"],
            limit: 240).blocks
        XCTAssertTrue(selected.contains { $0.text.contains("Близкий родственник") })
        XCTAssertTrue(selected.contains { $0.text.contains("Коллега") })
    }

    func testAnchorHeadingAndShortTopicNamesRetrieveWholeSection() {
        let text = "# Документ\n\n<a id=\"wimm\"></a>\n## Wimm и личный помощник\n\nПервая часть.\n\n### Ранняя история\n\nВторая часть.\n\n## Другое\n\nЧужие сведения.\n\n"
        let blocks = DocumentBlocks.blocks(text)
        XCTAssertEqual(blocks.map(\.text).joined(), text)
        XCTAssertEqual(blocks.first { $0.text.contains("Первая часть") }?.section, "## Wimm и личный помощник")
        let result = DocumentBlocks.contextSelection(blocks: blocks, requests: ["Wimm: май–июль 2026"], limit: 1000)
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Вторая часть") })
        XCTAssertFalse(result.blocks.contains { $0.text.contains("Чужие сведения") })
    }

    func testEmbeddedReferencesAndShortNamesFindDocumentMentionsWithoutDefinitions() {
        let blocks = DocumentBlocks.blocks("# Документ\n\n## Рецепты\n\nРецепт пирога [S195] [S196].\n\n## Wimm\n\nСинхронизация приложения.\n\n[S195]: private/path\n[S196]: other/path\n\n")
        let result = DocumentBlocks.contextSelection(blocks: blocks,
            requests: ["Кулинария: S195 S196", "Wimm: синхронизация"], limit: 1000)
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Рецепт пирога") })
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Синхронизация приложения") })
        XCTAssertFalse(result.blocks.contains { $0.text.contains("private/path") })
    }

    func testContextSearchMatchesWordsByStem() {
        let blocks = DocumentBlocks.blocks("# Документ\n\n## Бумаги\n\nНапоминание налоговой о декларации за 2022 год.\n\n## Семейные праздники\n\nТорт и подарки.\n\n## Машина\n\nПродлил страховку.\n\n## Сад\n\nПоливка без страха.\n\n")
        let result = DocumentBlocks.contextSelection(blocks: blocks,
            requests: ["налоговая декларация", "семейный праздник", "страховка", "Израилем"], limit: 1000)
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Напоминание налоговой") })
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Торт и подарки") })
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Продлил страховку") })
        XCTAssertFalse(result.blocks.contains { $0.text.contains("Поливка") })
        XCTAssertEqual(result.reports.map(\.status), ["matched", "matched", "matched", "not_found"])
        XCTAssertEqual(result.reports[0].unmatchedTerms, [])
        XCTAssertEqual(result.reports[3].unmatchedTerms, ["израилем"])
        XCTAssertEqual(DocumentBlocks.queryStem("израилем"), "израил")
        XCTAssertEqual(DocumentBlocks.queryStem("долг"), "долг")
    }

    func testExpansionSharesBudgetAndNeverAdmitsBareHeadingWhenBodyDoesNotFit() {
        let text = "## Wimm\n\n" + String(repeating: "Большая тема. ", count: 50) + "\n\n## Кулинарные материалы\n\nРецепт пирога.\n\n"
        let result = DocumentBlocks.contextSelection(blocks: DocumentBlocks.blocks(text),
            requests: ["Wimm: история; Кулинарные материалы"], limit: 120)
        XCTAssertTrue(result.blocks.contains { $0.text.contains("Рецепт пирога") })
        XCTAssertFalse(result.blocks.contains { $0.text.contains("## Wimm") })
        XCTAssertEqual(result.reports[0].status, "partial")
        XCTAssertFalse(result.reports[0].omittedForBudget.isEmpty)
        XCTAssertLessThanOrEqual(result.blocks.reduce(0) { $0 + $1.text.utf8.count }, 120)
    }

    func testAContextSearchReportsWhatIsNotFound() {
        let blocks = DocumentBlocks.blocks("## Маяк\n\nИзвестный факт.\n\n")
        let result = DocumentBlocks.contextSelection(blocks: blocks, requests: ["Маяк", "НесуществующийГород"], limit: 0)
        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.reports.map(\.status), ["partial", "not_found"])
        XCTAssertEqual(result.reports[0].omittedForBudget.count, 2)
    }

    func testALargeDocumentIsSplitWithoutLoss() throws {
        let text = "# Test\n\n" + (0..<300).map { "## Section \($0)\n\n" + String(repeating: "old background ", count: 100) + "\n\n" }.joined()
        let blocks = DocumentBlocks.blocks(text)
        XCTAssertEqual(blocks.map(\.text).joined(), text)
    }

    // MARK: - The fast paths of the search give exactly what the plain definitions give

    private func reference(_ text: String) -> Set<String> {
        let stop: Set<String> = ["только", "потом", "который", "которые", "потому", "сейчас", "запись", "заметка", "transcript", "source", "document", "refined", "current", "fallback"]
        return Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 && !stop.contains($0) })
    }

    func testTermsMatchCharacterDefinitionOnMixedText() {
        let samples = [
            "Маяк, ЛОДКА и сад — план «на завтра»… №12 ²³ café NAÏVE Straße 2026-11-15\r\nСтрока\n",
            "Ёжик ёжик ЁЖИК; транскрипция source document потому который",
            "[S12]: ../recordings/Wimm_2026-10-30_12-00-05.meta.json\n[S13]: x",
            "Эмодзи 🦔 ежа и й (и\u{0306}) с диакритикой, 한국어 текст", // not simple: reference path
            "e\u{301}cole école ÉCOLE", "İstanbul ΣΟΦΙΑ σοφια", "", "   ", "abcd", "abc",
        ]
        for text in samples { XCTAssertEqual(DocumentBlocks.terms(text), reference(text), text) }
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("абвгдеёжзийклмнопрстуфхцчшщъыьэюяАБВЁЖЯabcxyzXYZ0123456789 .,;:—-–«»\"'()[]\n\r\t№…ßàéÏ²")
        for _ in 0..<500 {
            let text = String((0..<Int.random(in: 0...120, using: &generator)).map { _ in alphabet.randomElement(using: &generator)! })
            XCTAssertEqual(DocumentBlocks.terms(text), reference(text), text)
        }
    }

    /// The byte path must answer exactly as the two string checks it replaces, and
    /// step aside for anything that is not one scalar per character.
    func testPlainByteSearchAgreesWithStringSearch() {
        let pieces = ["а", "Б", "ё", "Ё", "й", "e", "E", "é", "É", "ß", "SS", "ss", "µ", "μ", " ", "\n", "\r\n", "\r",
                      "e\u{301}", "и\u{306}", "—", "№", "x", "Ж", "ж", ".", "İ", "i", "ґ"]
        var generator = SystemRandomNumberGenerator()
        func random(_ length: ClosedRange<Int>) -> String {
            (0..<Int.random(in: length, using: &generator)).map { _ in pieces.randomElement(using: &generator)! }.joined()
        }
        var fast = 0
        for _ in 0..<20_000 {
            let text = random(0...12), query = random(1...3)
            guard DocumentBlocks.isPlain(text), let bytes = DocumentBlocks.plainNeedle(query) else { continue }
            fast += 1
            let found = DocumentBlocks.containsBytes(text.lowercased(), bytes)
            XCTAssertEqual(found, text.range(of: query, options: .caseInsensitive) != nil, "\(text.debugDescription) / \(query.debugDescription)")
            XCTAssertEqual(found, text.lowercased().contains(query.lowercased()), "\(text.debugDescription) / \(query.debugDescription)")
        }
        XCTAssertGreaterThan(fast, 500)
        XCTAssertNil(DocumentBlocks.plainNeedle(""))
        XCTAssertFalse(DocumentBlocks.isPlain("stra\u{DF}e"))
        XCTAssertFalse(DocumentBlocks.isPlain("a\r\nb"))
    }
}
