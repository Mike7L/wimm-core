import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// The packet secretary through Anthropic's Messages API: one streamed, tool-free request.
final class ClaudeAPIExecutorTests: XCTestCase {
    private var root: URL!
    private var session: URLSession!
    private let table = PriceTable(version: "test", models: ["claude-haiku-5-5": ModelPrice(input: 1, output: 5)])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-api-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClaudeFixtureProtocol.self]
        session = URLSession(configuration: config)
        ClaudeFixtureProtocol.reset()
    }
    override func tearDown() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: root)
    }

    private func executor() -> ClaudeAPIExecutor {
        let table = table
        return ClaudeAPIExecutor(session: session, apiKey: "fixture-not-a-real-key", priceTable: { table })
    }
    private func request(_ prompt: String, model: String? = "claude-haiku-5-5", effort: String? = "medium") -> SecretaryExecutionRequest {
        var request = SecretaryExecutionRequest(workspaceRoot: root, runDirectory: root, prompt: prompt, kind: .pass,
            wimmCLI: "/usr/bin/true", budgetUSD: 1, model: model, timeout: 10, effort: effort)
        request.systemPrompt = "fixture policy"
        return request
    }

    func testCompleteReplyKeepsUsageAndCostAndSendsNoToolsOrSampling() async throws {
        ClaudeFixtureProtocol.set(reply: #"{"summary":"готово"}"#, stop: "end_turn")
        let result = try await executor().run(request("packet"), onEvent: { _ in })
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.finalText, #"{"summary":"готово"}"#)
        XCTAssertEqual(result.tokensIn, 1_000)
        XCTAssertEqual(result.tokensOut, 200)
        // 1000 input at $1/M + 200 output at $5/M.
        XCTAssertEqual(try XCTUnwrap(result.costUSD), 0.002, accuracy: 1e-9)
        XCTAssertEqual(result.model, "claude-haiku-5-5")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("request.json"))) as? [String: Any])
        XCTAssertEqual(saved["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(saved["stream"] as? Bool, true)
        XCTAssertEqual(saved["system"] as? String, "fixture policy")
        XCTAssertEqual((saved["output_config"] as? [String: String])?["effort"], "medium")
        for absent in ["tools", "temperature", "top_p", "top_k", "thinking"] { XCTAssertNil(saved[absent], absent) }
        // What was sent is what was saved.
        XCTAssertEqual(ClaudeFixtureProtocol.lastBody(), try Data(contentsOf: root.appendingPathComponent("request.json")))
        XCTAssertEqual(ClaudeFixtureProtocol.lastHeader("x-api-key"), "fixture-not-a-real-key")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("provider-response.sse").path))
    }

    func testCutOrRefusedReplyIsAnErrorThatKeepsItsUsage() async throws {
        for stop in ["max_tokens", "refusal"] {
            ClaudeFixtureProtocol.set(reply: #"{"summary":"обор"#, stop: stop)
            let result = try await executor().run(request("packet"), onEvent: { _ in })
            XCTAssertTrue(result.isError, stop)
            XCTAssertEqual(result.exitStatus, 1)
            XCTAssertEqual(result.tokensOut, 200, "a cut reply was still paid for")
            XCTAssertNotNil(result.error)
        }
    }

    func testUnpricedModelLeavesTheCostUnknown() async throws {
        ClaudeFixtureProtocol.set(reply: "{}", stop: "end_turn")
        let result = try await executor().run(request("packet", model: "claude-sonnet-5-5"), onEvent: { _ in })
        XCTAssertFalse(result.isError)
        XCTAssertNil(result.costUSD, "unknown is not zero")
        XCTAssertEqual(result.tokensIn, 1_000)
    }

    func testHTTPErrorThrowsWithTheProvidersMessage() async {
        ClaudeFixtureProtocol.set(status: 401, errorMessage: "invalid x-api-key")
        do {
            _ = try await executor().run(request("packet"), onEvent: { _ in })
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("invalid x-api-key"), error.localizedDescription)
        }
    }

    func testRefusesAnythingButAToolFreeClaudePacket() async {
        for bad in [request("p", model: "haiku"), request("p", model: "gemini-3.8-flash"), request("p", effort: "max")] {
            do { _ = try await executor().run(bad, onEvent: { _ in }); XCTFail("expected a refusal") } catch {}
        }
        var noSystem = request("p"); noSystem.systemPrompt = nil
        do { _ = try await executor().run(noSystem, onEvent: { _ in }); XCTFail("expected a refusal") } catch {}
        XCTAssertNil(ClaudeFixtureProtocol.lastBody(), "nothing was sent")
    }

    /// A whole packet: prepare, one paid request, the host's validation and bookkeeping.
    func testPacketIsAppliedAndRecordedUnderItsOwnExecutorName() async throws {
        for name in ["recordings", "docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let document = root.appendingPathComponent("docs/me.md")
        let store = AgentMarkStore(directory: root.appendingPathComponent("state"))
        try "# Документ\n\nСводка [S1].\n\n## Работа\n\n### Маяк\n\nСтарый факт: запуск 12 октября [S1].\n\n[S1]: ../recordings/n0.meta.json\n"
            .write(to: document, atomically: true, encoding: .utf8)
        try "Пиши только сказанное.".write(to: root.appendingPathComponent("secretary/protocol/packet.md"), atomically: true, encoding: .utf8)
        try "Пиши только сказанное.".write(to: root.appendingPathComponent(SecretaryPacket.editsPolicyPath), atomically: true, encoding: .utf8)
        try "## Открытые вопросы\n\nНет.\n".write(to: root.appendingPathComponent("secretary/review_queue.md"), atomically: true, encoding: .utf8)
        let files = (0..<2).map { root.appendingPathComponent("recordings/n\($0).txt") }
        var rows: [[String: Any]] = []
        for (i, file) in files.enumerated() {
            try "Заметка \(i): Маяк, экспорт Markdown пока только план.".write(to: file, atomically: true, encoding: .utf8)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { $0["recordingId"] = "n\(i)"; return true }
            rows.append(["source_id": "S\(i + 1)", "path": "../recordings/n\(i).meta.json", "note_file": "n\(i).txt", "status": "pending", "reason": "unread"])
        }
        try JSONSerialization.data(withJSONObject: ["sources": rows, "source_count": rows.count, "counts": ["pending": rows.count], "batches": []])
            .write(to: document.deletingPathExtension().appendingPathExtension("sources.json"))
        let library = RecallLibrary(files.enumerated().map { i, file in
            RecallNote(id: "n\(i)", date: Date(), kind: "text", title: nil, summary: nil, text: "cache", filePath: file.path, updated: Date())
        })
        let prepared = try await SecretaryPacketFiles.prepare(document: document,
            cli: URL(fileURLWithPath: "/unused-cli"), sourceKB: 64, library: library, marks: store)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared) as? [String: Any])
        let id = try XCTUnwrap(manifest["run_id"] as? String)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(manifest["input"] as? String)))) as? [String: Any])
        let section = try XCTUnwrap((input["outline"] as? [[String: String]])?.last { $0["title"] == "### Маяк" }?["id"])
        let reply = try JSONSerialization.data(withJSONObject: ["summary": "экспорт",
            "edits": [["operation": "insert_under_heading", "section": section, "text": "Экспорт Markdown пока только план [S2].", "sources": ["S2"]]],
            "done_no_additions": [["source": "S1", "reason": "повтор уже записанного"]]])
        ClaudeFixtureProtocol.set(reply: String(decoding: reply, as: UTF8.self), stop: "end_turn")

        let result = try await SecretaryPacketFiles.claudeAPI(runID: id, executor: executor(), commit: true,
            model: "claude-haiku-5-5", effort: nil, budgetUSD: 1, marks: store, priceTable: table, recordings: { files })
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        let validation = try XCTUnwrap(report["validation"] as? [String: Any])
        XCTAssertEqual(validation["committed"] as? Bool, true, String(decoding: result, as: UTF8.self))
        XCTAssertEqual(validation["findings"] as? [String], [])
        XCTAssertEqual(validation["used_sources"] as? [String], ["S2"])
        XCTAssertEqual(validation["reviewed_sources"] as? [String], ["S1"])
        XCTAssertEqual(try XCTUnwrap((validation["usage"] as? [String: Any])?["cost_usd"] as? Double), 0.002, accuracy: 1e-9)
        XCTAssertTrue(try String(contentsOf: document, encoding: .utf8).contains("Экспорт Markdown пока только план [S2]."))
        XCTAssertEqual(try store.mark(forFile: "n1.txt")?.status, .applied)
        let run = root.appendingPathComponent("secretary/runs/\(id)")
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: run.appendingPathComponent("run.json"))) as? [String: Any])
        XCTAssertEqual(record["executor"] as? String, "claude-api")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(ClaudeFixtureProtocol.lastBody())) as? [String: Any])
        XCTAssertNil(sent["output_config"], "no effort was asked for, so the model's own default stands")
        let user = try XCTUnwrap((sent["messages"] as? [[String: Any]])?.first?["content"] as? String)
        XCTAssertTrue(user.contains("экспорт Markdown пока только план"), "the packet carries the note text")
    }

    func testRequestOverTheBudgetIsNotSent() async throws {
        // Reuses the packet fixture of the test above only as far as `prepare`.
        for name in ["recordings", "docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let document = root.appendingPathComponent("docs/me.md")
        let store = AgentMarkStore(directory: root.appendingPathComponent("state"))
        try "# Документ\n\nТекст.\n".write(to: document, atomically: true, encoding: .utf8)
        try "Политика.".write(to: root.appendingPathComponent("secretary/protocol/packet.md"), atomically: true, encoding: .utf8)
        try "Политика.".write(to: root.appendingPathComponent(SecretaryPacket.editsPolicyPath), atomically: true, encoding: .utf8)
        let file = root.appendingPathComponent("recordings/n0.txt")
        try "Заметка про маяк.".write(to: file, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { $0["recordingId"] = "n0"; return true }
        try JSONSerialization.data(withJSONObject: ["sources": [["source_id": "S1", "path": "../recordings/n0.meta.json", "note_file": "n0.txt", "status": "pending", "reason": "unread"]],
            "source_count": 1, "counts": ["pending": 1], "batches": []]).write(to: document.deletingPathExtension().appendingPathExtension("sources.json"))
        let library = RecallLibrary([RecallNote(id: "n0", date: Date(), kind: "text", title: nil, summary: nil, text: "cache", filePath: file.path, updated: Date())])
        let prepared = try await SecretaryPacketFiles.prepare(document: document,
            cli: URL(fileURLWithPath: "/unused-cli"), sourceKB: 64, library: library, marks: store)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared) as? [String: Any])
        let id = try XCTUnwrap(manifest["run_id"] as? String)
        do {
            // 64 000 output tokens at $5/M alone are $0.32.
            _ = try await SecretaryPacketFiles.claudeAPI(runID: id, executor: executor(), commit: true,
                model: "claude-haiku-5-5", effort: nil, budgetUSD: 0.05, marks: store, priceTable: table, recordings: { [file] })
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not sent"), error.localizedDescription)
        }
        XCTAssertNil(ClaudeFixtureProtocol.lastBody(), "nothing was paid")
    }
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
