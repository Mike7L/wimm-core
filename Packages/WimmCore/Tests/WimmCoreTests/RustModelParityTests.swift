import Combine
import os
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// Invented exchanges only, no network.
///
/// Runs `Rust/crates/wimm-core/tests/model_streams.json` through both chat streams and the Rust core:
/// what they send, pass on, call, search for, log and fail with has to be what the Swift chats did
/// before the core decided it (`swift_model.json`; corrections are listed in `model_parity.rs`).
final class RustModelParityTests: XCTestCase {
    private struct Cases: Decodable { let cases: [Case] }

    struct Case: Decodable {
        struct Tool: Decodable { let name, description, parameters, result: String }
        /// `body` is the lines of the reply, joined with LF.
        struct Reply: Decodable { let status: Int; let body: [String] }
        let name, provider, model, system: String
        let messages: [[String]]
        let depth: String?
        let temperature: Double?
        let tools: [Tool]
        let search: Bool
        let runs: Int
        /// One for each request; the last answers all further ones.
        let replies: [Reply]
    }

    private static let origin = "RustModelParityTests"

    func testEveryExchangeGoesAsItWentBeforeTheCore() async throws {
        let functions = try builtCoreFunctions()
        let fixture = ["GEMINI_API_KEY", "GEMINI_API_KEYS", "ANTHROPIC_API_KEY"].map { ($0, "fixture-key-never-sent-to-network") }
            + [("WIMM_PRIVATE_MODE", "0")]
        let saved = fixture.map { ($0.0, ProcessInfo.processInfo.environment[$0.0]) }
        for (key, value) in fixture { setenv(key, value, 1) }
        // Without this setting the log takes no text.
        let logging = UserDefaults.standard.object(forKey: DefaultsKey.llmLoggingEnabled)
        UserDefaults.standard.set(true, forKey: DefaultsKey.llmLoggingEnabled)
        defer {
            for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
            UserDefaults.standard.set(logging, forKey: DefaultsKey.llmLoggingEnabled)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedModel.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Rust/crates/wimm-core/tests").standardizedFileURL
        let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: folder.appendingPathComponent("model_streams.json"))).cases
        let frozen = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("swift_model.json"))) as? [String: Any]
        let expected = try XCTUnwrap(frozen?["cases"] as? [String: [String: Any]])
        XCTAssertEqual(cases.count, expected.count)
        for item in cases {
            // A core of its own: what a model refused is remembered there.
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let core = try XCTUnwrap(RustCore(functions, base: base))
            let answer = try await Self.answer(item, core: core, session: session)
            let before = try XCTUnwrap(expected[item.name], item.name)
            for part in ["requests", "runs", "log"] {
                XCTAssertEqual(answer[part] as? NSArray, before[part] as? NSArray, "\(item.name): \(part)")
            }
        }
    }

    private static func answer(_ item: Case, core: RustCore, session: URLSession) async throws -> [String: Any] {
        ScriptedModel.state.withLock { $0 = .init(replies: item.replies) }
        let logs = OSAllocatedUnfairLock(initialState: [LLMLog]())
        let watching = LLMLogger.shared.logSubject.filter { $0.origin == origin }.sink { log in logs.withLock { $0.append(log) } }
        defer { watching.cancel() }
        var runs: [[String: Any]] = []
        for _ in 0..<item.runs {
            let calls = OSAllocatedUnfairLock(initialState: [[String]]())
            let queries = OSAllocatedUnfairLock(initialState: [[String]]())
            var pieces: [String] = []
            var run: [String: Any] = [:]
            do {
                for try await piece in try stream(item, core: core, session: session, calls: calls, queries: queries) { pieces.append(piece) }
            } catch {
                let error = error as NSError
                run["error"] = ["domain": error.domain, "code": error.code, "message": error.localizedDescription] as [String: Any]
            }
            run["pieces"] = pieces
            run["calls"] = try calls.withLock { $0 }.map { ["name": $0[0], "arguments": try json($0[1])] }
            run["queries"] = queries.withLock { $0 }
            runs.append(run)
        }
        let made = logs.withLock { $0 }
        let ids = made.filter(isRequest).map(\.correlationId)
        return ["runs": runs, "requests": try ScriptedModel.state.withLock { $0.bodies }.map { try JSONSerialization.jsonObject(with: $0) },
                "log": try made.map { try logged($0, ids: ids, isHistory: !item.tools.isEmpty) }]
    }

    private static func stream(_ item: Case, core: RustCore, session: URLSession, calls: OSAllocatedUnfairLock<[[String]]>,
                               queries: OSAllocatedUnfairLock<[[String]]>) throws -> AsyncThrowingStream<String, Error> {
        let messages = try item.messages.map {
            GeminiChatStream.Message(role: try XCTUnwrap(GeminiChatStream.Message.Role(rawValue: $0[0])), text: $0[1])
        }
        let tools = item.tools.map { tool in
            GeminiChatStream.Tool(name: tool.name, description: tool.description, parametersJSON: tool.parameters) { arguments in
                calls.withLock { $0.append([tool.name, arguments]) }
                return tool.result
            }
        }
        let search = item.search ? GeminiChatStream.WebSearch { found in queries.withLock { $0.append(found) } } : nil
        if item.provider == "claude" {
            let depths: [String: ClaudeChatStream.Effort] = ["least": .least, "low": .low, "medium": .medium, "default": .modelDefault]
            return ClaudeChatStream(model: item.model, operation: .conversation, origin: origin, core: core, session: session)
                .stream(system: item.system, messages: messages, effort: try item.depth.map { try XCTUnwrap(depths[$0]) } ?? .least,
                        tools: tools, webSearch: search)
        }
        let depths: [String: GeminiChatStream.Thinking] = ["minimal": .minimalLevel, "zero": .zeroBudget, "low": .lowLevel,
                                                           "medium": .mediumLevel, "default": .modelDefault]
        return GeminiChatStream(model: item.model, operation: .conversation, origin: origin, core: core,
                                transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
            .stream(system: item.system, messages: messages, temperature: item.temperature,
                    thinking: try item.depth.map { try XCTUnwrap(depths[$0]) }, tools: tools, webSearch: search)
    }

    private static func isRequest(_ log: LLMLog) -> Bool { log.response == nil && log.error == nil }

    /// One record of the event log, without times and what the logger adds itself.
    private static func logged(_ log: LLMLog, ids: [UUID], isHistory: Bool) throws -> [String: Any] {
        var attributes = log.attributes
        for key in ["selected_model", "selected_provider", "route", "origin_method", "operation", "total_ms"] { attributes[key] = nil }
        var record: [String: Any] = ["request": try XCTUnwrap(ids.firstIndex(of: log.correlationId))]
        if isRequest(log) { record["user"] = isHistory ? try json(log.user) : log.user }
        if attributes.removeValue(forKey: "first_text_ms") != nil { record["has_first_text"] = true }
        if !attributes.isEmpty { record["attributes"] = attributes }
        if let response = log.response { record["response"] = response }
        if let error = log.error { record["error"] = error }
        return record
    }

    /// Swift writes the keys of an object in any order.
    private static func json(_ text: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(text.utf8)) }
}

/// Answers each request with the next scripted reply and keeps what was sent.
private final class ScriptedModel: URLProtocol {
    struct State { var replies: [RustModelParityTests.Case.Reply] = []; var bodies: [Data] = [] }
    static let state = OSAllocatedUnfairLock(initialState: State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var sent = request.httpBody ?? Data()
        if let input = request.httpBodyStream {
            input.open()
            defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = input.read(&buffer, maxLength: buffer.count), count > 0 { sent.append(contentsOf: buffer.prefix(count)) }
        }
        let reply = Self.state.withLock { [sent] state in
            state.bodies.append(sent)
            return state.replies[min(state.bodies.count, state.replies.count) - 1]
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                                              headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.joined(separator: "\n").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
