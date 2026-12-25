import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// What Swift does in a conversation that the core leads: the connection, the program, the key and the stop button.
/// What is asked and what is done with the answers is tested in Rust (`pass_parity`, `session_parity`, `comments_parity`).
final class SecretaryAskTests: XCTestCase {
    private var root: URL!
    private var store: AgentMarkStore!
    private var core: RustCore!
    private var session: URLSession!
    private var document: URL { root.appendingPathComponent("docs/me.md") }
    private var prices: URL { root.appendingPathComponent("prices.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ask-\(UUID().uuidString)")
        for name in ["docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        (store, core) = try makeLinkedLibrary(in: root)
        session = ClaudeFixtureProtocol.session()
        ClaudeFixtureProtocol.reset()
        try "# Документ\n\nСводка [S1].\n\n## Работа\n\n### Маяк\n\nСтарый факт: запуск 12 октября [S1].\n\n[S1]: ../recordings/n0.meta.json\n"
            .write(to: document, atomically: true, encoding: .utf8)
        for path in ["secretary/protocol/packet.md", "secretary/protocol/packet-edits.md"] {
            try "Пиши только сказанное.".write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try "## Открытые вопросы\n\nНет.\n".write(to: root.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(PriceTable(version: "test", models: ["claude-haiku-5-5": ModelPrice(input: 1, output: 5)])).write(to: prices)
        var rows: [[String: Any]] = []
        for i in 0..<2 {
            let file = root.appendingPathComponent("library/Recordings/n\(i).txt")
            try "Заметка \(i): Маяк, экспорт Markdown пока только план.".write(to: file, atomically: true, encoding: .utf8)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { $0["recordingId"] = "n\(i)"; return true }
            rows.append(["source_id": "S\(i + 1)", "path": "../recordings/n\(i).meta.json", "note_file": "n\(i).txt", "status": "pending", "reason": "unread"])
        }
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": rows.count, "counts": ["pending": rows.count], "batches": []])
            .write(to: SecretaryRegistry.url(document: document))
    }

    override func tearDown() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: root)
    }

    private func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }

    private func prepare() throws -> String {
        try XCTUnwrap(object(SecretaryPacketFiles.prepare(document: document, cli: URL(fileURLWithPath: "/unused-cli"), core: core, sourceKB: 64))["run_id"] as? String)
    }

    /// Through the Messages API, whose place `ClaudeFixtureProtocol` takes.
    private func api(budget: Double = 1) throws -> SecretaryAsk {
        var ask = SecretaryAsk(core: core, model: SecretaryModel(.claudeAPI, model: "claude-haiku-5-5", budgetUSD: budget, prices: prices))
        let session = try XCTUnwrap(session)
        ask.send = { await SecretaryAttempt.carryOut($0, $1, session: session, apiKey: "fixture-not-a-real-key", tell: $2, line: $3) }
        return ask
    }

    /// Both notes hold nothing new.
    private static let nothingNew = #"{"summary":"нового нет","edits":[],"done_no_additions":[{"source":"S1","reason":"повтор плана"},{"source":"S2","reason":"то же об экспорте"}],"unfinished":[],"questions":[]}"#

    // MARK: - Over HTTP

    func testASessionGoesOutOnceWithTheKeyAndIsApplied() async throws {
        ClaudeFixtureProtocol.set(reply: Self.nothingNew, stop: "end_turn")
        let run = try prepare()
        let data = try await api().session(run, send: true, commit: true)
        let report = try object(data)
        let validation = try XCTUnwrap(report["validation"] as? [String: Any])
        XCTAssertEqual(validation["committed"] as? Bool, true, "\(report)")
        // 1000 input at $1/M and 200 output at $5/M.
        XCTAssertEqual(try XCTUnwrap((validation["usage"] as? [String: Any])?["cost_usd"] as? Double), 0.002, accuracy: 1e-9)
        XCTAssertEqual(try store.mark(forFile: "n1.txt")?.status, .noise)
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 1)
        XCTAssertEqual(ClaudeFixtureProtocol.lastHeader("x-api-key"), "fixture-not-a-real-key")
        let sent = try object(XCTUnwrap(ClaudeFixtureProtocol.lastBody()))
        XCTAssertNil(sent["tools"])
        let user = try XCTUnwrap((sent["messages"] as? [[String: Any]])?.first?["content"] as? String)
        XCTAssertTrue(user.contains("экспорт Markdown пока только план"), "the packet carries the note text")
    }

    func testAPreviewAndARequestOverTheBudgetSendNothing() async throws {
        let run = try prepare()
        let preview = try await api().session(run, send: false, commit: false)
        XCTAssertEqual(try object(preview)["sent"] as? Bool, false)
        do {
            // The longest answer alone costs $0.32.
            _ = try await api(budget: 0.05).session(run, send: true, commit: true)
            XCTFail("expected a refusal")
        } catch { XCTAssertTrue(error.localizedDescription.contains("not sent"), error.localizedDescription) }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0)
    }

    func testAnHTTPErrorIsToldInTheProvidersWords() async throws {
        ClaudeFixtureProtocol.set(status: 401, errorMessage: "invalid x-api-key")
        let run = try prepare()
        do {
            _ = try await api().session(run, send: true, commit: true)
            XCTFail("expected an error")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        let attempt = try attemptFolder(run)
        let execution = try String(contentsOf: attempt.appendingPathComponent("execution.json"), encoding: .utf8)
        XCTAssertTrue(execution.contains("invalid x-api-key"), execution)
        XCTAssertEqual(try store.marks(), [:])
    }

    private func attemptFolder(_ run: String) throws -> URL {
        let folder = root.appendingPathComponent("secretary/runs/\(run)")
        let all = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        return try XCTUnwrap(all.first { $0.lastPathComponent == "execution.json" }, "\(all.map(\.path))").deletingLastPathComponent()
    }

    func testNothingGoesOutInPrivateModeOrAfterACancel() async throws {
        let run = try prepare(), ask = try api()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ask.session(run, send: true, commit: true)
        }
        do { _ = try await cancelled.value; XCTFail("expected a cancel") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0)
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        defer { unsetenv("WIMM_PRIVATE_MODE") }
        do { _ = try await ask.session(run, send: true, commit: true); XCTFail("expected a refusal") }
        catch { XCTAssertEqual(error as? SecretaryError, .privateMode) }
        XCTAssertEqual(ClaudeFixtureProtocol.requestCount(), 0)
        // Its workspace is free again.
        try SecretaryRunLock.acquire(in: root.appendingPathComponent("secretary/runs"), runID: "next").release()
    }

    #if os(macOS)
    // MARK: - As a program

    private func program(_ script: String) throws -> URL {
        let file = root.appendingPathComponent("agent")
        try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private func claude(_ script: String) throws -> SecretaryAsk {
        SecretaryAsk(core: core, model: SecretaryModel(.claudeCode, program: try program(script), model: "haiku", budgetUSD: 1, prices: prices))
    }

    private func result(_ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["type": "result", "subtype": "success", "is_error": false, "result": text, "total_cost_usd": 0.03,
            "num_turns": 1, "session_id": "s1", "usage": ["input_tokens": 10, "output_tokens": 5]]), as: UTF8.self)
    }

    func testAPassAsksAProgramAndTellsWhatItDid() async throws {
        try result(Self.nothingNew).write(to: root.appendingPathComponent("answer"), atomically: true, encoding: .utf8)
        let ask = try claude("cat > '\(root.path)/asked'\ncat '\(root.path)/answer'\n")
        let events = Heard<SecretaryEvent>(), started = Heard<URL>()
        let record = try await ask.pass(document: document, sourceKB: 64, onStart: { started.add($1) }, onEvent: { events.add($0) })
        XCTAssertEqual(record.outcome, .succeeded, "\(record)")
        XCTAssertEqual(record.kind, .pass)
        XCTAssertEqual(record.costUSD, 0.03)
        XCTAssertEqual(started.all.map(\.lastPathComponent), [record.id])
        XCTAssertEqual(SecretaryRunRecord.read(started.all[0]), record)
        XCTAssertTrue(events.all.contains { $0.message.hasPrefix("run \(record.id)") })
        XCTAssertTrue(events.all.contains { $0.message == "auth subscription" })
        XCTAssertTrue(events.all.contains { $0.message == "succeeded · $0.03" })
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("asked"), encoding: .utf8).contains("экспорт Markdown пока только план"))
        XCTAssertEqual(try store.mark(forFile: "n0.txt")?.status, .applied)
        // Its trail is whole, and nothing waits any more.
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        XCTAssertEqual(SecretaryRunLog.entry(id: record.id, in: workspace).problems, [])
        do { _ = try await ask.pass(document: document, sourceKB: 64); XCTFail("expected nothing to do") }
        catch { XCTAssertEqual(error as? SecretaryError, .nothingToDo) }
    }

    func testAPassPreviewStartsNothing() async throws {
        let text = try await claude("echo ran > '\(root.path)/asked'\n").passPreview(document: document, sourceKB: 64)
        XCTAssertTrue(text.hasPrefix("Packet: 2 complete sources"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("asked").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("secretary/runs").path), [])
    }

    func testACancelledPassStopsTheProgramAndSaysSo() async throws {
        let ask = try claude("cat > /dev/null\necho started > '\(root.path)/asked'\nexec sleep 60\n"), document = document
        let running = Task { try await ask.pass(document: document, sourceKB: 64) }
        let asked = root.appendingPathComponent("asked")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: asked.path) { try await Task.sleep(for: .milliseconds(50)) }
        let start = Date()
        running.cancel()
        let record = try await running.value
        XCTAssertEqual(record.outcome, .cancelled, "\(record)")
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertEqual(try store.marks(), [:])
    }

    private func comment() throws {
        try #"{"id":"c-1","kind":"comment","doc":"docs/me.md","author":"owner","at":"2026-12-20T10:00:00Z","text":"Когда?","quote":"Старый факт","heading":"Маяк"}"#
            .appending("\n").write(to: root.appendingPathComponent("secretary/threads.jsonl"), atomically: true, encoding: .utf8)
    }

    private static let cli = URL(fileURLWithPath: "/unused-cli")

    func testAnAgentAnswersTheCommentsInTheWorkspace() async throws {
        try comment()
        try result("Ответил.").write(to: root.appendingPathComponent("answer"), atomically: true, encoding: .utf8)
        var ask = try claude("""
            for last in "$@"; do :; done
            echo "$last" > '\(root.path)/last'
            run=$(sed -n 's|.*\\(secretary/runs/[^/]*\\)/task.md.*|\\1|p')
            cp "$run/mcp.json" '\(root.path)/servers'
            echo '{"id":"r-1","kind":"reply","doc":"docs/me.md","author":"secretary","at":"2026-12-20T11:00:00Z","reply_to":"c-1","text":"12 октября.","status":"answered"}' >> secretary/threads.jsonl
            echo '{"summary":"Ответил","threads":[{"id":"c-1","action":"answered"}]}' > "$run/result.json"
            cat '\(root.path)/answer'

            """)
        ask.cliCheck = { _ in [] }
        let events = Heard<SecretaryEvent>(), started = Heard<URL>()
        let record = try await ask.comments(document: document, cli: Self.cli, onStart: { started.add($1) }, onEvent: { events.add($0) })
        XCTAssertEqual(record.outcome, .succeeded, "\(record)")
        XCTAssertEqual(record.kind, .comments)
        XCTAssertEqual(record.threadIDs, ["c-1"])
        XCTAssertEqual(record.result?.summary, "Ответил")
        XCTAssertEqual(started.all.map { SecretaryRunRecord.read($0) }, [record])
        XCTAssertTrue(events.all.contains { $0.message == "succeeded · $0.03" })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("last"), encoding: .utf8), "mcp__wimm__secretary_review_document\n", "the allow list stands last")
        let servers = try object(Data(contentsOf: root.appendingPathComponent("servers")))
        let wimm = try XCTUnwrap((servers["mcpServers"] as? [String: Any])?["wimm"] as? [String: Any])
        XCTAssertEqual(wimm["command"] as? String, Self.cli.path)
        XCTAssertEqual((wimm["env"] as? [String: String])?["WIMM_MCP_TOOLS"], SecretaryCLICheck.tools.joined(separator: ","))
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        XCTAssertEqual(SecretaryRunLog.entry(id: record.id, in: workspace).problems, [])
        do { _ = try await ask.comments(document: document, cli: Self.cli); XCTFail("expected nothing to do") }
        catch { XCTAssertEqual(error as? SecretaryError, .nothingToDo) }
    }

    func testCommentsStartNobodyForAPreviewWithAnOldCLIOrInPrivateMode() async throws {
        try comment()
        var ask = try claude("echo ran > '\(root.path)/asked'\n")
        ask.cliCheck = { _ in ["get_note.full"] }
        let preview = try await ask.commentsPreview(document: document, cli: Self.cli, maxTurns: 7)
        XCTAssertTrue(preview.task.contains("`c-1`"), preview.task)
        XCTAssertTrue(preview.task.contains("/unused-cli comments list"))
        XCTAssertTrue(preview.command.contains("7"))
        do { _ = try await ask.comments(document: document, cli: Self.cli); XCTFail("expected a refusal") }
        catch { XCTAssertEqual(error as? SecretaryError, .wimmCLIStale(Self.cli.path, ["get_note.full"])) }
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        defer { unsetenv("WIMM_PRIVATE_MODE") }
        do { _ = try await ask.comments(document: document, cli: Self.cli); XCTFail("expected a refusal") }
        catch { XCTAssertEqual(error as? SecretaryError, .privateMode) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("asked").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("secretary/runs").path), [])
    }

    // MARK: - The program itself

    private func run(_ script: String, stdin: String = "", seconds: Double = 20) async throws -> (SecretaryProgram.Outcome, [String]) {
        let agent = SecretaryProgram(program: try program(script), arguments: [], directory: root, scratch: root, stdin: stdin, seconds: seconds)
        var lines: [String] = []
        let outcome = try await agent.run(environment: ["PATH": "/usr/bin:/bin"]) { lines.append($0) }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("stdin-") })
        return (outcome, lines)
    }

    /// U+2028 is allowed inside a JSON string, so it does not end a line of the stream; the last line may lack its end.
    func testALineEndsOnlyAtANewline() async throws {
        let (outcome, lines) = try await run("cat\nprintf 'last'\necho oops >&2\nexit 3\n", stdin: "one\u{2028}still one\n\ntwo\n")
        XCTAssertEqual(lines, ["one\u{2028}still one", "two", "last"], "an empty line says nothing")
        XCTAssertEqual(outcome.status, 3)
        XCTAssertEqual(outcome.stderr, "oops")
        XCTAssertFalse(outcome.isSignaled || outcome.isTimedOut)
        XCTAssertNil(outcome.broken)
    }

    func testAProgramThatIgnoresTheRequestToStopIsKilled() async throws {
        let (outcome, lines) = try await run("trap '' TERM\necho started\nwhile :; do :; done\n", seconds: 1)
        XCTAssertTrue(outcome.isSignaled && outcome.isTimedOut)
        XCTAssertEqual(lines, ["started"])
    }

    func testAProgramMayEndBeforeItHasReadALargePacket() async throws {
        let (outcome, lines) = try await run("echo early\n", stdin: String(repeating: "x", count: 2_000_000))
        XCTAssertEqual(outcome.status, 0)
        XCTAssertEqual(lines, ["early"])
    }

    func testALineThatCannotBeTakenStopsTheProgram() async throws {
        let agent = SecretaryProgram(program: try program("echo line\nexec sleep 60\n"), arguments: [], directory: root, scratch: root, stdin: "", seconds: 50)
        let start = Date()
        let outcome = try await agent.run(environment: ["PATH": "/usr/bin:/bin"]) { _ in throw NoteReadError(code: "bad_reply") }
        XCTAssertNotNil(outcome.broken)
        XCTAssertFalse(outcome.isTimedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
    }
    #endif
}

private final class Heard<Item: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    var all: [Item] { lock.withLock { items } }
    func add(_ item: Item) { lock.withLock { items.append(item) } }
}

/// Answers every request with one Messages API event stream (or an HTTP error).
final class ClaudeFixtureProtocol: URLProtocol {
    private struct State {
        var reply = "{}"; var stop = "end_turn"; var status = 200; var errorMessage = ""; var body: Data?; var headers: [String: String] = [:]
        /// Builds the reply from the user message of the request, when a test needs ids from the packet.
        var responder: (@Sendable (String) -> String)?
        var requests = 0
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()

    static func reset() { lock.withLock { state = State() } }
    static func set(reply: String, stop: String) { lock.withLock { state.reply = reply; state.stop = stop; state.status = 200 } }
    static func set(responder: @escaping @Sendable (String) -> String) { lock.withLock { state.responder = responder; state.stop = "end_turn"; state.status = 200 } }
    static func requestCount() -> Int { lock.withLock { state.requests } }
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClaudeFixtureProtocol.self]
        return URLSession(configuration: config)
    }
    static func set(status: Int, errorMessage: String) { lock.withLock { state.status = status; state.errorMessage = errorMessage } }
    static func lastBody() -> Data? { lock.withLock { state.body } }
    static func lastHeader(_ name: String) -> String? { lock.withLock { state.headers[name] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count))
            }
        }
        var state = Self.lock.withLock { () -> State in
            Self.state.body = body
            Self.state.headers = request.allHTTPHeaderFields ?? [:]
            Self.state.requests += 1
            return Self.state
        }
        if let responder = state.responder,
           let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
           let user = (sent["messages"] as? [[String: Any]])?.first?["content"] as? String {
            state.reply = responder(user)
        }
        func json(_ object: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
        let payload: String
        if state.status != 200 {
            payload = json(["type": "error", "error": ["type": "authentication_error", "message": state.errorMessage]])
        } else {
            // The reply arrives in two text pieces after an (empty) thinking block, as a real stream does.
            let half = state.reply.index(state.reply.startIndex, offsetBy: state.reply.count / 2)
            let events: [[String: Any]] = [
                ["type": "message_start", "message": ["usage": ["input_tokens": 1_000, "output_tokens": 1]]],
                ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
                ["type": "content_block_stop", "index": 0],
                ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
                ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": String(state.reply[..<half])]],
                ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": String(state.reply[half...])]],
                ["type": "content_block_stop", "index": 1],
                ["type": "message_delta", "delta": ["stop_reason": state.stop], "usage": ["output_tokens": 200]],
                ["type": "message_stop"],
            ]
            payload = events.map { "event: \($0["type"] as! String)\ndata: \(json($0))\n\n" }.joined()
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: state.status, httpVersion: nil,
            headerFields: ["Content-Type": state.status == 200 ? "text/event-stream" : "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
