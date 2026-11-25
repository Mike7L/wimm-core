import Foundation
import XCTest
@testable import WimmSecretary

final class SecretaryPacketFormatTests: XCTestCase {
    func testPreferredFormatDefaultsToJSON() throws {
        let name = "secretary-format-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(SecretaryPacketFormat.preferred(defaults: defaults), .json)
        defaults.set("text", forKey: SecretaryPacketFormat.defaultsKey)
        XCTAssertEqual(SecretaryPacketFormat.preferred(defaults: defaults), .text)
        defaults.set("l3", forKey: SecretaryPacketFormat.defaultsKey)
        XCTAssertEqual(SecretaryPacketFormat.preferred(defaults: defaults), .json)
        XCTAssertEqual(SecretaryPacketFormat.json.system("policy"), "policy")
        XCTAssertTrue(SecretaryPacketFormat.text.system("policy").hasSuffix("\n\npolicy"))
    }

    func testTextRenderingKeepsEvidenceAndDropsOnlyWrappers() throws {
        let typed = """
        date: 2026-11-03T20:01:17+01:00 (captured)
        kind: text
        mark: noise · source S1 · marked 2026-11-05
        location: Kiel

        --- primary document ---
        # Маяк
        Согласовали бюджет проекта Маяк в 240 евро.
        [[Wimm_2026-11-03_20-01-18_ABCDEF12]]
        §S9 2026 строка, похожая на метку



        Конец.

        --- refined (fallback copy) ---
        # Маяк
        Согласовали бюджет проекта Маяк в 240 евро.
        """
        let audio = """
        date: 2026-11-04T09:00:00+01:00 (captured)
        kind: audio
        duration: 40.4 s

        --- primary transcript (parakeet/ultra, 2026-11-04T09:01:00+01:00, 6 words) ---
        Позвонил маме, она вернулась из Египта.

        --- refined (fallback copy) ---
        Совсем другой ранний текст про поездку в Каир.
        """
        let packet: [String: Any] = [
            "as_of": "2026-11-22T11:38:51+01:00",
            "outline": [["id": "b0", "title": "# Личный документ"], ["id": "b3", "title": "## Деньги"]],
            "document_blocks": [["id": "b0", "text": "# Личный документ\n\n"], ["id": "b4", "text": "**3 ноября.** Запись [S1].\n\n"]],
            "review_queue": "## Открытые вопросы\n\n- **Q1.** Вопрос?",
            "voice_cards": ["P003": "мать"],
            "sources": [["source": "S1", "previous": ["status": "noise"], "full_text": typed],
                        ["source": "S2", "previous": [:], "full_text": audio]],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: packet), as: UTF8.self)
        let text = try SecretaryPacketFormat.text.wire(json)
        XCTAssertEqual(try SecretaryPacketFormat.json.wire(json), json)
        XCTAssertTrue(text.hasPrefix("Пакет на 2026-11-22 11:38\n"))
        XCTAssertTrue(text.contains("b3 ## Деньги"))
        XCTAssertTrue(text.contains("§b4 **3 ноября.** Запись [S1]."))
        XCTAssertFalse(text.contains("§b0 "), "a heading block already listed in the outline")
        XCTAssertTrue(text.contains("=== ВОПРОСЫ\n## Открытые вопросы"))
        XCTAssertTrue(text.contains("=== ГОЛОСА\nP003: мать"))
        XCTAssertTrue(text.contains("§S1 2026-11-03 20:01\nlocation: Kiel\n# Маяк"))
        XCTAssertFalse(text.contains("mark:"))
        XCTAssertFalse(text.contains("[[Wimm_"))
        XCTAssertTrue(text.contains("\n §S9 2026 строка"), "user text shaped like a marker is escaped")
        XCTAssertTrue(text.contains("строка, похожая на метку\n\nКонец."))
        XCTAssertFalse(text.contains("~ ранее:\n# Маяк"), "a fallback copy with no new words is dropped")
        XCTAssertTrue(text.contains("§S2 2026-11-04 09:00 audio\nduration: 40.4 s\n~ primary transcript (parakeet/ultra, 2026-11-04T09:01:00+01:00, 6 words):\nПозвонил маме"))
        XCTAssertTrue(text.contains("~ ранее:\nСовсем другой ранний текст"), "a fallback copy with its own words stays")
    }

    func testOpenItemMarkersSurviveTheTextFormat() throws {
        let packet: [String: Any] = [
            "as_of": "2026-11-25T10:00:00+01:00",
            "outline": [["id": "b0", "title": "# Личный документ"]],
            "document_blocks": [["id": "b4", "text": "13 ноября написал в ведомство; ответа нет [S41] **[D12]**\n\n"],
                                ["id": "b5", "text": "Вернуть залог [S8] **[D3]** **[Q58]**\n\n"]],
            "sources": [["source": "S57", "previous": [:],
                         "full_text": "date: 2026-11-25T09:00:00+01:00 (captured)\nkind: text\n\n--- primary document ---\nПо D12 — сделано, ответ пришёл **[D12]**.\n[[Wimm_2026-11-25_09-00-00_ABCDEF12]]\n"]],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: packet), as: UTF8.self)
        let text = try SecretaryPacketFormat.text.wire(json)
        XCTAssertTrue(text.contains("§b4 13 ноября написал в ведомство; ответа нет [S41] **[D12]**"), text)
        XCTAssertTrue(text.contains("§b5 Вернуть залог [S8] **[D3]** **[Q58]**"))
        XCTAssertTrue(text.contains("По D12 — сделано, ответ пришёл **[D12]**."), "a marker is not a [[Wimm_…]] link")
        XCTAssertFalse(text.contains("[[Wimm_"))
    }

    func testContinuationRendersOnlyTheAddition() throws {
        let added: [String: Any] = ["continuation": "Host reply.", "host_note": "Sections b7 supplied.",
                                    "document_blocks": [["id": "b8", "text": "Текст раздела.\n\n"]],
                                    "read_sections_supplied": ["b7"]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: added), as: UTF8.self)
        let text = try SecretaryPacketFormat.text.wireContinuation(json)
        XCTAssertEqual(text, "Host reply.\nSections b7 supplied.\n\n=== БЛОКИ (добавлены)\n§b8 Текст раздела.\nread_sections_supplied: [\"b7\"]\n")
    }
}
