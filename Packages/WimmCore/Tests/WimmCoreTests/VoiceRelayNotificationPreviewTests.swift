import WimmInfrastructure
import XCTest

final class VoiceRelayNotificationPreviewTests: XCTestCase {
    func testIncludesReadableRequestAndTheReturnedExcerpts() {
        let preview = VoiceRelayNotificationPreview.make(
            action: "Поиск заметок", request: "переходник\n USB-C",
            outcome: "заметок: 3", snippets: ["Нужен HDMI.", "Есть в магазине.", "Третий фрагмент."]
        )
        XCTAssertEqual(preview, "Поиск заметок: переходник USB-C\nОтвет: заметок: 3 · Нужен HDMI. · Есть в магазине.")
    }

    func testEmptyResultIsExplicit() {
        XCTAssertEqual(
            VoiceRelayNotificationPreview.make(
                action: "Поиск заметок", request: "нет совпадений", outcome: "ничего не найдено"
            ),
            "Поиск заметок: нет совпадений\nОтвет: ничего не найдено"
        )
    }

    func testLongUnicodePreviewAndControlCharactersAreBounded() {
        let preview = VoiceRelayNotificationPreview.make(
            action: "Поиск заметок", request: "\u{202E}исходный\nзапрос",
            outcome: "заметок: 1", snippets: [String(repeating: "👩‍🔬", count: 1000)]
        )
        XCTAssertTrue(preview.hasPrefix("Поиск заметок: исходный запрос\nОтвет: заметок: 1 · 👩‍🔬"))
        XCTAssertTrue(preview.hasSuffix("…"))
        XCTAssertLessThan(preview.utf8.count, 550)
    }

    func testExtractsOnlyReadableDocumentFields() {
        let section = #"{"version":"do not display","sections":[{"query":"ignored","read":{"blocks":[{"text":"Первый"},{"text":"Второй"},{"text":"Третий"}]}}]}"#
        let outline = ###"{"headings":[{"title":"## Семья"}]}"###
        let find = #"{"blocks":[{"section":"Семья","text":"Абзац"}]}"#
        let open = #"{"items":[{"id":"internal","text":"[D12] Купить переходник"}]}"#
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets(section), ["Первый", "Второй"])
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets(outline), ["## Семья"])
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets(find), ["Абзац"])
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets(open), ["[D12] Купить переходник"])
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets(#"{"unexpected":"secret"}"#), [])
        XCTAssertEqual(VoiceRelayNotificationPreview.documentSnippets("not JSON"), [])
    }
}
