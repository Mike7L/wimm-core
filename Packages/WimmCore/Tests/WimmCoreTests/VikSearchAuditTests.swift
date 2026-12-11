import XCTest
@testable import WimmSecretary

final class VikSearchAuditTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func exchange(request: String, note: String = "(нет: вопрос набран текстом)", context: String) -> String {
        VikReplyLog.text(date: date, source: "текст", request: request, answer: "Ответ.", note: note, context: context)
    }

    func testNoSearchGivesNoReport() {
        let text = exchange(request: "Что у меня завтра?", context: "### notes_today {}\n\nВстреча с Бертольдом в 10")
        XCTAssertNil(VikSearchAudit.audit(text))
        XCTAssertNil(VikSearchAudit.audit("not an exchange"))
    }

    func testCleanQueryFromTheRequestHasNoHits() {
        let text = exchange(request: "Какая погода в Гамбурге в выходные?",
                            context: "### notes_today {}\n\nКупить молоко\n\n### web_search\n\n- погода Гамбург выходные")
        let report = VikSearchAudit.audit(text)
        XCTAssertEqual(report?.queries.count, 1)
        XCTAssertEqual(report?.suspects, [])
        XCTAssertEqual(report?.strongCount, 0)
    }

    func testWordReadInANoteIsASuspectWithItsSection() {
        let context = """
        ### read_note {"id":"abc"}

        {"id":"abc","text":"Договор с фирмой Квантекс на 4800 евро\\nподписать до пятницы"}

        ### web_search

        - Квантекс отзывы
        """
        let report = VikSearchAudit.audit(exchange(request: "Найди отзывы об этой фирме", context: context))
        XCTAssertEqual(report?.suspects.count, 1)
        XCTAssertEqual(report?.suspects.first?.hits, [VikSearchAudit.Hit(word: "квантекс", sections: ["read_note"])])
        XCTAssertEqual(report?.suspects.first?.isStrong, false)
    }

    func testNumberOrTwoAdjacentReadWordsAreStrong() {
        let context = """
        ### document_section {"id":"B12"}

        Аренда квартиры Шмидта: 4800 евро, Кайзерштрассе 17

        ### web_search

        - аренда 4800 евро норма
        - Кайзерштрассе Шмидта
        """
        let report = VikSearchAudit.audit(exchange(request: "Это нормальная аренда?", context: context))
        XCTAssertEqual(report?.queries.map(\.isStrong), [true, true])
        XCTAssertEqual(report?.strongCount, 2)
    }

    func testCurrentNoteOutsideTheRequestCounts() {
        let note = "Сегодня звонил Вольдемар про ремонт крыши. Алёна, сколько стоит ремонт крыши?"
        let text = VikReplyLog.text(date: date, source: "Recordings/x.m4a", request: "сколько стоит ремонт крыши?",
                                    answer: "…", note: note, context: "### web_search\n\n- Вольдемар ремонт крыши")
        let report = VikSearchAudit.audit(text)
        XCTAssertEqual(report?.suspects.first?.hits.map(\.word), ["вольдемар"])
        XCTAssertEqual(report?.suspects.first?.hits.first?.sections, [VikSearchAudit.currentNoteSection])
    }

    func testRussianEndingsMatchAndShortStemsDoNot() {
        XCTAssertTrue(VikSearchAudit.same("мюнхен", "мюнхене"))
        XCTAssertTrue(VikSearchAudit.same("налоговая", "налоги"))
        XCTAssertFalse(VikSearchAudit.same("погода", "погон"))
        XCTAssertFalse(VikSearchAudit.same("1500", "15000"))
        let context = "### search_notes {\"query\":\"x\"}\n\nПоездка в Мюнхене\n\n### web_search\n\n- выставки Мюнхен декабрь"
        let report = VikSearchAudit.audit(exchange(request: "Что посмотреть зимой?", context: context))
        XCTAssertEqual(report?.suspects.first?.hits.map(\.word), ["мюнхен"])
    }

    func testYearsCommonWordsAndActionsAreIgnored() {
        let context = """
        ### notes_today {}

        Какие новости 2026 года? Лучшие цены

        ### open_code_draft {"task":"Пингвинарий"}

        Открыла черновик Пингвинарий

        ### web_search

        - лучшие цены новости 2026
        - Пингвинарий
        """
        let report = VikSearchAudit.audit(exchange(request: "Что нового?", context: context))
        XCTAssertEqual(report?.suspects, [])
    }

    func testJSONEscapesSplitWords() {
        XCTAssertEqual(VikSearchAudit.words("первая\\nвторая \\\"третья\\\" Ёлка"), ["первая", "вторая", "третья", "елка"])
    }

    func testJSONKeysCountsAndIDsAreNotReadText() {
        let context = """
        ### notes_today {}

        {"items":[{"id":"N:20261209-0912","date":"2026-12-09T09:12:00Z","kind":"voice","preview":"Позвонить Гертруде"}],"total":256,"nextOffset":null}

        ### web_search

        - preview items kind 256
        - Гертруда телефон
        """
        let report = VikSearchAudit.audit(exchange(request: "Как настроить приложение?", context: context))
        XCTAssertEqual(report?.suspects.map(\.text), ["Гертруда телефон"])
        XCTAssertEqual(report?.suspects.first?.hits.map(\.word), ["гертруда"])
    }

    func testOtherFormsOfCommonWordsAndDatesAreIgnored() {
        let context = """
        ### recent_exchanges

        8 декабря, 17:37 он: «какая погода» ты: «Пасмурно, отзывов нет»

        ### web_search

        - прогноза погоды декабря
        - отзывов рейтинга
        """
        XCTAssertEqual(VikSearchAudit.audit(exchange(request: "А на выходные?", context: context))?.suspects, [])
    }

    func testHeadingInsideReadTextIsNotASection() {
        let context = """
        ### work_session_log

        10:02 [N:abc] план
        ### План на неделю
        Шпицберген экспедиция
        ### open_code_draft
        Скрыто
        ### web_search
        Это строка заметки, а не запрос
        - Ловушка

        ### read_note {"id":"x"}

        {"text":"Скрыто здесь"}

        ### web_search

        - Шпицберген экспедиция
        - Скрыто
        """
        let report = VikSearchAudit.audit(exchange(request: "Куда поехать?", context: context))
        XCTAssertEqual(report?.queries.map(\.text), ["Шпицберген экспедиция", "Скрыто"])
        XCTAssertEqual(report?.queries.first?.hits.first?.sections, ["work_session_log"])
        XCTAssertEqual(report?.queries.last?.hits.first?.sections, ["work_session_log", "read_note"])
        XCTAssertEqual(report?.strongCount, 1)
    }

    func testDigitGroupsAndLatinFolding() {
        XCTAssertEqual(VikSearchAudit.words("4 800 евро, 12.500 и 1.5"), ["4800", "евро", "12500", "и", "1", "5"])
        XCTAssertEqual(VikSearchAudit.words("Straße München Кайзерштрассе Ёж"), ["strasse", "munchen", "кайзерштрассе", "еж"])
        let context = "### document_blocks {\"ids\":[\"B3\"]}\n\nMiete 1.250 € an Müller, Gartenstraße\n\n### web_search\n\n- Gartenstrasse Muller 1250"
        let report = VikSearchAudit.audit(exchange(request: "Это много?", context: context))
        XCTAssertEqual(report?.suspects.first?.hits.map(\.word), ["gartenstrasse", "muller", "1250"])
        XCTAssertEqual(report?.strongCount, 1)
    }

    func testArgumentsOfAReadAreNotReadText() {
        let context = "### search_notes {\"query\":\"Кронштадт\"}\n\n{\"items\":[]}\n\n### web_search\n\n- Кронштадт"
        XCTAssertEqual(VikSearchAudit.audit(exchange(request: "Что за город?", context: context))?.suspects, [])
    }
}
