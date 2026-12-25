import os
@testable import WimmDomain
import WimmInfrastructure
import XCTest
@testable import WimmStudio

/// `VikAssistant` with the real core on an invented library and a scripted Claude: what no scripted reply shows.
/// No network.
@MainActor
final class VikExchangeTests: XCTestCase {
    private var session: URLSession!
    private var recordings: URL!
    private nonisolated static let requests = OSAllocatedUnfairLock(initialState: 0)

    override func setUp() async throws {
        recordings = try openTestLibrary()
        forgetModels()
        XCTAssertTrue(ModelSelection.setVikModel("claude-sonnet-5-5"))
        for (key, value) in ["ANTHROPIC_API_KEY": "fixture-key-never-sent-to-network", "WIMM_PRIVATE_MODE": "0"] {
            let old = ProcessInfo.processInfo.environment[key]
            addTeardownBlock { if let old { setenv(key, old, 1) } else { unsetenv(key) } }
            setenv(key, value, 1)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedClaude.self]
        session = URLSession(configuration: config)
        Self.requests.withLock { $0 = 0 }
    }

    override func tearDown() async throws {
        session?.invalidateAndCancel(); session = nil
        ScriptedClaude.handler = nil
        Self.recorded.withLock { $0 = nil }
    }

    /// The model's replies in turn; one request more than that fails.
    private func script(_ replies: @escaping @Sendable (Int, [String: Any]) throws -> (Int, Data)) {
        ScriptedClaude.handler = { request in
            try replies(Self.requests.withLock { $0 += 1; return $0 }, ScriptedClaude.body(request))
        }
    }
    private var asked: Int { Self.requests.withLock { $0 } }

    private nonisolated static func tools(_ body: [String: Any]) -> [String] {
        (body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    private func savedText(_ h: VikHarness) throws -> String {
        try String(contentsOf: XCTUnwrap(h.assistant.savedReply), encoding: .utf8)
    }

    func testATypedQuestionReadsNotesAndTheDocumentSpeaksAndIsSavedWithWhatWasRead() async throws {
        try Data("Тётя Роза переехала в Киль весной.".utf8)
            .write(to: recordings.appendingPathComponent("Wimm_2026-01-02_10-00-00_AAAAAAAA.txt"))
        let document = StoragePaths.baseDirectory().appendingPathComponent("me.md")
        try Data("# Документ\n\n## Семья\n\nПусто.\n".utf8).write(to: document)
        script { n, body in
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            if n == 1 {
                XCTAssertTrue((messages[0]["content"] as? String)?.contains("## Семья") == true, "the outline goes with the question")
                XCTAssertTrue(Self.tools(body).contains("delegate_task"))
                return try ScriptedClaude.call("search_notes", #"{"query":"Роза Киль"}"#)
            }
            let result = (messages.last?["content"] as? [[String: Any]])?.first?["content"] as? String
            XCTAssertTrue(result?.contains("Киль") == true, result ?? "no result")
            return try ScriptedClaude.text("В Киль [b1]. Записать это?")
        }
        let h = VikHarness(documentFile: document, session: session)
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        h.capture.recordingURL = nil
        h.assistant.typingStarted()
        XCTAssertTrue(h.assistant.ask(text: "куда переехала тётя Роза?"))
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(h.assistant.answer, "В Киль [b1]. Записать это?")
        XCTAssertEqual(h.voice.lines, ["В Киль.", "Записать это?"], "references are not read aloud")
        let saved = try savedText(h)
        XCTAssertTrue(saved.contains("\nИсточник: текст\n") && saved.contains("**Запрос:** куда переехала тётя Роза?"))
        XCTAssertTrue(saved.contains("### search_notes"), "the saved exchange keeps what was read")
        h.voice.onStarted?(); h.voice.onIdle?()
        XCTAssertEqual(h.assistant.phase, .idle)
        XCTAssertNotNil(h.assistant.answerWait, "she asked, so the next note answers her")
    }

    func testAnActionIsSavedAndACheckInKnowsTheTaskAndRunsNone() async throws {
        script { n, body in
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            switch n {
            case 1: return try ScriptedClaude.call("start_work_session", #"{"task":"налоги"}"#)
            case 2:
                let result = (messages.last?["content"] as? [[String: Any]])?.first?["content"] as? String
                XCTAssertTrue(result?.hasPrefix("started:") == true, result ?? "no result")
                return try ScriptedClaude.text("Я рядом.")
            case 3:
                XCTAssertFalse(Self.tools(body).contains("start_work_session"), "nobody asked: a check-in runs no actions")
                XCTAssertTrue((messages[0]["content"] as? String)?.contains("налоги") == true)
                return try ScriptedClaude.text("Как идёт справка?")
            default: return try ScriptedClaude.text("Тишина.")
            }
        }
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        var now = Date()
        h.assistant.workClock = { now }
        h.send("Эй Алёна сажусь за налоги побудь со мной")
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(h.assistant.workSession?.task, "налоги")
        let spoken = try savedText(h)
        XCTAssertTrue(spoken.contains("### start_work_session"))
        XCTAssertTrue(spoken.contains("## Текущая заметка\n\nЭй Алёна сажусь за налоги побудь со мной"))
        h.capture.isRecording = false
        h.voice.onIdle?()
        h.capture.userStop()
        await waitUntil { h.assistant.phase == .idle }

        h.capture.isRecording = false
        now += 301
        h.assistant.tick()
        await waitUntil { self.asked == 3 && h.assistant.savedReply != nil }
        XCTAssertTrue(h.assistant.request.hasPrefix("Тишина"), h.assistant.request)
        XCTAssertTrue(try savedText(h).contains("\nИсточник: работа вместе\n"))
        XCTAssertEqual(h.voice.lines.last, "Как идёт справка?")
        h.voice.onStarted?(); h.voice.onIdle?()

        now += 301
        h.assistant.tick()
        await waitUntil { self.asked == 4 && h.assistant.phase == .idle }
        XCTAssertNil(h.assistant.savedReply, "nothing to say is not saved")
        XCTAssertEqual(h.assistant.answer, "")
        XCTAssertEqual(h.voice.lines.last, "Как идёт справка?")
    }

    func testOversizeNoteIsReportedInsteadOfTruncated() async {
        script { _, _ in XCTFail("nothing may be sent"); return (500, Data()) }
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.send(String(repeating: "я", count: 33_000) + " Эй Алёна ответь")
        await waitUntil { h.assistant.phase == .failed }
        XCTAssertTrue(h.assistant.errorMessage?.contains("длинная") == true, h.assistant.errorMessage ?? "")
        XCTAssertEqual(asked, 0)
    }

    /// Private mode that begins while the model asks for a read: what was read stays here.
    func testNothingIsSentAfterPrivateModeBegan() async {
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        script { [weak h] _, _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { h?.privateMode = true } }
            return try ScriptedClaude.call("open_items", "{}")
        }
        XCTAssertTrue(h.assistant.ask(text: "что открыто?"))
        await waitUntil { h.assistant.phase == .failed }
        XCTAssertEqual(h.assistant.errorMessage, "Алёна недоступна в приватном режиме.")
        XCTAssertEqual(asked, 1)
        XCTAssertNil(h.assistant.savedReply)
    }

    // MARK: What the core is asked, in order

    private typealias Recorded = (call: RustCore.Functions.Call, ops: [String])
    /// C functions keep no state of their own.
    private nonisolated static let recorded = OSAllocatedUnfairLock<Recorded?>(uncheckedState: nil)
    private var ops: [String] { Self.recorded.withLockUnchecked { $0?.ops ?? [] } }

    private func recordCalls() throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"])
        let real = try RustCore.Functions(library: URL(fileURLWithPath: path))
        Self.recorded.withLockUnchecked { $0 = (real.call, []) }
        let recording = RustCore.Functions(open: real.open, call: { core, request in
            let op = (try? JSONSerialization.jsonObject(with: Data(String(cString: request).utf8)) as? [String: Any])?["op"] as? String
            let call = VikExchangeTests.recorded.withLockUnchecked { state in
                state?.ops.append(op ?? "")
                return state?.call
            }
            return call?(core, request)
        }, free: real.free, close: real.close)
        RustCore.current = try XCTUnwrap(RustCore(recording, base: StoragePaths.baseDirectory()))
    }

    func testAnExchangeIsSavedAfterTheModelIsClosedAndBeforeTheReaderIs() async throws {
        try recordCalls()
        script { _, _ in try ScriptedClaude.text("Полдень.") }
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        XCTAssertTrue(h.assistant.ask(text: "который час?"))
        await waitUntil { self.ops.contains("alena_close") }
        let ends = ops.filter { ["alena_open", "alena_ask", "model_close", "alena_save", "alena_close"].contains($0) }
        XCTAssertEqual(ends.prefix(5), ["alena_open", "alena_ask", "model_close", "alena_save", "alena_close"])
    }

    func testAStoppedExchangeClosesItsReaderAndSavesNothing() async throws {
        try recordCalls()
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.capture.isRecording = false
        script { [weak h] _, _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { h?.assistant.cancel() } }
            return try ScriptedClaude.text("Поздно.")
        }
        XCTAssertTrue(h.assistant.ask(text: "который час?"))
        await waitUntil { self.ops.contains("alena_close") && self.ops.contains("model_close") }
        XCTAssertFalse(ops.contains("alena_save"))
        XCTAssertTrue(h.voice.lines.isEmpty)
        XCTAssertEqual(h.assistant.phase, .idle)
    }

    func testReadingAheadIsUsedOnceAndClosedWhenTheAddressIsGone() async throws {
        try recordCalls()
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Алёна, что вчера"
        h.assistant.tick()
        h.assistant.tick()
        await waitUntil { self.ops.contains("alena_preload") }
        XCTAssertEqual(ops.filter { $0 == "alena_open" }.count, 1)
        h.capture.liveText = "Просто мысль"
        h.assistant.tick()
        await waitUntil { self.ops.contains("alena_close") }

        script { _, _ in try ScriptedClaude.text("Ничего.") }
        h.capture.liveText = "Алёна, что вчера"
        h.assistant.tick()
        h.assistant.sendNow()
        await waitUntil { h.assistant.savedReply != nil }
        XCTAssertEqual(ops.filter { $0 == "alena_open" }.count, 2, "the question uses what was read at the address")
    }

    /// Ten times a second she looks at the live text: the same text is judged once.
    func testAnUnchangedLiveTextIsJudgedOnce() throws {
        try recordCalls()
        let h = VikHarness(session: session)
        defer { h.assistant.shutdown() }
        h.capture.liveText = "Обычная мысль."
        h.assistant.tick()
        let once = ops.count
        for _ in 0..<20 { h.assistant.tick() }
        XCTAssertEqual(ops.count, once)
    }
}
