import XCTest
import SwiftUI
import AppKit
@testable import WimmDocumentUI
@preconcurrency import AVFoundation
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary
@testable import WimmStudio

final class VikRequestTests: XCTestCase {
    func testOnlyUserRequestsSupplyAnActionInput() {
        let text = "Алёна, запусти секретаря"
        let typed = VikModelRequest(query: text, note: nil, quiet: nil)
        let spoken = VikModelRequest(query: "запусти секретаря", note: text, quiet: nil)
        XCTAssertEqual(typed.command, spoken.command)
        XCTAssertEqual(typed.asked, text)
        XCTAssertEqual(spoken.asked, text)
        XCTAssertNil(VikModelRequest(query: text, note: nil, quiet: 300).asked)
    }

    func testAddressBoundariesAndASRSpellings() {
        for text in ["Эй, Алёна, ответь", "эйалёна ответь", "Думаю вслух. ЭЙ АЛЁНА: ответь", "Эй-алена! ответь", "Алёна, ответь", "Мысль до. Алена ответь"] {
            XCTAssertEqual(VikRequest.extract(from: text), "ответь", text)
        }
        XCTAssertEqual(VikRequest.extract(from: "Эй, Алёна"), "")
        XCTAssertEqual(VikRequest.extract(from: "Алёна"), "")
        XCTAssertEqual(VikRequest.preface(from: "Мысль до. Алёна, ответь"), "Мысль до.")
        for text in ["Алёной звали вчера", "Эй Алёнка, привет", "шейалёна ответь", "Обычная заметка"] {
            XCTAssertNil(VikRequest.extract(from: text), text)
        }
    }

    func testPastWeekdayUsesLocalDaysAndNeverSelectsTodayOrAFuturePlan() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        // Just after midnight following the autumn clock change.
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 26, minute: 5)))
        for (phrase, expectedDay) in [("в прошлое воскресенье", 25), ("прошлую среду", 21),
                                      ("В прошлый понедельник", 19), ("в прошлой четверг", 22)] {
            let date = try XCTUnwrap(VikRequest.pastWeekday(in: phrase, now: now, calendar: calendar))
            XCTAssertEqual(calendar.component(.day, from: date), expectedDay, phrase)
            XCTAssertEqual(date, calendar.startOfDay(for: date))
        }
        XCTAssertNil(VikRequest.pastWeekday(in: "В четверг пойду туда", now: now, calendar: calendar))
        XCTAssertNil(VikRequest.pastWeekday(in: "На прошлой неделе", now: now, calendar: calendar))
    }

    func testCodeTaskPhraseAndDraftLink() throws {
        XCTAssertNil(VikCodeTask.extract(from: "где клиенты?"))
        XCTAssertNil(VikCodeTask.extract(from: "у меня задача для кода"))
        XCTAssertNil(VikCodeTask.extract(from: "задача для кодекса: тест"))
        XCTAssertEqual(VikCodeTask.extract(from: "Задача для кода: почини отступ."), "почини отступ.")
        XCTAssertEqual(VikCodeTask.extract(from: "задачу для Claude Code — добавь тест"), "добавь тест")
        XCTAssertEqual(VikCodeTask.extract(from: "задача для клода"), "")
        XCTAssertEqual(VikRequest.preface(from: "Мысль до. Эй, Алёна, задача для кода: тест"), "Мысль до.")

        let prompt = VikCodeTask.prompt(task: "почини a+b & c", note: "Мысль до. Эй Алёна задача для кода почини a+b & c",
                                        source: "Recordings/x.m4a")
        XCTAssertTrue(prompt.contains("Мысль до."))
        let link = try XCTUnwrap(VikCodeTask.link(prompt: prompt, folder: "/tmp/my repo"))
        XCTAssertTrue(link.absoluteString.hasPrefix("claude://code/new?folder=/tmp/my%20repo&q="))
        XCTAssertFalse(link.absoluteString.contains("+"))
        let items = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "q" }?.value, prompt)
        XCTAssertNil(VikCodeTask.link(prompt: String(repeating: "я", count: VikCodeTask.promptLimit + 1), folder: nil))
    }

    func testSentencePiecesDoNotRepeatOrSplitDecimals() {
        var buffer = VikSentences()
        XCTAssertEqual(buffer.append("Версия 3."), [])
        XCTAssertEqual(buffer.append("5 работает. След"), ["Версия 3.5 работает."])
        XCTAssertEqual(buffer.append("ующий ответ!\nЕщё"), ["Следующий ответ!"])
        XCTAssertEqual(buffer.append("", final: true), ["Ещё"])
        XCTAssertEqual(buffer.append("", final: true), [])
    }

    func testFirstLongSentenceStartsAtItsFirstPause() {
        var buffer = VikSentences()
        XCTAssertEqual(buffer.append("В заметке за последний час ты говорил, что встреча"),
                       ["В заметке за последний час ты говорил,"])
        XCTAssertEqual(buffer.append(" переносится на пятницу, после обеда. Второе, длинное"),
                       ["что встреча переносится на пятницу, после обеда."])
        XCTAssertEqual(buffer.append("", final: true), ["Второе, длинное"])
    }

    func testShortClausesAndShortTailsKeepTheFirstSentenceWhole() {
        var short = VikSentences()
        XCTAssertEqual(short.append("Да, это так. "), ["Да, это так."])
        var tail = VikSentences()
        XCTAssertEqual(tail.append("Встреча переносится на следующую пятницу, вот. "),
                       ["Встреча переносится на следующую пятницу, вот."])
    }

    func testSpokenTextDropsGroupedAndBareUUIDCitations() {
        let id = "6EFDD3A2-1B2C-4D5E-8F90-0123456789AB"
        XCTAssertEqual(VikAssistant.withoutCitations("В Киле [N:\(id), b12]."), "В Киле.")
        XCTAssertEqual(VikAssistant.withoutCitations("Так ты сказал (\(id)) вчера."), "Так ты сказал вчера.")
        XCTAssertEqual(VikAssistant.withoutCitations("Да [b3] и [D2]."), "Да и.")
    }

    @MainActor
    func testFirstRequestCarriesTheClockAndLabelsDataSections() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 14, minute: 5)))
        let message = VikModelRequest.message(note: "мысль. Алёна, что вчера?", context: "outline", query: "что вчера?",
                                           now: now, calendar: calendar)
        XCTAssertTrue(message.contains("суббота, 21 ноября 2026, 14:05 (Europe/Berlin); ISO 2026-11-21"), message)
        XCTAssertTrue(message.contains("<current_note>") && message.contains("<question>\nчто вчера?\n</question>"))
        XCTAssertTrue(VikModelRequest.prompt.contains("search_notes") && VikModelRequest.prompt.contains("<recent_exchanges>"))
        XCTAssertFalse(message.contains("<recent_exchanges>"), "No earlier exchange, no block")
        let followUp = VikModelRequest.message(note: "да, звонил", context: "outline", query: "да, звонил",
                                            recent: "3 декабря, 17:37 он: «что делать» ты: «Звонил в кассу?»", now: now, calendar: calendar)
        let memory = try XCTUnwrap(followUp.range(of: "<recent_exchanges>")), question = try XCTUnwrap(followUp.range(of: "<question>"))
        XCTAssertTrue(memory.lowerBound < question.lowerBound && followUp.contains("ты: «Звонил в кассу?»"))
    }

    /// The search audit skips action results by name: it must know every action.
    func testSearchAuditKnowsEveryActionAndRead() {
        XCTAssertEqual(VikSearchAudit.actionSections, Set(VikAction.allCases.map(\.rawValue)))
        let reads = VikContextTools(document: "", source: URL(fileURLWithPath: "/tmp/none.m4a"), isAllowed: { true }, files: { [] })
        XCTAssertEqual(VikSearchAudit.readSections, Set(reads.tools.map(\.name)))
    }
}

@MainActor
final class VikAssistantTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    func testOrdinaryNoteNeverWarmsOrSendsAndSilenceIsNotConsumed() {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Обычная мысль."
        h.assistant.tick()
        XCTAssertNil(h.assistant.banner)
        XCTAssertEqual(VikAssistant.clipped("  один два три  ", limit: 20), "один два три")
        XCTAssertEqual(VikAssistant.clipped("один два три", limit: 4), "один…")
        XCTAssertEqual(VikAssistant.clipped("один два три", limit: 3, keepsEnd: true), "…три")
        XCTAssertFalse(h.assistant.silenceDetected())
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertEqual(h.voice.prepares, 0)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testBannerFollowsTheSpokenSentence() async throws {
        let h = VikHarness(document: "")
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Эй Алёна что дальше"
        XCTAssertTrue(h.assistant.silenceDetected())
        h.capture.finish(.success("Эй Алёна что дальше?"))
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Первое длинное предложение ответа. Второе предложение [D1]. ")
        await waitUntil { h.voice.lines.count == 2 }
        h.voice.onStarted?()
        XCTAssertEqual(h.assistant.banner?.message, "Микрофон выключен · Алёна: Первое длинное предложение ответа.")
        h.voice.onStarted?()
        XCTAssertEqual(h.assistant.banner?.message, "Микрофон выключен · Алёна: Второе предложение.")
    }

    func testBannerShowsThreeWordsOnlyWhileTheReplyIsSpoken() async throws {
        let h = VikHarness(document: "")
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Эй Алёна что дальше"
        XCTAssertTrue(h.assistant.silenceDetected())
        h.capture.finish(.success("Эй Алёна что дальше?"))
        await waitUntil { h.calls.count == 1 }
        let words = VikSpokenWords.Window(previous: "Спроси", current: "трёх", next: "знакомых.", progress: 0.5)
        h.voice.onWords?(words) // «Секунду.» or a stale callback: she is still thinking.
        XCTAssertNil(h.assistant.banner?.words)
        h.reply?.yield("Спроси трёх знакомых. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        XCTAssertNil(h.assistant.banner?.words, "the sentence stays until the voice names a word")
        h.voice.onWords?(words)
        XCTAssertEqual(h.assistant.banner?.words, words)
        XCTAssertEqual(h.assistant.banner?.message, "Микрофон выключен · Алёна: Спроси трёх знакомых.")
        h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?()
        XCTAssertNil(h.assistant.spokenWords)
        h.voice.onWords?(words)
        XCTAssertNil(h.assistant.spokenWords, "a finished reply takes no more words")
    }

    func testNameStandbyIsOffByDefaultAndFollowsTheSwitchPrivacyAndTheReply() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        h.assistant.tick()
        XCTAssertEqual(h.capture.wakeWishes, [false], "The microphone stays closed until the user turns standby on")

        h.assistant.listensWithoutRecording = true
        XCTAssertEqual(h.capture.wakeWishes, [false, true])
        XCTAssertEqual(h.capture.wakeMatcher?("Привет. Алёна, который час"), true)
        XCTAssertEqual(h.capture.wakeMatcher?("Мы говорили с Алёной"), false, "Only a deliberate address wakes her")
        XCTAssertTrue(h.assistant.status.contains("без записи"))

        h.privateMode = true
        h.assistant.tick()
        XCTAssertEqual(h.capture.wakeWishes.last, false, "Private mode closes the standby microphone")
        h.privateMode = false
        h.assistant.tick()
        XCTAssertEqual(h.capture.wakeWishes.last, true)

        // The name opened a note; the question in it is answered and recording stays off.
        h.capture.isRecording = true
        h.capture.openedByWake = true
        h.capture.liveText = "Алёна, который час"
        XCTAssertTrue(h.assistant.silenceDetected())
        await waitUntil { h.capture.stops == 1 }
        h.assistant.tick()
        XCTAssertEqual(h.capture.wakeWishes.last, false, "Without headphones the standby must not hear her reply")
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Полдень. ")
        h.reply?.finish()
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.capture.starts, 0, "Recording was off before the name and stays off after the reply")
        h.assistant.tick()
        XCTAssertEqual(h.capture.wakeWishes.last, true)

        h.assistant.shutdown()
        XCTAssertEqual(h.capture.wakeWishes.last, false)
    }

    func testQuestionAskedByOutsideCommandNeedsNoNameAndLeavesRecordingOff() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        await h.assistant.listenForQuestion()
        XCTAssertEqual(h.capture.singleStarts, 1)
        XCTAssertEqual(h.assistant.phase, .listening, "She listens before a word is said")
        XCTAssertEqual(h.calls.count, 0)

        h.capture.holdFinal = true
        h.capture.liveText = "который час"
        XCTAssertTrue(h.assistant.silenceDetected())
        await waitUntil { h.capture.stops == 1 }
        h.capture.finish(.success("Который час?"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls.first?.query, "Который час?")
        h.reply?.yield("Полдень. ")
        h.reply?.finish()
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.capture.starts, 0)

        // The next ordinary note without the name is not a question again.
        h.capture.userStart()
        h.capture.liveText = "просто мысль"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertFalse(h.assistant.silenceDetected())
    }

    func testOutsideCommandRefusesInPrivateModeWithoutOpeningTheMicrophone() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        h.privateMode = true
        await h.assistant.listenForQuestion()
        XCTAssertEqual(h.capture.singleStarts, 0)
        XCTAssertFalse(h.capture.isRecording)
        XCTAssertEqual(h.assistant.phase, .failed)
    }

    func testOutsideCommandWhileRecordingRollsTheNoteAndKeepsRecording() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "мысль до вопроса"
        let before = h.capture.recordingURL
        await h.assistant.listenForQuestion()
        XCTAssertEqual(h.capture.singleStarts, 0)
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertNotEqual(h.capture.recordingURL, before)
        XCTAssertFalse(h.capture.openedByWake)
        XCTAssertEqual(h.assistant.phase, .listening)
    }

    func testWakeNoteClosingBySilenceClaimsItsQuestionOnlyOnce() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.openedByWake = true
        h.capture.holdFinal = true
        h.capture.liveText = "Алёна, что дальше"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        // The time limit closes the note: no capture command, only the closing notice.
        h.assistant.wakeNoteClosing()
        XCTAssertEqual(h.assistant.phase, .finishing)
        h.assistant.wakeNoteClosing()
        XCTAssertEqual(h.assistant.phase, .finishing)
        _ = await h.capture.stop(ifUnchangedSince: h.capture.actionRevision,
                                 recordingURL: try XCTUnwrap(h.capture.recordingURL), silenceRevision: nil)
        h.capture.finish(.success("Алёна, что дальше?"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls.first?.query, "что дальше?")

        // A wake note with the name alone just ends.
        let quiet = VikHarness()
        defer { quiet.assistant.shutdown() }
        quiet.capture.openedByWake = true
        quiet.capture.liveText = "Алёна"
        quiet.assistant.tick()
        XCTAssertEqual(quiet.assistant.phase, .listening)
        quiet.assistant.wakeNoteClosing()
        XCTAssertEqual(quiet.assistant.phase, .idle)
        XCTAssertEqual(quiet.calls.count, 0)
    }

    func testSilenceWaitsForFinalTextAndSendsFullCurrentThought() async throws {
        let h = VikHarness(document: "Клиенты приходят по рекомендации.")
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.capture.liveText = "Описание идеи. Эй Алёна где клиенты"
        XCTAssertTrue(h.assistant.silenceDetected())
        await waitUntil { h.capture.stops == 1 }
        XCTAssertEqual(h.assistant.phase, .finishing)
        XCTAssertTrue(h.assistant.status.contains("live-текст"))
        XCTAssertEqual(h.assistant.banner?.message, h.assistant.status)
        XCTAssertEqual(h.calls.count, 0)
        h.capture.finish(.success("Описание идеи. Эй Алёна где клиенты и с чего начать?"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls[0].query, "где клиенты и с чего начать?")
        XCTAssertEqual(h.calls[0].note, "Описание идеи. Эй Алёна где клиенты и с чего начать?")
        XCTAssertTrue(h.calls[0].tools.contains("previous_note"))
        h.reply?.yield("Спроси знакомых. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        XCTAssertEqual(h.assistant.phase, .speaking)
        XCTAssertEqual(h.assistant.banner, .init(message: "Микрофон выключен · Алёна: Спроси знакомых.",
                                                 systemImage: "speaker.wave.2.fill"))
        h.voice.onIdle?() // A playback gap before the stream ends cannot resume capture.
        XCTAssertEqual(h.capture.starts, 0)
        h.reply?.yield("Вот ответ [D1]."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(h.capture.starts, 0)
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertTrue(saved.contains("Описание идеи."))
        XCTAssertTrue(saved.contains("Вот ответ [D1]."))
    }

    func testSilentModelGetsOneLocalAcknowledgementThatIsNotTheReply() async throws {
        let h = VikHarness(acknowledgeAfter: .milliseconds(20))
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.voice.lines == [VikAssistant.acknowledgementPhrase] }
        h.voice.onStarted?()
        XCTAssertEqual(h.assistant.phase, .thinking)
        XCTAssertEqual(h.assistant.answer, "")
        h.voice.onIdle?() // The acknowledgement ending never finishes or resumes the exchange.
        XCTAssertTrue(h.assistant.isResponding)
        XCTAssertEqual(h.capture.starts, 0)
        h.reply?.yield("Ответ."); h.reply?.finish()
        await waitUntil { h.voice.lines.count == 2 }
        h.voice.onStarted?()
        XCTAssertEqual(h.assistant.phase, .speaking)
        await waitUntil { h.assistant.savedReply != nil }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertFalse(saved.contains(VikAssistant.acknowledgementPhrase))
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
    }

    func testLongSilenceGetsOneReassuranceAfterTheAcknowledgement() async {
        let h = VikHarness(acknowledgeAfter: .milliseconds(20), reassureAfter: .milliseconds(80))
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.voice.lines.count == 2 }
        XCTAssertEqual(h.voice.lines, [VikAssistant.acknowledgementPhrase, VikAssistant.reassurancePhrase])
        h.voice.onStarted?(); h.voice.onStarted?()
        XCTAssertEqual(h.assistant.phase, .thinking) // Neither fixed phrase is the reply.
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(h.voice.lines.count, 2)

        let answered = VikHarness(acknowledgeAfter: .milliseconds(20), reassureAfter: .milliseconds(120))
        defer { answered.assistant.shutdown() }
        answered.send()
        await waitUntil { answered.voice.lines == [VikAssistant.acknowledgementPhrase] }
        answered.reply?.yield("Ответ. ")
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(answered.voice.lines, [VikAssistant.acknowledgementPhrase, "Ответ."])
    }

    func testFastReplyAndCancelledExchangeGetNoAcknowledgement() async {
        let fast = VikHarness(acknowledgeAfter: .milliseconds(80))
        defer { fast.assistant.shutdown() }
        fast.send()
        await waitUntil { fast.reply != nil }
        fast.reply?.yield("Сразу ответ. ")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fast.voice.lines, ["Сразу ответ."])

        let cancelled = VikHarness(acknowledgeAfter: .milliseconds(80))
        defer { cancelled.assistant.shutdown() }
        cancelled.send()
        await waitUntil { cancelled.reply != nil }
        cancelled.assistant.cancel()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(cancelled.voice.lines, [])
    }

    func testAntigravitySpokenDraftAndTypedConfirmation() async throws {
        let folder = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fake = try syntheticWorkerFixture(folder, body: """
        echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"\(UUID())","response":"Ответ получен?"}}'
        """)
        let store = VikTasks(fixture: fake, file: folder.appendingPathComponent("history.json"), isPrivate: { false })
        await waitUntil { store.ready }
        let h = VikHarness(taskStore: store)
        defer { h.assistant.shutdown() }
        h.assistant.codeTaskFolder = folder.path
        h.send("Личное. Алёна, задача для Antigravity: проверь тесты")
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(store.draft?.request.prompt, "проверь тесты")
        XCTAssertTrue(store.jobs.isEmpty)
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
        XCTAssertTrue(h.assistant.ask(text: "Запусти Antigravity"))
        await waitUntil { store.announcement != nil && h.assistant.phase == .idle }
        h.assistant.tick()
        XCTAssertNotNil(store.announcement)
        h.capture.isRecording = false
        h.assistant.tick()
        XCTAssertNil(store.announcement)
        XCTAssertTrue(h.assistant.answer.contains("Ответ получен?"))
        h.voice.onIdle?()
        XCTAssertNil(h.assistant.answerWait)
        XCTAssertTrue(h.calls.isEmpty)
        XCTAssertTrue(h.opened.isEmpty)
    }

    func testCodeTaskOpensDraftWithoutModelCallAndResumesCapture() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.capture.liveText = "Мысль до. Эй Алёна задача для кода почини отступ"
        XCTAssertTrue(h.assistant.silenceDetected())
        await waitUntil { h.capture.stops == 1 }
        XCTAssertTrue(h.opened.isEmpty) // Only the final live text may open a draft.
        h.capture.finish(.success("Мысль до. Эй, Алёна, задача для кода: почини отступ в HUD."))
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.opened.count, 1)
        let query = try XCTUnwrap(URLComponents(url: h.opened[0], resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "q" }?.value)
        XCTAssertTrue(query.contains("почини отступ в HUD."))
        XCTAssertTrue(query.contains("Мысль до."))
        XCTAssertTrue(h.assistant.answer.contains("Открыла черновик"))
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
    }

    func testCodeTaskWithoutTextOrInPrivateModeOpensNothing() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна задача для кода")
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertTrue(h.assistant.answer.contains("нет самой задачи"))
        h.capture.liveText = "Эй Алёна задача для кода: тест"
        h.privateMode = true
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertTrue(h.opened.isEmpty)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testSecretaryOfferPolicyAndAnswers() {
        XCTAssertFalse(VikSecretaryOffer.shouldOffer(bytes: 400_000, packetBytes: 512_000, lastOfferedBytes: nil))
        XCTAssertTrue(VikSecretaryOffer.shouldOffer(bytes: 512_000, packetBytes: 512_000, lastOfferedBytes: nil))
        XCTAssertFalse(VikSecretaryOffer.shouldOffer(bytes: 900_000, packetBytes: 512_000, lastOfferedBytes: 520_000))
        XCTAssertTrue(VikSecretaryOffer.shouldOffer(bytes: 1_032_000, packetBytes: 512_000, lastOfferedBytes: 520_000))
        XCTAssertEqual(VikSecretaryOffer(pending: 21, bytes: 600_000, at: Date()).question.prefix(52),
                       "Накопился пакет для секретаря: 21 заметка, около 600")
        XCTAssertEqual(VikSecretaryOffer.notes(12), "заметок")
        XCTAssertEqual(VikSecretaryOffer.notes(3), "заметки")

        XCTAssertEqual(VikSecretaryCommand.parse("Запусти секретаря, пожалуйста", offered: false), .run)
        XCTAssertEqual(VikSecretaryCommand.parse("да", offered: true), .run)
        XCTAssertEqual(VikSecretaryCommand.parse("Да, запускай!", offered: true), .run)
        XCTAssertEqual(VikSecretaryCommand.parse("нет, не сейчас", offered: true), .decline)
        XCTAssertNil(VikSecretaryCommand.parse("да", offered: false))
        XCTAssertNil(VikSecretaryCommand.parse("да, а что я говорил про клиентов вчера?", offered: true))
        XCTAssertNil(VikSecretaryCommand.parse("данные за вчера", offered: true))
    }

    func testSecretaryOfferIsSpokenOnlyWithMicClosedAndYesStartsAPassWithoutModel() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        // Recording without headphones: the question would land in the note, so it is not spoken.
        XCTAssertTrue(h.assistant.offerSecretary(pending: 5, bytes: 600_000))
        XCTAssertTrue(h.voice.lines.isEmpty)
        XCTAssertEqual(h.assistant.banner?.actions.map(\.title), ["Запустить", "Не сейчас"])
        h.privateMode = true
        XCTAssertFalse(h.assistant.offerSecretary(pending: 5, bytes: 600_000))
        h.privateMode = false
        h.capture.isRecording = false
        XCTAssertTrue(h.assistant.offerSecretary(pending: 5, bytes: 600_000))
        XCTAssertEqual(h.voice.lines.count, 1)
        h.assistant.tick()
        XCTAssertEqual(h.voice.lines.count, 1) // Asked once.
        XCTAssertTrue(h.voice.lines[0].contains("Запустить?"))

        h.capture.isRecording = true
        h.send("Эй Алёна да")
        h.capture.finish(.success("Эй Алёна, да."))
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(h.secretaryRuns, 1)
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.assistant.answer, "Запускаю секретаря.")
        XCTAssertNil(h.assistant.secretaryOffer)
    }

    func testUnpromptedQuestionWaitsForAPauseAndButtonsAnswerIt() {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var notices: [String] = []
        h.assistant.onNotice = { notices.append($0) }
        h.assistant.keepMicOpen = true
        h.capture.liveText = "Я сейчас говорю"
        h.capture.quietAfterSpeech = (1, 1)
        h.assistant.offerSecretary(pending: 5, bytes: 600_000)
        h.assistant.tick()
        XCTAssertTrue(h.voice.lines.isEmpty) // Never over the user's speech.
        h.capture.quietAfterSpeech = (6, 1)
        h.assistant.tick()
        XCTAssertEqual(h.voice.lines.count, 1)

        h.assistant.banner?.actions.first { $0.title == "Не сейчас" }?.run()
        XCTAssertNil(h.assistant.secretaryOffer)
        XCTAssertNil(h.assistant.banner)
        XCTAssertEqual(h.secretaryRuns, 0)
        h.assistant.offerSecretary(pending: 5, bytes: 600_000)
        h.secretaryRefusal = "Секретарь уже работает."
        h.assistant.banner?.actions.first { $0.isPrimary }?.run()
        XCTAssertEqual(h.secretaryRuns, 1)
        XCTAssertEqual(notices, ["Хорошо, не запускаю.", "Секретарь уже работает."])
        XCTAssertEqual(h.calls.count, 0)
    }

    func testModelSecretaryToolOnlyShowsTheQuestionAndYesStartsThePass() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна сделай секретарский проход по заметкам")
        await waitUntil { h.calls.count == 1 } // Free wording: not a fixed phrase, the model decides.
        let result = try await XCTUnwrap(h.tool("offer_secretary_pass")).call("{}")
        XCTAssertTrue(result.contains("NOT started"), result)
        XCTAssertEqual(h.secretaryRuns, 0)
        XCTAssertEqual(h.assistant.secretaryOffer?.question, "Запустить проход секретаря?")
        XCTAssertNil(h.assistant.banner?.actions.first) // The buttons wait for the reply to end.
        h.reply?.yield("Показала кнопки запуска.")
        h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertTrue(saved.contains("### offer_secretary_pass"))
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
        XCTAssertEqual(h.voice.lines.count, 1) // Her reply said it; the question is not spoken again.
        XCTAssertEqual(h.assistant.banner?.actions.map(\.title), ["Запустить", "Не сейчас"])
        XCTAssertEqual(h.secretaryRuns, 0)

        h.send("Эй Алёна да")
        await waitUntil { h.secretaryRuns == 1 }
        XCTAssertEqual(h.calls.count, 1)
        XCTAssertNil(h.assistant.secretaryOffer)
    }

    func testModelDelegateToolOnlyPreparesTheTaskAndYesStartsIt() async throws {
        let folder = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fake = try syntheticWorkerFixture(folder, body: """
        echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"\(UUID())","response":"Тесты проходят."}}'
        """)
        let store = VikTasks(fixture: fake, file: folder.appendingPathComponent("history.json"), isPrivate: { false })
        await waitUntil { store.ready }
        let h = VikHarness(taskStore: store)
        defer { h.assistant.shutdown() }
        h.assistant.codeTaskFolder = folder.path
        h.send("Эй Алёна сделай это в антигравити проверь тесты")
        await waitUntil { h.calls.count == 1 } // Free wording: not a fixed phrase, the model decides.
        let tool = try XCTUnwrap(h.tool("delegate_task"))
        let missing = try await tool.call("{}")
        XCTAssertTrue(missing.hasPrefix("error:"))
        XCTAssertNil(store.draft)
        let prepared = try await tool.call(#"{"task":"Проверь тесты и перечисли причины ошибок"}"#)
        XCTAssertTrue(prepared.hasPrefix("prepared: NOT started"), prepared)
        XCTAssertTrue(prepared.contains(folder.lastPathComponent))
        XCTAssertEqual(store.draft?.request.prompt, "Проверь тесты и перечисли причины ошибок")
        XCTAssertTrue(store.jobs.isEmpty)
        h.reply?.yield("Подготовила поручение.")
        h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertTrue(saved.contains("### delegate_task"))
        XCTAssertTrue(store.jobs.isEmpty)
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }

        h.send("Эй Алёна да")
        await waitUntil { !store.jobs.isEmpty }
        XCTAssertNil(store.draft)
        XCTAssertEqual(store.jobs.first?.prompt, "Проверь тесты и перечисли причины ошибок")
        XCTAssertEqual(h.calls.count, 1) // The yes is answered by code, no model call.
    }

    /// A worker and one task draft the way the phone relay leaves it (`PhoneTaskDraft`).
    private func phoneDraftStore() async throws -> (store: VikTasks, folder: URL, item: PhoneTaskDraft.Item) {
        let folder = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fake = try syntheticWorkerFixture(folder, body: """
        echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"\(UUID())","response":"Рейсы сверены."}}'
        """)
        let store = VikTasks(fixture: fake, file: folder.appendingPathComponent("history.json"), isPrivate: { false })
        await waitUntil { store.ready }
        let recordings = folder.appendingPathComponent("Recordings")
        // A minute ago: the note's date has whole seconds and is never ahead of the clock.
        _ = try VoiceNoteCreate.saveTaskDraft(text: "Сверь расписание парома на субботу с афишей у причала.",
                                              client: "claude", allowed: { true }, directory: recordings,
                                              receipts: folder.appendingPathComponent("Cache/receipts.json"),
                                              now: Date().addingTimeInterval(-60))
        let item = try XCTUnwrap(PhoneTaskDraft.waiting(in: recordings).first)
        return (store, folder, item)
    }

    /// A draft from the phone has its own card: her start phrase, a bare yes and
    /// `delegate_task` neither see nor start it.
    func testPhoneDraftIsStartedByNoPhraseYesOrActionTool() async throws {
        let (store, folder, item) = try await phoneDraftStore()
        store.setPhoneDrafts([item])
        XCTAssertEqual(store.shownPhoneDrafts, [item])
        let h = VikHarness(taskStore: store)
        defer { h.assistant.shutdown() }
        h.assistant.codeTaskFolder = folder.path

        XCTAssertTrue(h.assistant.ask(text: "Алёна, запусти Antigravity"))
        await waitUntil { h.assistant.answer.contains("Нет подготовленного поручения") }
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.calls.isEmpty)

        // No draft of hers waits, so a bare yes is an ordinary question for the model.
        XCTAssertTrue(h.assistant.ask(text: "да"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(Set(h.calls[0].tools.compactMap { VikAction(rawValue: $0) }), Set(VikAction.allCases))
        let prepared = try await XCTUnwrap(h.tool("delegate_task")).call(#"{"task":"Проверь тесты"}"#)
        XCTAssertTrue(prepared.hasPrefix("prepared: NOT started"), prepared)
        XCTAssertEqual(store.draft?.request.prompt, "Проверь тесты")

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(store.jobs.isEmpty)
        XCTAssertEqual(store.shownPhoneDrafts, [item])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("launches").path))
    }

    func testArrivedPhoneDraftIsOneLineOfTextAndStartsByItsButton() async throws {
        let (store, folder, item) = try await phoneDraftStore()
        let h = VikHarness(taskStore: store)
        defer { h.assistant.shutdown() }
        h.assistant.codeTaskFolder = folder.path
        var notices: [String] = []
        h.assistant.onNotice = { notices.append($0) }

        await h.assistant.phoneDraftsArrived([item.file])
        await h.assistant.phoneDraftsArrived([item.file])
        XCTAssertEqual(store.shownPhoneDrafts, [item])
        XCTAssertEqual(notices, ["С телефона пришёл черновик поручения. Он ждёт в панели Алёны."])
        XCTAssertTrue(h.voice.lines.isEmpty, "text from outside is never spoken")
        XCTAssertTrue(h.calls.isEmpty)

        h.privateMode = true
        await h.assistant.phoneDraftButton(start: item.id, shown: item.text)
        h.privateMode = false
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(store.shownPhoneDrafts, [item])

        await h.assistant.phoneDraftButton(start: item.id, shown: item.text)
        XCTAssertEqual(notices.last, "Передаю поручение в очередь Wimm Worker.")
        await waitUntil { store.jobs.first?.state == .answered }
        XCTAssertEqual(store.jobs.map(\.id), [item.id])
        XCTAssertEqual(store.jobs.first?.prompt, item.text)
        XCTAssertTrue(store.shownPhoneDrafts.isEmpty)
    }

    func testModelCodeDraftToolOpensOneDraftAndNeverSubmits() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Отступ в HUD съехал. Эй, Алёна, попроси код починить отступ.")
        await waitUntil { h.calls.count == 1 }
        let tool = try XCTUnwrap(h.tool("open_code_draft"))
        let missing = try await tool.call("{}")
        XCTAssertTrue(missing.hasPrefix("error:"))
        let opened = try await tool.call(#"{"task":"почини отступ в HUD","kind":"idea"}"#)
        XCTAssertTrue(opened.contains("Открыла черновик"))
        let again = try await tool.call(#"{"task":"ещё одна"}"#)
        XCTAssertTrue(again.hasPrefix("error:"))
        XCTAssertEqual(h.opened.count, 1)
        let link = try XCTUnwrap(URLComponents(url: h.opened[0], resolvingAgainstBaseURL: false))
        XCTAssertEqual(link.path, "/new") // A draft: the link has no send or run parameter.
        XCTAssertEqual(Set(link.queryItems?.map(\.name) ?? []), ["q", "source"])
        let query = try XCTUnwrap(link.queryItems?.first { $0.name == "q" }?.value)
        XCTAssertTrue(query.contains("Проработай идею: почини отступ в HUD") && query.contains("Отступ в HUD съехал."))
    }

    func testModelFinishRecordingToolKeepsTheMicrophoneOff() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна на этом всё выключай запись")
        await waitUntil { h.calls.count == 1 }
        let result = try await XCTUnwrap(h.tool("finish_recording")).call("{}")
        XCTAssertTrue(result.hasPrefix("done:"))
        h.reply?.yield("Запись закончена."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertEqual(h.capture.starts, 0)
        XCTAssertFalse(h.capture.isRecording)

        // Headphones: the note with the request rolled over; the tool closes the one recording now.
        let open = VikHarness()
        defer { open.assistant.shutdown() }
        open.assistant.keepMicOpen = true
        open.send("Эй Алёна закончи запись")
        await waitUntil { open.calls.count == 1 }
        XCTAssertTrue(open.capture.isRecording)
        let closed = try await XCTUnwrap(open.tool("finish_recording")).call("{}")
        XCTAssertTrue(closed.hasPrefix("done:"))
        XCTAssertFalse(open.capture.isRecording)
        XCTAssertEqual(open.capture.stops, 1)
    }

    func testActionToolsRefuseInPrivateModeAndAfterTheExchange() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна скажи коду про отступ")
        await waitUntil { h.calls.count == 1 }
        let tools = h.tools
        h.privateMode = true
        for tool in tools where VikAction(rawValue: tool.name) != nil {
            let result = try await tool.call(#"{"task":"x"}"#)
            XCTAssertTrue(result.hasPrefix("error:"), tool.name)
        }
        h.privateMode = false
        h.assistant.cancel()
        for tool in tools where VikAction(rawValue: tool.name) != nil {
            let result = try await tool.call(#"{"task":"x"}"#)
            XCTAssertTrue(result.hasPrefix("error:"), tool.name)
        }
        XCTAssertTrue(h.opened.isEmpty)
        XCTAssertNil(h.assistant.secretaryOffer)
        XCTAssertEqual(h.secretaryRuns, 0)
    }

    /// A request to write into the document needs no second note: the spoken note that
    /// carries it is saved by capture and reaches the secretary as it is. Alyona only says so.
    func testDocumentRequestIsAnsweredFromTheSavedNoteWithoutAnyWriteTool() async throws {
        XCTAssertTrue(VikModelRequest.prompt.contains("# Просьба записать в документ"))
        XCTAssertTrue(VikModelRequest.prompt.contains("попадёт к секретарю как есть"))
        // A bare «скажи коду» after her own offer opens the draft she named (2026-12-09 log).
        XCTAssertTrue(VikModelRequest.prompt.contains("это и есть задача: сразу открой черновик с ней"))
        XCTAssertTrue(VikAction.openCodeDraft.summary.contains("that offered task is the task"))
        let h = VikHarness(document: "# Документ\n\n## Машина\n\nПусто.")
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна добавь в раздел про машину документы на машину")
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls[0].note, "Эй Алёна добавь в раздел про машину документы на машину")
        // Reads and the three approved actions only: nothing that writes a note or the document.
        let allowed: Set<String> = ["previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note",
                                    "document_outline", "document_find", "document_section", "document_blocks",
                                    "secretary_questions", "open_items"]
        XCTAssertEqual(Set(h.calls[0].tools), allowed.union(VikAction.allCases.map(\.rawValue)))
        XCTAssertEqual(h.capture.stops, 1) // The note with the request is closed and saved before she answers.
    }

    func testSecretaryDeclineAnswersWithoutModel() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.offerSecretary(pending: 5, bytes: 600_000)
        h.send("Эй Алёна нет")
        h.capture.finish(.success("Эй Алёна, нет."))
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(h.assistant.answer, "Хорошо, не запускаю.")
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.secretaryRuns, 0)
        XCTAssertNil(h.assistant.secretaryOffer)
    }

    func testLiveTextStabilityAloneNeverSubmits() {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Эй Алёна ответь"
        for _ in 0..<200 { h.assistant.tick() }
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertEqual(h.calls.count, 0)
        h.capture.liveText = "Эй Алёнка, привет"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
    }

    func testBareAddressDoesNotConsumeSilenceOrStopCapture() {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Эй Алёна"
        h.assistant.sendNow()
        XCTAssertFalse(h.assistant.silenceDetected())
        XCTAssertEqual(h.capture.stops, 0)
    }

    func testFailedFinalASRNeverSendsDraft() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.capture.stops == 1 }
        h.capture.finish(.failure(NSError(domain: "ASR", code: 1)))
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertTrue(h.assistant.errorMessage?.contains("не отправлен") == true)
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testFinalTextWithoutAddressNeverUsesPreviousDraft() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.capture.stops == 1 }
        h.capture.finish(.success("Эй Алёнка, привет"))
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testFinalASRDeadlineFailsAndLateSuccessCannotRestartRequest() async {
        let h = VikHarness(timeout: .milliseconds(30))
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.assistant.phase == .failed }
        XCTAssertTrue(h.assistant.errorMessage?.contains("вовремя") == true)
        h.capture.finish(.success("Эй Алёна поздний вопрос"))
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testCancelWhileWaitingDropsLateFinalText() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.capture.stops == 1 }
        h.assistant.cancel()
        h.capture.finish(.success("Эй Алёна поздний вопрос"))
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertEqual(h.assistant.phase, .idle)
    }

    func testUserStartBeforeScheduledCloseCannotStopTheNewNote() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        h.capture.userStart() // Before the assistant's close task gets the main actor.
        let newFile = h.capture.recordingURL
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertEqual(h.capture.recordingURL, newFile)
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testShortPauseAfterQuestionSendsWithoutWaitingForNoteSplit() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.quietAfterSpeech = (2, 7)
        h.capture.liveText = "Эй Алёна" // A bare address waits for the question.
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        h.capture.liveText = "Эй Алёна ответь"
        h.capture.quietAfterSpeech = (1, 7)
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        h.capture.quietAfterSpeech = (1.5, 7)
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .finishing)
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.capture.stops, 1)

        let open = VikHarness()
        defer { open.assistant.shutdown() }
        open.assistant.keepMicOpen = true
        open.capture.liveText = "Эй Алёна ответь"
        open.capture.quietAfterSpeech = (1.5, 3)
        open.assistant.tick()
        await waitUntil { open.calls.count == 1 }
        XCTAssertEqual(open.capture.stops, 0)
        XCTAssertTrue(open.capture.isRecording)
    }

    func testDirectOfferAndSpokenSend() async {
        XCTAssertTrue(VikAssistant.asksTheUser("Готово. Если хочешь, соберу таблицу."))
        XCTAssertTrue(VikAssistant.asksTheUser("Если скажешь «старт», я начну."))
        XCTAssertFalse(VikAssistant.asksTheUser("Если хочешь, отдохни."))
        XCTAssertFalse(VikRequest.endsWithOver("Запиши на приём."))
        XCTAssertFalse(VikRequest.endsWithOver("Слышишь? Приём сигнала плохой."))
        XCTAssertTrue(VikRequest.endsWithOver("Готово, приём"))
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.keepMicOpen = true
        h.assistant.pauseSeconds = 0
        h.capture.liveText = "Проверка. Прием."
        h.capture.quietAfterSpeech = nil
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
        h.capture.liveText = "Алёна, что дальше?"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        h.capture.liveText = "Алёна, что дальше? Прием."
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .finishing)
        h.assistant.tick()
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls.first?.query, "что дальше?")
        XCTAssertTrue(h.capture.isRecording)
    }

    func testSpokenSendWithoutQuietStillWaitsForFinalText() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.keepMicOpen = false
        h.capture.holdFinal = true
        h.capture.quietAfterSpeech = nil
        h.capture.liveText = "Алёна, напомни план. Приём?"
        h.assistant.tick()
        await waitUntil { h.capture.stops == 1 }
        XCTAssertTrue(h.calls.isEmpty)
        h.capture.finish(.success("Алёна, напомни план на вечер. Приём."))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls.first?.query, "напомни план на вечер.")
    }

    func testOpenMicrophoneRepliesWithoutClosingCapture() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.keepMicOpen = true
        h.capture.holdFinal = true
        h.capture.liveText = "Мысль. Эй Алёна где клиенты"
        XCTAssertFalse(h.assistant.silenceDetected(revision: 1)) // The host rolls the note itself.
        XCTAssertEqual(h.assistant.phase, .finishing)
        XCTAssertFalse(h.assistant.status.contains("Микрофон выключен"))
        h.capture.roll()
        h.capture.liveText = "Следующая мысль."
        h.assistant.tick()
        h.capture.finish(.success("Мысль. Эй Алёна где клиенты?"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls[0].query, "где клиенты?")
        h.capture.holdFinal = false
        await h.capture.send() // An ordinary send of the next note does not cut the reply.
        XCTAssertTrue(h.assistant.isResponding)
        h.reply?.yield("Спроси знакомых."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testOwnerCanInterruptBeforeLiveTextAndSendOneCorrection() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.keepMicOpen = true
        h.capture.ownerVoiceOnly = true
        h.send("Алёна, расскажи о маршруте")
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Можно ехать поездом. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        h.voice.isPlaying = true
        let staleIdle = h.voice.onIdle
        h.capture.isSpeech = true
        h.assistant.tick()
        XCTAssertTrue(h.voice.isPlaying)
        h.capture.ownerMatchedFile = h.capture.recordingURL
        h.assistant.tick()
        XCTAssertFalse(h.voice.isPlaying)
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertTrue(h.capture.isRecording)
        staleIdle?()
        XCTAssertEqual(h.calls.count, 1)
        h.capture.liveText = "Я пешком. Приём."
        h.assistant.tick()
        await waitUntil { h.calls.count == 2 }
        XCTAssertEqual(h.calls.last?.query, "Я пешком.")
        XCTAssertEqual(h.capture.stops, 0)
    }

    func testListeningCueRequiresFreshSpeechAndDoesNotSubmit() {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var now = Date()
        h.assistant.workClock = { now }
        h.assistant.keepMicOpen = true
        h.assistant.pauseSeconds = 0
        h.capture.liveText = "Алёна, " + String(repeating: "рассказываю про поездку ", count: 4)
        h.capture.isSpeech = true
        h.assistant.tick()
        now.addTimeInterval(13)
        h.assistant.tick()
        XCTAssertTrue(h.voice.lines.isEmpty)
        h.capture.isSpeech = false
        h.assistant.tick()
        now.addTimeInterval(0.3)
        h.assistant.tick()
        XCTAssertEqual(h.voice.lines, ["Угу."])
        h.voice.isPlaying = true
        h.capture.isSpeech = true
        h.assistant.tick()
        XCTAssertFalse(h.voice.isPlaying)
        h.capture.isSpeech = false
        h.assistant.tick()
        now.addTimeInterval(30)
        h.assistant.tick()
        XCTAssertEqual(h.voice.lines.count, 1)
        XCTAssertTrue(h.calls.isEmpty)
        XCTAssertEqual(h.assistant.phase, .listening)
    }

    func testOpenMicrophoneSendButtonStopWordAndNewAddress() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.keepMicOpen = true
        h.send("Эй Алёна расскажи длинно")
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.capture.stops, 0)
        h.reply?.yield("Первое предложение. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.capture.liveText = "Угу, понятно."
        h.assistant.tick()
        XCTAssertTrue(h.assistant.isResponding)
        h.capture.liveText = "Угу, понятно. Стоп."
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
        h.reply?.yield("Второе предложение. ")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(h.voice.lines.count, 1)

        h.capture.liveText = "Угу, понятно. Стоп. Эй Алёна а короче"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertFalse(h.assistant.silenceDetected(revision: 2))
        h.capture.roll()
        await waitUntil { h.calls.count == 2 }
        h.capture.liveText = "Эй Алёна другой вопрос" // Replaces the reply in flight.
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertEqual(h.assistant.request, "другой вопрос")
    }

    func testLateFinalOfOldNoteNeverInterruptsNewSpeech() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.capture.stops == 1 }
        h.capture.userStart()
        h.capture.liveText = "Новая мысль, которую нельзя прерывать."
        let newFile = h.capture.recordingURL
        h.capture.finish(.success("Эй Алёна старый вопрос"))
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertEqual(h.capture.recordingURL, newFile)
        XCTAssertEqual(h.capture.stops, 1)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testUserCaptureCommandStopsVoiceBeforeOpeningMicrophone() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.reply != nil }
        h.reply?.yield("Ответ. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.isPlaying = true
        h.capture.beforeMicrophone = { XCTAssertFalse(h.voice.isPlaying) }
        h.capture.userStart()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertTrue(h.capture.isRecording)
        h.reply?.yield("Поздняя часть."); h.reply?.finish()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.voice.lines, ["Ответ."])
    }

    func testExplicitStopAfterReplyBeforeQueuedResumeRevokesLease() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.reply != nil }
        h.reply?.yield("Ответ."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?() // Queues automatic start but doesn't execute it yet.
        h.capture.userStop() // Even a no-op Stop revokes that start.
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.capture.starts, 0)
        XCTAssertFalse(h.capture.isRecording)
    }

    func testManualStopWaitsForFinalTextWithoutAutomaticResume() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Эй Алёна ответь"
        h.capture.userStop()
        await waitUntil { h.reply != nil }
        h.reply?.yield("Ответ."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testOldVoiceCallbackCannotFinishANewerExchange() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.reply != nil }
        let oldIdle = h.voice.onIdle
        h.assistant.cancel()
        h.capture.userStart()
        h.reply = nil
        h.send("Эй Алёна новый вопрос")
        await waitUntil { h.reply != nil }
        h.reply?.yield("Новый ответ."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        oldIdle?()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.capture.starts, 0)
        XCTAssertTrue(h.assistant.isResponding)
        h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }
    }

    func testVoiceFailureKeepsTextAndDoesNotAutomaticallyResume() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.reply != nil }
        h.reply?.yield("Первое предложение. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onFailure?()
        h.reply?.yield("Остальное читается с экрана."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertTrue(h.assistant.answer.contains("Остальное"))
        XCTAssertTrue(h.assistant.errorMessage?.contains("озвучить") == true)
        XCTAssertEqual(h.voice.lines, ["Первое предложение."])
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testPrivateModeBeforeCloseAndWhileWaitingForFinalText() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.privateMode = true
        h.send()
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertEqual(h.capture.stops, 0)
        h.privateMode = false
        h.capture.userStart()
        h.capture.holdFinal = true
        h.send()
        await waitUntil { h.capture.stops == 1 }
        h.privateMode = true
        h.capture.finish(.success("Эй Алёна ответь"))
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testPrivateModeDuringStreamStopsVoiceAndNeverResumes() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send()
        await waitUntil { h.reply != nil }
        h.privateMode = true
        h.assistant.tick()
        h.reply?.yield("Нельзя читать."); h.reply?.finish()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertEqual(h.voice.lines, [])
        XCTAssertEqual(h.capture.starts, 0)
    }

    func testOversizeNoteIsReportedInsteadOfTruncated() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send(String(repeating: "я", count: 33_000) + " Эй Алёна ответь")
        await waitUntil { h.assistant.phase == .failed }
        XCTAssertTrue(h.assistant.errorMessage?.contains("длинная") == true)
        XCTAssertEqual(h.calls.count, 0)
    }

    func testReplyCitationsBecomeShortLinks() {
        let id = "F5A1E77D-8076-0C9E-F8F8-55482231A7D3"
        let text = VikReplyText.attributed("Метки [N:\(id)] и блок [b360], ещё [N:unknown].") {
            $0 == id ? "заметка 19:21" : nil
        }
        XCTAssertEqual(String(text.characters), "Метки заметка 19:21 и блок b360, ещё заметка.")
        let links = text.runs.compactMap(\.link?.absoluteString)
        XCTAssertEqual(links, ["wimm-hud://note/\(id)", "wimm-hud://doc/b360"])
    }

    func testDismissHidesFinishedReplyButKeepsSavedFile() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна с чего начать?")
        await waitUntil { h.reply != nil }
        h.assistant.dismiss()
        XCTAssertFalse(h.assistant.request.isEmpty, "a running reply is not dismissed")
        h.reply?.yield("Начни с малого.")
        h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        let saved = try XCTUnwrap(h.assistant.savedReply)
        h.voice.onStarted?(); h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        h.assistant.dismiss()
        XCTAssertTrue(h.assistant.request.isEmpty)
        XCTAssertTrue(h.assistant.answer.isEmpty)
        XCTAssertNil(h.assistant.savedReply)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
    }

    // MARK: Typed question (panel)

    func testTypedQuestionSendsOnlyTheTextAndLeavesRecordingOpen() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Мысль про Киль, без обращения."
        let recording = h.capture.recordingURL
        XCTAssertTrue(h.assistant.ask(text: "  где ключи?  "))
        XCTAssertTrue(h.assistant.isTextExchange)
        await waitUntil { h.calls.count == 1 }
        // Only the typed text stands in for the note.
        XCTAssertEqual(h.calls[0].query, "где ключи?")
        XCTAssertEqual(h.calls[0].note, "")
        XCTAssertFalse(h.calls[0].tools.contains("my_recent_replies"))
        h.reply?.yield("Ключи в куртке. ")
        h.reply?.finish()
        await waitUntil { h.assistant.phase == .idle }
        // Recording without headphones: the reply stays text, capture is untouched.
        XCTAssertTrue(h.voice.lines.isEmpty)
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertEqual(h.capture.starts, 0)
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertEqual(h.capture.recordingURL, recording)
        XCTAssertEqual(h.assistant.requestOrigin, .typed)
        XCTAssertNil(h.assistant.replySource)
        XCTAssertEqual(h.assistant.answer, "Ключи в куртке. ")
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertEqual(VikReplyLog.source(of: saved), VikReplyLog.typedSource)
        XCTAssertFalse(saved.contains("Мысль про Киль"))
        XCTAssertEqual(VikReplyLog.parse(saved)?.request, "где ключи?")

        let message = VikModelRequest.message(note: nil, context: "outline", query: "где ключи?")
        XCTAssertFalse(message.contains("<current_note>"))
        XCTAssertTrue(message.contains("<typed>") && message.contains("<question>\nгде ключи?\n</question>"))
    }

    func testNoteAfterHerQuestionIsTheAnswerWithoutTheName() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        h.assistant.workClock = { now }
        h.capture.isRecording = false
        XCTAssertTrue(h.assistant.ask(text: "что делать"))
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Ты уже звонил в кассу? Если да, скажи, чем кончилось. ")
        h.reply?.finish()
        await waitUntil { h.voice.lines.count == 2 }
        h.voice.onStarted?(); h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertNotNil(h.assistant.answerWait, "Her question is in the middle of the reply, not at its end")
        XCTAssertEqual(h.assistant.status, "Алёна ждёт ответа — можно без имени")

        // A minute later he turns recording on and answers without the name.
        now += 66
        h.capture.userStart()
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle, "Nothing is said yet")
        let said = "да звонил сказали подождать до следующей недели"
        h.capture.liveText = said
        h.capture.quietAfterSpeech = (2, 3)
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertNil(h.assistant.answerWait)
        XCTAssertEqual(h.capture.stops, 0, "He is telling, not asking: a question's short pause does not send it")
        h.capture.quietAfterSpeech = (VikAssistant.answerPauseSeconds, 3)
        h.assistant.tick()
        await waitUntil { h.calls.count == 2 }
        XCTAssertEqual(h.calls[1].query, said)
        XCTAssertEqual(h.calls[1].note, said, "The whole note is the answer")
        XCTAssertEqual(h.capture.stops, 1)
        h.reply?.yield("Тогда жди до понедельника. ")
        h.reply?.finish()
        await waitUntil { h.voice.lines.count == 3 }
        h.voice.onStarted?(); h.voice.onIdle?()
        await waitUntil { h.capture.starts == 1 }

        // One note only: this reply asked nothing, so the next note is an ordinary one.
        XCTAssertNil(h.assistant.answerWait)
        h.capture.liveText = "просто мысль"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertFalse(h.assistant.silenceDetected())
        XCTAssertEqual(h.calls.count, 2)
    }

    func testAnswerWindowExpiresAndSkipsWhatWasHeardBeforeSheFinished() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        h.assistant.workClock = { now }
        h.capture.isRecording = false
        func exchange(_ reply: String) async {
            let before = h.calls.count, spoken = h.voice.lines.count
            XCTAssertTrue(h.assistant.ask(text: "что делать"))
            await waitUntil { h.calls.count == before + 1 }
            h.reply?.yield(reply)
            h.reply?.finish()
            await waitUntil { h.voice.lines.count == spoken + 1 }
            h.voice.onStarted?(); h.voice.onIdle?()
            await waitUntil { h.assistant.phase == .idle }
        }
        await exchange("Полдень. ")
        XCTAssertNil(h.assistant.answerWait, "A reply that asks nothing waits for nothing")
        XCTAssertTrue(VikAssistant.asksTheUser("Удалось поговорить? [b12]"))
        XCTAssertFalse(VikAssistant.asksTheUser("Позвони в кассу [N:old-kiel]."))

        await exchange("Удалось поговорить? ")
        XCTAssertNotNil(h.assistant.answerWait)
        now += VikAssistant.answerWindow + 1
        h.capture.userStart()
        h.capture.liveText = "мысль через три минуты"
        h.assistant.tick()
        XCTAssertNil(h.assistant.answerWait)
        XCTAssertEqual(h.assistant.phase, .idle, "Too late to be an answer: an ordinary note")
        h.capture.userStop()

        // Open microphone: what the note held before she finished is not the answer; new speech is.
        h.assistant.keepMicOpen = true
        h.capture.userStart()
        h.capture.liveText = "бормотал пока она говорила"
        h.capture.quietAfterSpeech = (10, 1)
        await exchange("Если хочешь, соберу таблицу. ")
        XCTAssertEqual(h.assistant.answerWait?.heardText, "бормотал пока она говорила")
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertNotNil(h.assistant.answerWait)
        h.capture.liveText = "бормотал пока она говорила да удалось"
        h.capture.quietAfterSpeech = (1, 2)
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertEqual(h.assistant.request, "бормотал пока она говорила да удалось")
        h.assistant.cancel()

        // Her name in the note is an ordinary address, and private mode ends the wait.
        h.capture.userStart()
        h.capture.quietAfterSpeech = (10, 3)
        await exchange("Удалось поговорить? ")
        h.capture.quietAfterSpeech = (1, 4)
        h.capture.liveText = "Алёна, который час"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.request, "который час")
        XCTAssertNil(h.assistant.answerWait)
        h.assistant.cancel()
        h.capture.userStart()
        h.capture.quietAfterSpeech = (10, 5)
        await exchange("Удалось поговорить? ")
        XCTAssertNotNil(h.assistant.answerWait)
        h.privateMode = true
        h.assistant.tick()
        XCTAssertNil(h.assistant.answerWait)
    }

    func testTypingReadsAheadOnlyBrieflyAndNeverAsksTheModel() async {
        let now = Date()
        XCTAssertTrue(VikAssistant.typedPrefetchIsFresh(made: now.addingTimeInterval(-59), now: now))
        XCTAssertFalse(VikAssistant.typedPrefetchIsFresh(made: now.addingTimeInterval(-61), now: now))
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.typingStarted()
        h.privateMode = true
        h.assistant.typingStarted()
        h.privateMode = false
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertEqual(h.calls.count, 0) // Typing alone never reaches the model.
        XCTAssertTrue(h.assistant.ask(text: "что вчера?"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertTrue(h.capture.isRecording)
    }

    func testTypedQuestionIsRefusedInPrivateMode() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.privateMode = true
        XCTAssertTrue(h.assistant.ask(text: "что вчера?"))
        XCTAssertEqual(h.assistant.phase, .failed)
        XCTAssertEqual(h.assistant.errorMessage, "Алёна недоступна в приватном режиме.")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(h.calls.count, 0)
        XCTAssertNil(h.assistant.savedReply)

        // Private mode switched on mid-reply stops it the same way as a spoken one.
        h.privateMode = false
        XCTAssertTrue(h.assistant.ask(text: "что вчера?"))
        await waitUntil { h.calls.count == 1 }
        h.privateMode = true
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .failed)
        h.reply?.yield("Вчера ты…")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(h.assistant.answer.isEmpty)
        XCTAssertNil(h.assistant.savedReply)
    }

    func testTypedReplyIsSpokenOnlyWhileTheUserIsQuiet() async {
        // Microphone off: she reads the reply.
        let off = VikHarness()
        defer { off.assistant.shutdown() }
        off.capture.isRecording = false
        XCTAssertTrue(off.assistant.ask(text: "который час?"))
        await waitUntil { off.calls.count == 1 }
        off.reply?.yield("Четырнадцать ноль пять. ")
        off.reply?.finish()
        await waitUntil { off.voice.lines.count == 1 }
        XCTAssertEqual(off.assistant.phase, .thinking)
        off.voice.onStarted?()
        XCTAssertEqual(off.assistant.phase, .speaking)
        off.voice.onIdle?()
        await waitUntil { off.assistant.phase == .idle }
        XCTAssertEqual(off.capture.starts, 0, "a typed reply never opens the microphone")

        // Headphones while the user speaks: no voice over speech; text only.
        let talking = VikHarness()
        defer { talking.assistant.shutdown() }
        talking.assistant.keepMicOpen = true
        talking.capture.liveText = "Я говорю"
        talking.capture.quietAfterSpeech = (1, 1)
        XCTAssertTrue(talking.assistant.ask(text: "который час?"))
        await waitUntil { talking.calls.count == 1 }
        talking.reply?.yield("Встреча переносится на следующую пятницу, вот. ")
        await waitUntil { !talking.assistant.answer.isEmpty }
        talking.capture.quietAfterSpeech = (6, 1)
        talking.reply?.yield("Второе. ")
        talking.reply?.finish()
        await waitUntil { talking.assistant.phase == .idle }
        XCTAssertTrue(talking.voice.lines.isEmpty, "once muted, the rest of the reply stays text")
        XCTAssertEqual(talking.assistant.answer, "Встреча переносится на следующую пятницу, вот. Второе. ")

        // Headphones after a pause: spoken.
        let quiet = VikHarness()
        defer { quiet.assistant.shutdown() }
        quiet.assistant.keepMicOpen = true
        quiet.capture.liveText = "Я говорил"
        quiet.capture.quietAfterSpeech = (6, 1)
        XCTAssertTrue(quiet.assistant.ask(text: "который час?"))
        await waitUntil { quiet.calls.count == 1 }
        quiet.reply?.yield("Скоро обед. ")
        await waitUntil { quiet.voice.lines.count == 1 }
    }

    func testCaptureCommandsMuteButNeverCancelATypedReply() async {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        XCTAssertTrue(h.assistant.ask(text: "что дальше?"))
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Сначала письмо. ")
        await waitUntil { h.voice.lines.count == 1 }
        h.voice.onStarted?()
        h.capture.userStart()
        XCTAssertTrue(h.assistant.isResponding, "the typed reply survives a new recording")
        XCTAssertFalse(h.voice.isPlaying)
        h.assistant.tick()
        XCTAssertTrue(h.assistant.isResponding)
        h.reply?.yield("Потом звонок. ")
        h.reply?.finish()
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertEqual(h.voice.lines.count, 1, "nothing is spoken into the new note")
        XCTAssertEqual(h.assistant.answer, "Сначала письмо. Потом звонок. ")
        XCTAssertNotNil(h.assistant.savedReply)
        XCTAssertEqual(h.capture.stops, 0)
    }

    /// What can be said can be typed (user's decision 2026-12-02): the fixed phrases
    /// work with no model call, with or without her name in front.
    func testTypedFixedPhrasesRunLikeSpokenOnesAndYieldToSpeech() async throws {
        XCTAssertEqual(VikRequest.typedCommand("Алёна, запусти секретаря"), "запусти секретаря")
        XCTAssertEqual(VikRequest.typedCommand("что сказала Алёна вчера"), "что сказала Алёна вчера")
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.assistant.offerSecretary(pending: 5, bytes: 600_000)
        XCTAssertTrue(h.assistant.ask(text: "Алёна, запусти секретаря"))
        await waitUntil { h.secretaryRuns == 1 }
        XCTAssertNil(h.assistant.secretaryOffer)
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.assistant.ask(text: "задача для кода: тест"))
        await waitUntil { h.opened.count == 1 }
        XCTAssertTrue(h.calls.isEmpty, "fixed phrases call no model")
        let link = try XCTUnwrap(URLComponents(url: h.opened[0], resolvingAgainstBaseURL: false))
        XCTAssertEqual(link.path, "/new") // A draft: the link has no send or run parameter.
        let draft = try XCTUnwrap(link.queryItems?.first { $0.name == "q" }?.value)
        // Typed: no recognition caveat and no note file behind the task.
        XCTAssertTrue(draft.contains("набрана текстом") && draft.hasSuffix("тест"))
        XCTAssertFalse(draft.contains("Источник:") || draft.contains("на слух"))
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.assistant.ask(text: "идея"))
        await waitUntil { h.assistant.answer.contains("нет самой идеи") }
        XCTAssertEqual(h.opened.count, 1)
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.capture.isRecording)
        XCTAssertEqual(h.capture.stops, 0)

        // A spoken address replaces the typed reply; while listening, typing is refused.
        XCTAssertTrue(h.assistant.ask(text: "что дальше?"))
        await waitUntil { h.calls.count == 1 }
        h.capture.liveText = "Эй Алёна ответь"
        h.assistant.tick()
        XCTAssertEqual(h.assistant.phase, .listening)
        XCTAssertFalse(h.assistant.isTextExchange)
        XCTAssertFalse(h.assistant.ask(text: "ещё вопрос"))
        h.assistant.enabled = false
        XCTAssertFalse(h.assistant.ask(text: "ещё вопрос"))
    }

    func testCancelledStopCannotReportIntoAnotherExchange() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        XCTAssertTrue(h.assistant.ask(text: "выключи микрофон"))
        await waitUntil { h.calls.count == 1 }
        h.capture.onStopped = { [weak h] in h?.assistant.cancel() }
        let result = try await XCTUnwrap(h.tool("finish_recording")).call("{}")
        XCTAssertEqual(h.capture.stops, 1)
        XCTAssertEqual(result, "error: the exchange ended")
    }

    /// A typed request in free wording gets the same action tools as a spoken one.
    func testTypedQuestionGetsTheSameActionTools() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        XCTAssertTrue(h.assistant.ask(text: "попроси код починить отступ"))
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(Set(h.calls[0].tools.compactMap { VikAction(rawValue: $0) }), Set(VikAction.allCases))

        let offered = try await XCTUnwrap(h.tool("offer_secretary_pass")).call("{}")
        XCTAssertTrue(offered.hasPrefix("shown:"))
        XCTAssertNotNil(h.assistant.secretaryOffer)
        XCTAssertEqual(h.secretaryRuns, 0, "the pass still needs the button or a yes")

        let draft = try XCTUnwrap(h.tool("open_code_draft"))
        let opened = try await draft.call(#"{"task":"почини отступ в HUD"}"#)
        XCTAssertTrue(opened.contains("Открыла черновик"))
        let again = try await draft.call(#"{"task":"ещё одна"}"#)
        XCTAssertTrue(again.hasPrefix("error:"))
        XCTAssertEqual(h.opened.count, 1)

        let started = try await XCTUnwrap(h.tool("start_work_session")).call(#"{"task":"отступ"}"#)
        XCTAssertTrue(started.hasPrefix("started:"))
        XCTAssertEqual(h.assistant.workSession?.task, "отступ")
        let finished = try await XCTUnwrap(h.tool("finish_work_session")).call("{}")
        XCTAssertTrue(finished.hasPrefix("done:"))
        XCTAssertNil(h.assistant.workSession)

        // The typed request is no note: the recording under way is the one to close.
        XCTAssertTrue(h.capture.isRecording)
        let closed = try await XCTUnwrap(h.tool("finish_recording")).call("{}")
        XCTAssertTrue(closed.hasPrefix("done:"))
        XCTAssertFalse(h.capture.isRecording)
        XCTAssertEqual(h.capture.stops, 1)
        XCTAssertEqual(h.capture.starts, 0)

        h.reply?.yield("Готово."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertEqual(VikReplyLog.source(of: saved), VikReplyLog.typedSource)
        XCTAssertTrue(saved.contains("### open_code_draft") && saved.contains("### finish_recording"))

        // Private mode refuses a typed action like a spoken one.
        let p = VikHarness()
        defer { p.assistant.shutdown() }
        XCTAssertTrue(p.assistant.ask(text: "сделай секретарский проход"))
        await waitUntil { p.calls.count == 1 }
        p.privateMode = true
        let refused = try await XCTUnwrap(p.tool("offer_secretary_pass")).call("{}")
        XCTAssertTrue(refused.hasPrefix("error:"))
        XCTAssertNil(p.assistant.secretaryOffer)
    }

    func testReplyLogFeedListsTodaysExchangesWithTheirSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let files: [(String, Date, String)] = [
            ("a", now, "Recordings/x.m4a"),
            ("b", now, VikReplyLog.typedSource),
            ("c", now.addingTimeInterval(-3 * 86_400), "Recordings/old.m4a"),
        ]
        for (name, date, source) in files {
            let text = VikReplyLog.text(date: date, source: source, request: "вопрос \(name)", answer: "ответ",
                                        note: "", context: "")
            try Data(text.utf8).write(to: directory.appendingPathComponent("\(name).md"))
        }
        let feed = VikReplyLog.saved(on: now, directory: directory)
        XCTAssertEqual(feed.map(\.entry.request), ["вопрос a", "вопрос b"])
        XCTAssertEqual(feed.map(\.isTyped), [false, true])
    }

    func testHUDRendersVikReplyAtCompactAndExpandedSizes() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна с чего начать поиск клиентов?")
        await waitUntil { h.reply != nil }
        h.reply?.yield("Начни с двух знакомых клиентов: спроси, кому сейчас нужна твоя помощь. Это первый шаг на понедельник [D2].")
        h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onStarted?()
        for size in [CGSize(width: 360, height: 220), CGSize(width: 600, height: 320), CGSize(width: 360, height: 70)] {
            let view = ResponsiveHUDView(capture: CaptureSession(), recentNotes: RecentNotes(limit: 3),
                                         onOpenDocument: {}, vik: h.assistant)
            let host = NSHostingController(rootView: view)
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            window.setContentSize(size)
            window.orderFrontRegardless()
            for _ in 0..<4 { try await Task.sleep(for: .milliseconds(50)) }
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 2_000)
            if let dir = ProcessInfo.processInfo.environment["WIMM_SNAPSHOT_DIR"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("vik-hud-\(Int(size.width))x\(Int(size.height)).png"))
            }
            window.orderOut(nil)
        }
    }

    func testExplicitSettingsPersistAndPreviewRespectsRecordingMode() throws {
        let suiteName = "wimm.vik.settings.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let capture = VikTestCapture()
        let voice = VikTestVoice()
        let vik = VikAssistant(capture: capture, voice: voice, preferences: prefs)
        defer { vik.shutdown() }

        XCTAssertEqual(vik.pauseSeconds, VikAssistant.defaultPauseSeconds, accuracy: 0.001)
        XCTAssertEqual(vik.codeTaskFolder, "")

        vik.pauseSeconds = -2
        XCTAssertEqual(vik.pauseSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(prefs.object(forKey: VikAssistant.pauseKey) as? Double ?? -1, 0, accuracy: 0.001)

        vik.pauseSeconds = 2.5
        XCTAssertEqual(prefs.object(forKey: VikAssistant.pauseKey) as? Double ?? -1, 2.5, accuracy: 0.001)

        vik.codeTaskFolder = " /tmp/project "
        XCTAssertEqual(prefs.string(forKey: VikCodeTask.folderKey), "/tmp/project")
        vik.codeTaskFolder = "   "
        XCTAssertNil(prefs.string(forKey: VikCodeTask.folderKey))

        // Preview works when idle and mic is off.
        capture.isRecording = false
        XCTAssertTrue(vik.canPreviewVoice)
        vik.previewVoice("Тест")
        XCTAssertEqual(voice.lines, ["Тест"])

        // Preview is blocked while recording without headphones, allowed with headphones.
        capture.isRecording = true
        XCTAssertFalse(vik.canPreviewVoice)
        vik.previewVoice("Не должно звучать")
        XCTAssertEqual(voice.lines, ["Тест"])

        vik.keepMicOpen = true
        XCTAssertTrue(vik.canPreviewVoice)
        vik.previewVoice("В наушниках")
        XCTAssertEqual(voice.lines, ["Тест", "В наушниках"])
    }

    // MARK: Work together

    func testWorkSessionStartsAndEndsThroughTheModelActionsOfASpokenExchange() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        h.send("Эй Алёна сажусь за налоги побудь со мной")
        await waitUntil { h.calls.count == 1 }
        let start = try XCTUnwrap(h.tool("start_work_session"))
        let missing = try await start.call("{}")
        XCTAssertTrue(missing.hasPrefix("error:"))
        XCTAssertNil(h.assistant.workSession)
        let started = try await start.call(#"{"task":"налоги"}"#)
        XCTAssertTrue(started.hasPrefix("started:"))
        XCTAssertEqual(h.assistant.workSession?.task, "налоги")
        h.reply?.yield("Я рядом."); h.reply?.finish()
        await waitUntil { h.assistant.savedReply != nil }
        h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.assistant.status.hasPrefix("Вместе: налоги"))

        h.capture.userStart()
        h.send("Эй Алёна готово")
        await waitUntil { h.calls.count == 2 }
        let finish = try XCTUnwrap(h.tool("finish_work_session"))
        let done = try await finish.call("{}")
        XCTAssertTrue(done.hasPrefix("done:"))
        XCTAssertNil(h.assistant.workSession)
        let again = try await finish.call("{}")
        XCTAssertTrue(again.hasPrefix("error:"))
    }

    func testCheckInComesAfterFiveQuietMinutesMayStaySilentAndEndsAForgottenSession() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var notices: [String] = []
        h.assistant.workClock = { now }
        h.assistant.onNotice = { notices.append($0) }
        h.capture.isRecording = false
        h.assistant.startWorkSession(task: "налоги")
        now += 299
        h.assistant.tick()
        XCTAssertEqual(h.calls.count, 0, "nothing calls a model before five quiet minutes")

        now += 2
        h.assistant.tick()
        await waitUntil { h.calls.count == 1 }
        XCTAssertEqual(h.calls[0].note, "")
        XCTAssertFalse(h.calls[0].tools.contains("start_work_session"), "nobody asked: a check-in runs no actions")
        h.reply?.yield("Тиши"); h.reply?.yield("на.")
        h.reply?.finish()
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.voice.lines.isEmpty, "the word for nothing-to-say is never spoken")
        XCTAssertEqual(h.assistant.answer, "")
        XCTAssertNil(h.assistant.savedReply)
        h.assistant.tick()
        XCTAssertEqual(h.calls.count, 1, "the next one waits five more minutes")

        now += 301
        h.assistant.tick()
        await waitUntil { h.calls.count == 2 }
        h.reply?.yield("Как идёт справка? "); h.reply?.finish()
        await waitUntil { h.voice.lines == ["Как идёт справка?"] }
        h.voice.onStarted?(); h.voice.onIdle?()
        await waitUntil { h.assistant.phase == .idle }
        let saved = try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
        XCTAssertEqual(h.assistant.requestOrigin, .automatic)
        XCTAssertEqual(VikReplyLog.source(of: saved), VikWorkSession.checkInSource)
        XCTAssertEqual(h.capture.starts, 0, "a check-in never opens the microphone")
        XCTAssertNil(h.assistant.answerWait, "nobody asked: her nudge does not send the next note to the model")

        now += 301
        h.assistant.tick()
        await waitUntil { h.calls.count == 3 }
        h.reply?.finish()
        await waitUntil { h.assistant.phase == .idle }
        now += 301
        h.assistant.tick()
        XCTAssertEqual(h.calls.count, 3, "three check-ins with no speech after them: the session ends unpaid")
        XCTAssertNil(h.assistant.workSession)
        XCTAssertEqual(notices.count, 1)
    }

    func testSpeechResetsTheCheckInClockAndARecordingKeepsTheLineAsText() async throws {
        let h = VikHarness()
        defer { h.assistant.shutdown() }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var notices: [String] = []
        h.assistant.workClock = { now }
        h.assistant.onNotice = { notices.append($0) }
        h.assistant.startWorkSession(task: "налоги")
        now += 200
        h.capture.liveText = "Открыл форму"
        h.assistant.tick()
        now += 200
        h.assistant.tick()
        XCTAssertEqual(h.calls.count, 0, "he spoke 200 seconds ago")
        now += 101
        h.assistant.tick()
        await waitUntil { h.calls.count == 1 }
        h.reply?.yield("Как идёт форма?"); h.reply?.finish()
        await waitUntil { h.assistant.phase == .idle }
        XCTAssertTrue(h.voice.lines.isEmpty, "recording without headphones: her voice would land in the note")
        XCTAssertEqual(notices, ["Как идёт форма?"])
        XCTAssertEqual(h.capture.stops, 0)
        XCTAssertTrue(h.capture.isRecording)

        h.privateMode = true
        h.assistant.tick()
        XCTAssertNil(h.assistant.workSession, "private mode ends the session")
    }

    func testWorkSessionMessageAndSilentWord() {
        let began = Date(timeIntervalSince1970: 1_800_000_000)
        let session = VikWorkSession(task: "налоги", startedAt: began)
        let block = session.block(log: "10:00 [N:A] Открыл форму", now: began.addingTimeInterval(720))
        XCTAssertTrue(block.contains("Дело: налоги") && block.contains("прошло 12 мин.") && block.contains("Открыл форму"))
        let asked = VikModelRequest.message(note: "Алёна, что дальше?", context: "outline", query: "что дальше?", session: block)
        XCTAssertTrue(asked.contains("<work_session>") && asked.contains("<current_note>") && asked.contains("<question>"))
        let checkIn = VikModelRequest.message(note: nil, context: "outline", query: "Тишина 5 мин.", session: block, quiet: 300)
        XCTAssertTrue(checkIn.contains("<work_session>") && checkIn.contains("<check_in>") && checkIn.contains("5 мин."))
        XCTAssertFalse(checkIn.contains("<question>") || checkIn.contains("<typed>") || checkIn.contains("<current_note>"))
        XCTAssertFalse(VikModelRequest.message(note: nil, context: "", query: "вопрос").contains("<work_session>"))
        for silent in ["", " \n", "ТИШИНА", "Тишина.", "«тишина»"] { XCTAssertTrue(VikWorkSession.isSilent(silent), silent) }
        for said in ["Тишина в доме?", "Как идёт справка?"] { XCTAssertFalse(VikWorkSession.isSilent(said), said) }
        XCTAssertTrue(VikModelRequest.prompt.contains("start_work_session") && VikModelRequest.prompt.contains(VikWorkSession.silentReply))
        XCTAssertTrue(VikModelRequest.prompt.contains("что считаем готовым") && VikModelRequest.prompt.contains("что сделано и что осталось"))
        XCTAssertTrue(VikModelRequest.prompt.contains("Перед вызовом любого инструмента ничего не пиши"))
    }
}

@MainActor
private final class VikHarness {
    let capture = VikTestCapture()
    let voice = VikTestVoice()
    var assistant: VikAssistant!
    var privateMode = false
    var calls: [(query: String, note: String, tools: [String])] = []
    var tools: [GeminiChatStream.Tool] = []
    func tool(_ name: String) -> GeminiChatStream.Tool? { tools.first { $0.name == name } }
    var reply: AsyncThrowingStream<String, Error>.Continuation?
    var opened: [URL] = []
    var secretaryRuns = 0
    var secretaryRefusal: String?

    init(document: String = "", timeout: Duration = .seconds(20), acknowledgeAfter: Duration? = nil,
         reassureAfter: Duration? = nil, taskStore: VikTasks? = nil) {
        assistant = VikAssistant(capture: capture, voice: voice, document: { document },
                                 isPrivate: { [weak self] in self?.privateMode ?? true },
                                 finalizationTimeout: timeout,
                                 acknowledgeAfter: acknowledgeAfter,
                                 reassureAfter: reassureAfter,
                                 openCodeTask: { [weak self] in self?.opened.append($0); return true },
                                 runSecretary: { [weak self] in
            self?.secretaryRuns += 1
            return self?.secretaryRefusal
        },
                                 taskStore: taskStore,
                                 stream: { [weak self] query, note, tools in
            self?.calls.append((query, note, tools.map(\.name)))
            self?.tools = tools
            return AsyncThrowingStream { self?.reply = $0 }
        })
        capture.onAction = { [weak self] in self?.assistant.captureWillAct($0) }
        capture.onSendRequested = { [weak self] in self?.assistant.silenceDetected() ?? false }
        capture.onFinal = { [weak self] file, revision, result in
            self?.assistant.liveFinalized(file, revision: revision, result: result)
        }
    }

    func send(_ text: String = "Эй Алёна ответь") {
        capture.liveText = text
        assistant.tick()
        assistant.sendNow()
    }
}

@MainActor
private final class VikTestCapture: VikCapturing {
    var isSpeech = false
    var ownerVoiceOnly = false
    var ownerMatchedFile: URL?
    var isRecording = true
    var isBusy = false
    var isSending = false
    var actionRevision: UInt64 = 1
    var recordingURL: URL? = StoragePaths.baseDirectory().appendingPathComponent("\(UUID().uuidString).aac")
    var liveText = ""
    var quietAfterSpeech: (seconds: Double, revision: UInt64)?
    var openedByWake = false
    /// Every wish the assistant sent: true = listen for the name, false = microphone closed.
    var wakeWishes: [Bool] = []
    var wakeMatcher: (@MainActor (String) -> Bool)?
    func setWakeStandby(_ matcher: (@MainActor (String) -> Bool)?) {
        wakeMatcher = matcher
        if wakeWishes.last != (matcher != nil) { wakeWishes.append(matcher != nil) }
    }
    var starts = 0, stops = 0
    var holdFinal = false
    var onAction: ((CaptureSession.UserAction) -> Void)?
    var onFinal: ((URL, UInt64, Result<String, Error>) -> Void)?
    var onSendRequested: (() -> Bool)?
    var beforeMicrophone: (() -> Void)?
    private var pending: (URL, UInt64)?

    func userStart() {
        actionRevision += 1
        onAction?(.start)
        beforeMicrophone?()
        isRecording = true; liveText = ""
        recordingURL = StoragePaths.baseDirectory().appendingPathComponent("\(UUID().uuidString).aac")
    }

    func userStop() {
        actionRevision += 1
        onAction?(.stop)
        close()
    }

    func send() async {
        if onSendRequested?() == true { return }
        actionRevision += 1
        onAction?(.send)
        roll()
    }

    /// The note rolls over; the microphone stays open.
    func roll() {
        guard isRecording, let file = recordingURL else { return }
        pending = (file, actionRevision)
        let text = liveText
        liveText = ""
        recordingURL = StoragePaths.baseDirectory().appendingPathComponent("\(UUID().uuidString).aac")
        if !holdFinal { finish(.success(text)) }
    }

    var singleStarts = 0
    func startSingleNote() async {
        userStart()
        singleStarts += 1
        openedByWake = true
    }

    func start(ifUnchangedSince revision: UInt64) async {
        guard actionRevision == revision, !isRecording, !isBusy else { return }
        actionRevision += 1; starts += 1
        beforeMicrophone?()
        isRecording = true; liveText = ""
        recordingURL = StoragePaths.baseDirectory().appendingPathComponent("\(UUID().uuidString).aac")
    }

    var onStopped: (() -> Void)?
    func stop(ifUnchangedSince revision: UInt64, recordingURL file: URL, silenceRevision: UInt64?) async -> Bool {
        guard actionRevision == revision, recordingURL == file, isRecording else { return false }
        stops += 1
        close()
        onStopped?()
        return true
    }

    private func close() {
        guard isRecording, let file = recordingURL else { return }
        isRecording = false
        pending = (file, actionRevision)
        if !holdFinal { finish(.success(liveText)) }
    }

    func finish(_ result: Result<String, Error>) {
        guard let (file, revision) = pending else { return }
        pending = nil
        onFinal?(file, revision, result)
    }
}

@MainActor
private final class VikTestVoice: VikVoicePlaying {
    var onIdle: (() -> Void)?
    var onStarted: (() -> Void)?
    var onFailure: (() -> Void)?
    var onWords: ((VikSpokenWords.Window) -> Void)?
    var lines: [String] = []
    var prepares = 0
    var isPlaying = false
    func prepare() { prepares += 1 }
    func enqueue(_ text: String) { lines.append(text) }
    func stop() { isPlaying = false }
}

extension VikAssistantTests {
    func testRealCaptureFinalTextWithoutAddressFailsInsteadOfWaiting() async throws {
        let live = VikHeldASR()
        let capture = CaptureSession(sourceFactory: { VikNoMicrophone() }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        let assistant = VikAssistant(capture: capture, voice: VikTestVoice(), isPrivate: { false },
                                     stream: { _, _, _ in AsyncThrowingStream { $0.finish() } })
        capture.onUserAction = { assistant.captureWillAct($0) }
        capture.onLiveFinalized = { assistant.liveFinalized($0, revision: $1, result: $2) }
        defer {
            assistant.shutdown()
            capture.onUserAction = nil
            capture.onLiveFinalized = nil
            capture.finishForTermination()
        }
        await capture.start()
        await waitUntil { capture.liveText.contains("Эй Алёна") }
        await live.completeImmediately("Эвалёна торчас. Мелёна, который час?")
        assistant.tick()
        assistant.sendNow()
        await waitUntil { capture.phase == .idle }
        await waitUntil { assistant.phase != .finishing }
        XCTAssertEqual(assistant.phase, .failed)
    }

    func testRealCaptureWaitsForHeldFinalASRBeforeModelReceivesWholeNote() async throws {
        let live = VikHeldASR()
        let capture = CaptureSession(sourceFactory: { VikNoMicrophone() }, liveFactory: { live })
        capture.allowsNoteCardAnalysis = false
        let voice = VikTestVoice()
        var received: String?
        let assistant = VikAssistant(capture: capture, voice: voice, isPrivate: { false },
                                     stream: { query, note, _ in
            XCTAssertEqual(query, "полный вопрос с последней фразой?")
            received = note
            return AsyncThrowingStream { $0.yield("Ответ."); $0.finish() }
        })
        capture.onUserAction = { assistant.captureWillAct($0) }
        capture.onLiveFinalized = { assistant.liveFinalized($0, revision: $1, result: $2) }
        defer {
            assistant.shutdown()
            capture.onUserAction = nil
            capture.onLiveFinalized = nil
            capture.finishForTermination()
        }
        await capture.start()
        await waitUntil { capture.liveText.contains("Эй Алёна") }
        assistant.tick()
        assistant.sendNow()
        await waitUntil { capture.phase == .idle }
        for _ in 0..<200 {
            if await live.isFinishing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(received)
        XCTAssertEqual(assistant.phase, .finishing)
        await live.complete("Объяснение идеи до обращения. Эй Алёна полный вопрос с последней фразой?")
        await waitUntil { received != nil }
        XCTAssertTrue(received?.hasPrefix("Объяснение идеи до обращения.") == true)
        await waitUntil { assistant.savedReply != nil }
        XCTAssertFalse(capture.isRecording)
        assistant.cancel()
        voice.onIdle?()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(capture.isRecording)
    }
}

private struct VikNoMicrophone: LiveAudioSource {
    func requestAccess() async throws {}
    func start(bufferHandler: @escaping LiveAudioBufferHandler,
               completionHandler: @escaping LiveAudioCompletionHandler) throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }
    func stop() {}
}

private actor VikHeldASR: CaptureLiveTranscribing {
    private var completion: CheckedContinuation<String, Error>?
    var isFinishing: Bool { completion != nil }
    func prepare() async throws {}
    func append(_ samples: [Float]) {}
    func refresh() async throws -> String? { "Эй Алёна неполный вопрос" }
    private var immediate: String?
    func completeImmediately(_ text: String) { immediate = text }
    func finish() async throws -> String {
        if let immediate { return immediate }
        return try await withCheckedThrowingContinuation { completion = $0 }
    }
    func complete(_ text: String) {
        completion?.resume(returning: text)
        completion = nil
    }
}
