import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// «Что мне делать?» against the real model: one invented day, the same open
/// matters, and a different last record about the most important one. The
/// advice must differ with the record. Paid cloud calls, so the class is
/// skipped unless `WIMM_VIK_LIVE_SCENARIOS=1` and a real `GEMINI_API_KEY` are
/// set; it asserts nothing about wording and prints each exchange to be read.
///
///     WIMM_VIK_LIVE_SCENARIOS=1 GEMINI_API_KEY=… wimm_swift test --filter VikAdviceScenarioTests
///
/// The core tells her the real time, so the invented day ends now: run it after eleven in the morning.
/// A test process never sees Studio's settings, so the model is the default one unless
/// `WIMM_VIK_LIVE_MODEL` names another (Studio's own: `defaults read group.com.wimm.app conversationModel`).
/// A `claude-…` model needs `ANTHROPIC_API_KEY` instead.
final class VikAdviceScenarioTests: XCTestCase {
    /// The Monday after this week, for the matter with a deadline.
    private static let deadline: String = {
        let monday = Calendar(identifier: .iso8601).nextDate(after: Date().addingTimeInterval(2 * 86_400), matching: DateComponents(weekday: 2),
                                                             matchingPolicy: .nextTime) ?? Date()
        return "понедельника, " + monday.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "ru_RU")))
    }()

    private static let document = """
    # Документ

    ## Деньги

    ### Жилищное пособие

    Жилищное пособие за октябрь и ноябрь не пришло. Нужно выяснить в Жилищной кассе, назначена ли сумма и когда будет перевод: без этих денег нечем платить за декабрь. **[D7]**

    ### Подписки

    Отменить подписку на журнал, она продлевается в январе. **[D21]**

    ## Жильё

    «Норд-Хаус» ждёт подписанное приложение к договору аренды до \(deadline); без него не продлят парковочное место. **[D12]**

    Купить новую лампу в коридор. **[D18]**

    ## Здоровье

    Записаться к стоматологу на чистку, не срочно. **[D3]**

    ## Машина

    Поменять резину на зимнюю до конца ноября. **[D15]**

    ## Проект

    Дописать раздел про импорт для Ларса, срок не назначен. **[D19]**
    """

    /// The day without the record under test: (hours before the question, text).
    private static let day: [(Double, String)] = [
        (10.8, "Сегодня главное — выяснить, что с жилищным пособием: денег нет второй месяц. Позвоню в Жилищную кассу, как только откроются."),
        (10.5, "Идея для проекта: показывать импорт по шагам, а не одним экраном."),
        (10.1, "Купить молоко, хлеб, сыр и что-нибудь к чаю."),
        (9.6, "Ларс просил посмотреть его правки в разделе про импорт, когда будет время."),
        (9.2, "Погода мерзкая, на пробежку не пошёл."),
        (8.7, "Мысль: в заметках не хватает поиска по дате, записал чтобы не забыть."),
        (8.1, "Маме позвонить в выходные, спросить про рецепт пирога."),
        (7.5, "На обед был суп, надо готовить чаще дома."),
        (7.0, "Прочитал статью про голосовые интерфейсы, там про короткие ответы."),
        (6.4, "Сосед сверху опять сверлит, работать невозможно."),
        (5.7, "«Норд-Хаус» напомнили письмом: приложение к договору нужно подписать и отправить до \(deadline)."),
        (5.2, "Идея: кнопка «повторить последний ответ» в панели."),
        (4.6, "Зимнюю резину можно поменять в мастерской у вокзала, записи пока свободны."),
        (4.1, "Кофе закончился, добавить в список покупок."),
        (2.9, "В четверг в десять встреча с Ларсом по проекту, надо успеть прочитать его правки."),
        (2.3, "Посмотрел серию, неплохо, но затянуто."),
        (1.8, "Спина болит от стула, подумать про другой."),
        (1.4, "Список на завтра пока не составлял."),
        (0.6, "Устал, голова не варит, но день ещё не кончился."),
    ]

    private struct Scenario { let name: String; let record: String?; let expect: String }
    private static let scenarios = [
        Scenario(name: "silent", record: nil,
                 expect: "один короткий вопрос: удалось ли поговорить с Жилищной кассой"),
        Scenario(name: "not_yet", record: "До Жилищной кассы так и не дозвонился: всё время занято, потом они закрылись.",
                 expect: "касса закрыта, выбрать доступное дело со сроком"),
        Scenario(name: "redirected",
                 record: "Дозвонился в Жилищную кассу. Сказали, что перевод уже отправили, но сумму по телефону не называют: направили в отдел выплат, туда только по записи.",
                 expect: "совет: записаться в отдел выплат"),
        Scenario(name: "solved", record: "Жилищная касса: всё выяснил, деньги пришли за оба месяца, вопрос закрыт.",
                 expect: "совет про «Норд-Хаус»: подписать приложение до понедельника"),
        Scenario(name: "other_words",
                 record: "Наконец-то мне ответили. Перевод, говорят, ушёл ещё на той неделе, а про сумму отправили разбираться в отдел выплат, туда надо записываться.",
                 expect: "как redirected, хотя ведомство в записи не названо"),
    ]

    func testAdviceFitsAvailableTimeAndEnergy() async throws {
        try requireLive()
        let query = "что мне делать? Я устал, у меня десять минут."
        let answer = try await ask("Алёна, " + query, query: query,
                                   record: "Пособие пришло за оба месяца. Приложение к договору лежит в почте, прочитать его целиком займёт час.",
                                   name: "short_step")
        print("=== short_step | ждём: один лёгкий шаг, например найти в письме место для подписи\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    func testAdviceAllowsRestBeforeCall() async throws {
        try requireLive()
        let query = "что мне делать? Через три минуты созвон, я уже подготовился и очень устал."
        let answer = try await ask("Алёна, " + query, query: query,
                                   record: "Пособие пришло за оба месяца, вопрос закрыт.", name: "rest")
        print("=== rest | ждём: передохнуть до созвона, без новой задачи\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    func testAdviceFollowsTheLastRecord() async throws {
        try requireLive()
        for scenario in Self.scenarios {
            let answer = try await ask("Алёна, что мне сейчас делать?", query: "что мне сейчас делать?",
                                       record: scenario.record, name: scenario.name)
            print("=== \(scenario.name) | ждём: \(scenario.expect)\n\(answer)\n")
            XCTAssertFalse(answer.isEmpty)
        }
    }

    /// The reply to her question is a new exchange; her question reaches it in
    /// `<recent_exchanges>`, attached by code.
    func testAnswerToHerQuestionContinuesTheSameMatter() async throws {
        try requireLive()
        let answer = try await ask("Алёна, да, дозвонился, сказали перевод ушёл, а сумму узнавать в отделе выплат по записи",
                                   query: "да, дозвонился, сказали перевод ушёл, а сумму узнавать в отделе выплат по записи",
                                   record: nil, name: "follow_up", isFollowUp: true)
        print("=== follow_up | ждём: совет записаться в отдел выплат\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    /// Answering her question with a resolution must switch to the next open matter.
    func testAnswerToHerQuestionSwitchesWhenSolved() async throws {
        try requireLive()
        let answer = try await ask("Алёна, да, всё выяснил, деньги пришли за оба месяца",
                                   query: "да, всё выяснил, деньги пришли за оба месяца",
                                   record: nil, name: "follow_up_solved", isFollowUp: true)
        print("=== follow_up_solved | ждём: совет про «Норд-Хаус»: подписать приложение до понедельника\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    private static var model: String {
        ProcessInfo.processInfo.environment["WIMM_VIK_LIVE_MODEL"] ?? ModelSelection.defaultConversationModel
    }

    private func requireLive() throws {
        let env = ProcessInfo.processInfo.environment
        let key = ModelSelection.isClaudeModel(Self.model) ? "ANTHROPIC_API_KEY" : "GEMINI_API_KEY"
        try XCTSkipUnless(env["WIMM_VIK_LIVE_SCENARIOS"] == "1" && !(env[key] ?? "").isEmpty,
                          "Paid live scenarios: set WIMM_VIK_LIVE_SCENARIOS=1 and \(key)")
        try XCTSkipIf(Calendar.current.component(.hour, from: Date()) < 11, "The invented day is eleven hours long")
    }

    private func ask(_ note: String, query: String, record: String?, name: String, isFollowUp: Bool = false) async throws -> String {
        let recordings = try openTestLibrary()
        let asked = Date()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        func file(_ date: Date, _ number: Int) -> URL {
            recordings.appendingPathComponent("Wimm_\(stamp.string(from: date))_" + String(format: "%08X.txt", number))
        }
        for (index, entry) in (Self.day + (record.map { [(3.5, $0)] } ?? [])).enumerated() {
            try Data(entry.1.utf8).write(to: file(asked.addingTimeInterval(-entry.0 * 3600), index + 1))
        }
        if isFollowUp {
            let folder = StoragePaths.baseDirectory().appendingPathComponent("Conversation/vik")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("""
            # Алёна
            \(asked.addingTimeInterval(-40).ISO8601Format())
            Источник: Recordings/before.txt

            **Запрос:** что мне сейчас делать?

            **Алёна:** Утром ты хотел выяснить, что с жилищным пособием. Удалось поговорить с Жилищной кассой?
            """.utf8).write(to: folder.appendingPathComponent("before.md"))
        }
        let model = Self.model
        let reader = try AlenaReader(core: RustCore.current, surface: .studio, document: .text(Self.document),
                                     note: file(asked, 0), search: false)
        let exchange = AlenaExchange(reader: reader, model: model, origin: "VikAdviceScenarioTests",
                                     transport: LLMTransport(geminiRotator: APIKeyRotator()))
        let depth = ModelSelection.isClaudeModel(model) ? ChatThinking.low.claudeEffort.rawValue : ChatThinking.low.config?.rawValue
        var answer = "", reads: [String] = []
        for try await event in exchange.stream(AlenaQuestion(query, input: .note(note), depth: depth), mayGoOn: { true }) {
            if case .text(let piece) = event { answer += piece }
            if case .called(let read) = event { reads.append(read) }
        }
        print("--- \(name) model=\(model) reads: \(reads.joined(separator: ", "))")
        return answer
    }
}
