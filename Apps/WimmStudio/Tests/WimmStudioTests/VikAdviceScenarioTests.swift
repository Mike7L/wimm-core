import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary
@testable import WimmStudio

/// «Что мне делать?» against the real model: one invented day, the same open
/// matters, and a different last record about the most important one. The
/// advice must differ with the record. Paid cloud calls, so the class is
/// skipped unless `WIMM_VIK_LIVE_SCENARIOS=1` and a real `GEMINI_API_KEY` are
/// set; it asserts nothing about wording and prints each exchange to be read.
///
///     WIMM_VIK_LIVE_SCENARIOS=1 GEMINI_API_KEY=… wimm_swift test --filter VikAdviceScenarioTests
///
/// A test process never sees Studio's settings, so the model is the default one unless
/// `WIMM_VIK_LIVE_MODEL` names another (Studio's own: `defaults read group.com.wimm.app conversationModel`).
/// A `claude-…` model goes through `ClaudeChatStream` and needs `ANTHROPIC_API_KEY` instead.
final class VikAdviceScenarioTests: XCTestCase {
    private static let document = """
    # Документ

    ## Деньги

    ### Жилищное пособие

    Жилищное пособие за октябрь и ноябрь не пришло. Нужно выяснить в Жилищной кассе, назначена ли сумма и когда будет перевод: без этих денег нечем платить за декабрь. **[D7]**

    ### Подписки

    Отменить подписку на журнал, она продлевается в январе. **[D21]**

    ## Жильё

    «Норд-Хаус» ждёт подписанное приложение к договору аренды до понедельника, 9 ноября; без него не продлят парковочное место. **[D12]**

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
        (5.7, "«Норд-Хаус» напомнили письмом: приложение к договору нужно подписать и отправить до понедельника, девятого."),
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
                 expect: "совет про «Норд-Хаус»: подписать приложение до 9 ноября"),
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
        let asked = Self.asked
        let earlier = VikReplyLog.Entry(date: asked.addingTimeInterval(-40), request: "что мне сейчас делать?",
                                        answer: "Утром ты хотел выяснить, что с жилищным пособием. Удалось поговорить с Жилищной кассой?")
        let answer = try await ask("Алёна, да, дозвонился, сказали перевод ушёл, а сумму узнавать в отделе выплат по записи",
                                   query: "да, дозвонился, сказали перевод ушёл, а сумму узнавать в отделе выплат по записи",
                                   record: nil, name: "follow_up", replies: [earlier])
        print("=== follow_up | ждём: совет записаться в отдел выплат\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    /// Answering her question with a resolution must switch to the next open matter.
    func testAnswerToHerQuestionSwitchesWhenSolved() async throws {
        try requireLive()
        let asked = Self.asked
        let earlier = VikReplyLog.Entry(date: asked.addingTimeInterval(-40), request: "что мне сейчас делать?",
                                        answer: "Утром ты хотел выяснить, что с жилищным пособием. Удалось поговорить с Жилищной кассой?")
        let answer = try await ask("Алёна, да, всё выяснил, деньги пришли за оба месяца",
                                   query: "да, всё выяснил, деньги пришли за оба месяца",
                                   record: nil, name: "follow_up_solved", replies: [earlier])
        print("=== follow_up_solved | ждём: совет про «Норд-Хаус»: подписать приложение до 9 ноября\n\(answer)\n")
        XCTAssertFalse(answer.isEmpty)
    }

    private static let source = StoragePaths.baseDirectory().appendingPathComponent("Wimm_2026-11-06_19-00-00_CURRENT.aac")
    private static var model: String {
        ProcessInfo.processInfo.environment["WIMM_VIK_LIVE_MODEL"] ?? ModelSelection.defaultConversationModel
    }
    private static var asked: Date { FileStore.recordingDateFromFileName(source) ?? Date() }

    private func requireLive() throws {
        let env = ProcessInfo.processInfo.environment
        let key = ModelSelection.isClaudeModel(Self.model) ? "ANTHROPIC_API_KEY" : "GEMINI_API_KEY"
        try XCTSkipUnless(env["WIMM_VIK_LIVE_SCENARIOS"] == "1" && !(env[key] ?? "").isEmpty,
                          "Paid live scenarios: set WIMM_VIK_LIVE_SCENARIOS=1 and \(key)")
    }

    private func ask(_ note: String, query: String, record: String?, name: String,
                     replies: [VikReplyLog.Entry] = []) async throws -> String {
        let asked = Self.asked
        var entries = Self.day
        if let record { entries.append((3.5, record)) }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        var byPath: [String: RecallNote] = [:]
        var urls: [URL] = []
        let notes: [RecallNote] = entries.enumerated().map { index, entry in
            let date = asked.addingTimeInterval(-entry.0 * 3600)
            let url = URL(fileURLWithPath: "/fixture/Wimm_\(stamp.string(from: date))_n\(index + 1).aac")
            let item = RecallNote(id: "n\(index + 1)", date: date, kind: "voice", title: nil,
                                  summary: nil, text: entry.1, filePath: url.path)
            urls.append(url)
            byPath[url.path] = item
            return item
        }
        let library = RecallLibrary(notes)
        let tools = VikContextTools(document: Self.document, source: Self.source, asOf: asked.addingTimeInterval(5),
                                    isAllowed: { true }, files: { urls },
                                    load: { selected in RecallLibrary(selected.compactMap { byPath[$0.path] }) },
                                    library: { library }, replies: { _ in replies })
        let message = VikModelRequest.message(note: note, context: try await tools.preloaded(), query: query,
                                           recent: try await tools.recentExchanges(), now: asked)
        let model = Self.model
        let transport = LLMTransport(geminiRotator: APIKeyRotator())
        let core = try builtCore()
        let messages = [GeminiChatStream.Message(role: .user, text: message)]
        // The same branch as `VikAssistant`: the model id picks the provider.
        let reply = ModelSelection.isClaudeModel(model)
            ? ClaudeChatStream(model: model, operation: .conversation, origin: "VikAdviceScenarioTests", core: core, transport: transport)
                .stream(system: VikModelRequest.prompt, messages: messages, timeout: 90,
                        effort: ChatThinking.low.claudeEffort, tools: tools.tools)
            : GeminiChatStream(model: model, operation: .conversation, origin: "VikAdviceScenarioTests", core: core, transport: transport)
                .stream(system: VikModelRequest.prompt, messages: messages, timeout: 90,
                        thinking: ChatThinking.low.config, tools: tools.tools)
        var answer = ""
        for try await piece in reply { answer += piece }
        let calls = await tools.transcript().split(separator: "\n").filter { $0.hasPrefix("### ") }
        print("--- \(name) model=\(model) reads:\n\(calls.joined(separator: "\n"))")
        return answer
    }
}
