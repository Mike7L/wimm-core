import XCTest
import os
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// Alyona's real question and reads, and `ClaudeChatStream`, with
/// Anthropic's Messages API replaced by a scripted event stream. Checks the wire
/// form a wrong guess would break only against the real service: headers, tool
/// definitions, thinking blocks sent back unchanged, tool results, search queries.
/// No network.
final class VikClaudeLoopTests: XCTestCase {
    private var saved: [String: String?] = [:]
    private var session: URLSession!
    private var core: RustCore!

    override func setUpWithError() throws {
        core = try builtCore()
        for key in ["ANTHROPIC_API_KEY", "CLAUDE_KEY", "WIMM_PRIVATE_MODE"] { saved[key] = ProcessInfo.processInfo.environment[key] }
        setenv("ANTHROPIC_API_KEY", "fixture-key-never-sent-to-network", 1)
        unsetenv("CLAUDE_KEY")
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedClaude.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session?.invalidateAndCancel(); session = nil
        core = nil
        ScriptedClaude.handler = nil
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        super.tearDown()
    }

    /// What a model refused is remembered per core, so one core serves a whole test.
    private func chat(_ model: String) -> ClaudeChatStream {
        ClaudeChatStream(model: model, operation: .conversation, origin: "VikClaudeLoopTests", core: core,
                         transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
    }

    func testSearchThenAnswerSendsThinkingBackUnchanged() async throws {
        let recordings = try openTestLibrary()
        try Data("Тётя Роза переехала в Киль весной.".utf8)
            .write(to: recordings.appendingPathComponent("Wimm_2026-09-27_10-00-00_AAAAAAAA.txt"))
        let source = recordings.appendingPathComponent("Wimm_2026-11-06_19-00-00_CCCCCCCC.txt")
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(source))
        let reader = try AlenaReader(core: RustCore.current, surface: .studio, document: .text("# Документ\n\n## Семья\n\nПусто."),
                                     note: source, asOf: asked.addingTimeInterval(5), search: false)
        let prompt = OSAllocatedUnfairLock(initialState: "")
        let step = OSAllocatedUnfairLock(initialState: 0)
        ScriptedClaude.handler = { request in
            let body = try ScriptedClaude.body(request)
            let history = try XCTUnwrap(body["messages"] as? [[String: Any]])
            switch step.withLock({ $0 += 1; return $0 }) {
            case 1:
                XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture-key-never-sent-to-network")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), LLMTransport.anthropicVersion)
                XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
                // Cached: the marker on the system block covers tools and prompt, the
                // top-level field follows the end of the conversation.
                let system = try XCTUnwrap(body["system"] as? [[String: Any]])
                XCTAssertEqual(system.count, 1)
                let text = try XCTUnwrap(system[0]["text"] as? String)
                XCTAssertTrue(text.contains("Алёна"))
                prompt.withLock { $0 = text }
                XCTAssertEqual((system[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
                XCTAssertEqual((body["cache_control"] as? [String: String])?["type"], "ephemeral")
                XCTAssertEqual(body["stream"] as? Bool, true)
                // The least thinking Sonnet 5.5 accepts; no sampling fields at all.
                XCTAssertEqual((body["thinking"] as? [String: String])?["type"], "between_tools")
                XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "low")
                XCTAssertNil(body["temperature"]); XCTAssertNil(body["tool_choice"])
                let declared = try XCTUnwrap(body["tools"] as? [[String: Any]])
                let search = try XCTUnwrap(declared.first { $0["name"] as? String == "search_notes" })
                XCTAssertEqual((search["input_schema"] as? [String: Any])?["type"] as? String, "object")
                XCTAssertTrue(declared.contains { $0["name"] as? String == "open_items" })
                XCTAssertEqual(history.count, 1)
                XCTAssertTrue((history[0]["content"] as? String)?.contains("<now>") == true)
                return ScriptedClaude.ok(try ScriptedClaude.sse([
                    ["type": "message_start", "message": ["usage": ["input_tokens": 100, "cache_read_input_tokens": 20]]],
                    ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]],
                    ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig-1"]],
                    ["type": "content_block_stop", "index": 0],
                    ["type": "content_block_start", "index": 1,
                     "content_block": ["type": "tool_use", "id": "toolu_1", "name": "search_notes", "input": [String: Any]()]],
                    ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{\"query\":"]],
                    ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "\"Роза Киль\"}"]],
                    ["type": "content_block_stop", "index": 1],
                    ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 30]],
                    ["type": "message_stop"],
                ]))
            default:
                XCTAssertEqual(history.count, 3)
                // Same prefix in the second round, and no marker written into the turns.
                XCTAssertEqual((body["system"] as? [[String: Any]])?.first?["text"] as? String, prompt.withLock { $0 })
                XCTAssertNotNil(body["cache_control"])
                XCTAssertTrue((history[0]["content"] as? String)?.contains("<now>") == true)
                let turn = try XCTUnwrap(history[1]["content"] as? [[String: Any]])
                XCTAssertEqual(history[1]["role"] as? String, "assistant")
                XCTAssertEqual(turn.first?["type"] as? String, "thinking")
                XCTAssertEqual(turn.first?["signature"] as? String, "sig-1", "A thinking block goes back as it came")
                XCTAssertEqual((turn.last?["input"] as? [String: String])?["query"], "Роза Киль")
                let results = try XCTUnwrap(history[2]["content"] as? [[String: Any]])
                XCTAssertEqual(history[2]["role"] as? String, "user")
                XCTAssertEqual(results.first?["type"] as? String, "tool_result")
                XCTAssertEqual(results.first?["tool_use_id"] as? String, "toolu_1")
                XCTAssertTrue((results.first?["content"] as? String)?.contains("Киль") == true)
                return ScriptedClaude.ok(try ScriptedClaude.sse([
                    ["type": "message_start", "message": ["usage": ["input_tokens": 200]]],
                    ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                    ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "В Киль, "]],
                    ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "весной [b1]."]],
                    ["type": "content_block_stop", "index": 0],
                    ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 12]],
                    ["type": "message_stop"],
                ]))
            }
        }
        let exchange = AlenaExchange(reader: reader, model: "claude-sonnet-5-5", origin: "VikClaudeLoopTests",
                                     transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
        var pieces: [String] = [], said: [String] = []
        for try await event in exchange.stream(
            AlenaQuestion("куда переехала тётя Роза?", input: .note("Алёна, куда переехала тётя Роза?"),
                          depth: ChatThinking.off.claudeEffort.rawValue), mayGoOn: { true }) {
            if case .text(let piece) = event { pieces.append(piece) }
            if case .say(let sentence) = event { said.append(sentence) }
        }
        XCTAssertEqual(pieces, ["В Киль, ", "весной [b1]."], "Text reaches the panel piece by piece")
        XCTAssertEqual(said, ["В Киль, весной."])
        XCTAssertEqual(step.withLock { $0 }, 2)
    }

    func testWebSearchIsDeclaredAndItsQueriesAreReported() async throws {
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        ScriptedClaude.handler = { request in
            let declared = try XCTUnwrap(try ScriptedClaude.body(request)["tools"] as? [[String: Any]])
            let search = try XCTUnwrap(declared.first { $0["name"] as? String == "web_search" })
            XCTAssertEqual(search["type"] as? String, "web_search_20250305")
            XCTAssertEqual(search["max_uses"] as? Int, 3)
            return ScriptedClaude.ok(try ScriptedClaude.sse([
                ["type": "content_block_start", "index": 0,
                 "content_block": ["type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": [String: Any]()]],
                ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": "{\"query\":\"курс евро\"}"]],
                ["type": "content_block_stop", "index": 0],
                ["type": "content_block_start", "index": 1,
                 "content_block": ["type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": [[String: Any]]()]],
                ["type": "content_block_stop", "index": 1],
                ["type": "content_block_start", "index": 2, "content_block": ["type": "text", "text": ""]],
                ["type": "content_block_delta", "index": 2, "delta": ["type": "text_delta", "text": "Нашла в интернете."]],
                ["type": "content_block_stop", "index": 2],
                ["type": "message_delta", "delta": ["stop_reason": "end_turn"],
                 "usage": ["output_tokens": 9, "server_tool_use": ["web_search_requests": 1]]],
            ]))
        }
        var answer = ""
        let tool = GeminiChatStream.Tool(name: "noop", description: "Nothing.", parametersJSON: "{\"type\":\"object\",\"properties\":{}}") { _ in "" }
        for try await piece in chat("claude-haiku-5-5").stream(
            system: "s", messages: [.init(role: .user, text: "какой курс евро?")], tools: [tool],
            webSearch: .init { made in queries.withLock { $0 += made } }) { answer += piece }
        XCTAssertEqual(answer, "Нашла в интернете.")
        XCTAssertEqual(queries.withLock { $0 }, ["курс евро"])
    }

    /// A model that rejects the thinking fields is asked again without them, in the same exchange.
    func testRefusedThinkingFieldsFallBackToAPlainRequest() async throws {
        let step = OSAllocatedUnfairLock(initialState: 0)
        ScriptedClaude.handler = { request in
            let body = try ScriptedClaude.body(request)
            if step.withLock({ $0 += 1; return $0 }) == 1 {
                XCTAssertNotNil(body["output_config"])
                return (400, Data("{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"output_config.effort is not supported for this model\"}}".utf8))
            }
            XCTAssertNil(body["output_config"]); XCTAssertNil(body["thinking"])
            return ScriptedClaude.ok(try ScriptedClaude.sse([
                ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Да."]],
                ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 2]],
            ]))
        }
        var answer = ""
        for try await piece in chat("claude-fixture-without-effort").stream(system: "s", messages: [.init(role: .user, text: "да?")]) { answer += piece }
        XCTAssertEqual(answer, "Да.")
        XCTAssertEqual(step.withLock { $0 }, 2)
    }

    /// A model that refuses the cache fields still answers, uncached, and is not asked again.
    func testRefusedCacheFieldsAreDroppedAndTheRequestIsRepeated() async throws {
        let step = OSAllocatedUnfairLock(initialState: 0)
        ScriptedClaude.handler = { request in
            let body = try ScriptedClaude.body(request)
            if step.withLock({ $0 += 1; return $0 }) == 1 {
                XCTAssertNotNil(body["cache_control"])
                return (400, Data("{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"cache_control: Extra inputs are not permitted\"}}".utf8))
            }
            XCTAssertNil(body["cache_control"])
            XCTAssertEqual(body["system"] as? String, "s")
            return ScriptedClaude.ok(try ScriptedClaude.sse([
                ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Да."]],
                ["type": "content_block_stop", "index": 0],
                ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 2]],
            ]))
        }
        for _ in 0..<2 {
            var answer = ""
            for try await piece in chat("claude-fixture-without-cache").stream(system: "s", messages: [.init(role: .user, text: "да?")]) { answer += piece }
            XCTAssertEqual(answer, "Да.")
        }
        XCTAssertEqual(step.withLock { $0 }, 3, "Refused once, then never sent again")
    }

    func testErrorStatusAndRefusalEndTheExchangeWithAMessage() async {
        ScriptedClaude.handler = { _ in
            (401, Data("{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}".utf8))
        }
        do {
            for try await _ in chat("claude-sonnet-5-5").stream(system: "s", messages: [.init(role: .user, text: "q")]) {}
            XCTFail("must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Claude HTTP 401: invalid x-api-key"), error.localizedDescription) }
        ScriptedClaude.handler = { _ in
            ScriptedClaude.ok(try ScriptedClaude.sse([["type": "message_delta", "delta": ["stop_reason": "refusal"], "usage": ["output_tokens": 0]]]))
        }
        do {
            for try await _ in chat("claude-sonnet-5-5").stream(system: "s", messages: [.init(role: .user, text: "q")]) {}
            XCTFail("must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("отказалась"), error.localizedDescription) }
    }

    func testPrivateModeAndAMissingKeyRefuseBeforeAnyRequest() async {
        ScriptedClaude.handler = { _ in XCTFail("no request may leave"); return (500, Data()) }
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        do {
            for try await _ in chat("claude-sonnet-5-5").stream(system: "s", messages: [.init(role: .user, text: "q")]) {}
            XCTFail("must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error)) }
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        // A subscription token pays for Claude Code only; it is not an API key.
        setenv("ANTHROPIC_API_KEY", "sk-ant-oat01-fixture", 1)
        XCTAssertNil(AnthropicKey.current())
        do {
            for try await _ in chat("claude-sonnet-5-5").stream(system: "s", messages: [.init(role: .user, text: "q")]) {}
            XCTFail("must refuse")
        } catch { XCTAssertTrue(error.localizedDescription.contains("No Anthropic API key"), error.localizedDescription) }
    }

    func testAlyonaAcceptsClaudeModelsAndTheOtherConversationDoesNot() {
        forgetModels()
        XCTAssertTrue(ModelSelection.setVikModel("claude-sonnet-5-5"))
        XCTAssertEqual(ModelSelection.vikModel, "claude-sonnet-5-5")
        XCTAssertFalse(ModelSelection.setConversationModel("claude-sonnet-5-5"), "«Ангел и Демон» stays on Gemini")
        XCTAssertEqual(ModelSelection.conversationModel, ModelSelection.defaultConversationModel)
        XCTAssertEqual(ChatModelName.display("claude-sonnet-5-5"), "Claude Sonnet 5.5")
        XCTAssertEqual(ChatModelName.display("claude-haiku-4-5-20251001"), "Claude Haiku 4.5")
        XCTAssertTrue(ChatModelName.quickList(current: "gemini-flash-latest", claude: true).contains("claude-haiku-5-5"))
        XCTAssertFalse(ChatModelName.quickList(current: "gemini-flash-latest").contains { ModelSelection.isClaudeModel($0) })
    }
}

extension XCTestCase {
    /// No model is chosen in this test; the earlier choice comes back after it.
    func forgetModels() {
        for store in [SharedUserDefaults.store, UserDefaults.standard] {
            for key in [DefaultsKey.conversationModel, DefaultsKey.vikModel] {
                let old = store.object(forKey: key)
                addTeardownBlock { if let old { store.set(old, forKey: key) } else { store.removeObject(forKey: key) } }
                store.removeObject(forKey: key)
            }
        }
    }
}

/// Answers every request of the session with a scripted status and body.
final class ScriptedClaude: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    private static let state = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    static var handler: Handler? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try XCTUnwrap(Self.handler)(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil,
                                                        headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}

    static func ok(_ data: Data) -> (Int, Data) { (200, data) }

    /// A whole reply of one text.
    static func text(_ text: String) throws -> (Int, Data) {
        ok(try sse([
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 2]],
            ["type": "message_stop"],
        ]))
    }

    /// A reply that calls one tool.
    static func call(_ name: String, _ arguments: String) throws -> (Int, Data) {
        ok(try sse([
            ["type": "content_block_start", "index": 0,
             "content_block": ["type": "tool_use", "id": "toolu_1", "name": name, "input": [String: Any]()]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": arguments]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 2]],
            ["type": "message_stop"],
        ]))
    }

    static func sse(_ events: [[String: Any]]) throws -> Data {
        var text = ""
        for event in events {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            text += "event: \(event["type"] as? String ?? "")\ndata: \(json)\n\n"
        }
        return Data(text.utf8)
    }

    static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let input = request.httpBodyStream {
            input.open(); defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true { let count = input.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(contentsOf: buffer.prefix(count)) }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
