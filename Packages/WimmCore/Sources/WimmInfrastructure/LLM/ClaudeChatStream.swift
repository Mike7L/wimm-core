import Foundation
import os

/// The owner's Anthropic API key: the environment first, then the key saved in
/// Studio (the same Keychain entry the Claude secretary uses in «API-ключ» mode).
/// A `claude setup-token` OAuth token pays for Claude Code only, not for the API,
/// so it is never returned.
public enum AnthropicKey {
    /// Keychain account (`APIKeySecureStore`); shared with `ClaudeAuth`.
    public static let keychainAccount = "Secretary.claudeKey"
    public static let environmentKeys = ["ANTHROPIC_API_KEY", "CLAUDE_KEY"]

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        for name in environmentKeys {
            if let value = usable(environment[name]) { return value }
        }
        // A test process never opens the Keychain.
        guard !APIKeySecureStore.isRunningTests() else { return nil }
        return usable(APIKeySecureStore.read(keychainAccount))
    }

    /// Where the key comes from, for the settings window; nil when there is none.
    public static var source: String? {
        let environment = ProcessInfo.processInfo.environment
        if let name = environmentKeys.first(where: { usable(environment[$0]) != nil }) { return "ключ берётся из \(name)" }
        guard !APIKeySecureStore.isRunningTests(), let saved = APIKeySecureStore.read(keychainAccount) else { return nil }
        return usable(saved) == nil ? nil : "ключ сохранён"
    }

    static func usable(_ raw: String?) -> String? {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty || value.hasPrefix("sk-ant-oat") ? nil : value
    }
}

/// A Claude conversation answered as a stream through the Messages API: the same
/// caller-owned tools, read budget and `AsyncThrowingStream` of text pieces as
/// `GeminiChatStream`, so a caller picks one by the model id. Built through
/// `LLMTransport`, so private mode refuses it, and logged with its `tokens_*`
/// usage like every other paid call. Raw HTTP: Anthropic ships no Swift SDK.
public struct ClaudeChatStream: Sendable {
    public typealias Message = GeminiChatStream.Message
    public typealias Tool = GeminiChatStream.Tool
    public typealias WebSearch = GeminiChatStream.WebSearch

    /// How much the model may think before it answers. `least` is for a voice:
    /// the lowest setting the model accepts.
    public enum Effort: String, Sendable { case least, low, medium, modelDefault }

    public let model: String
    private let operation: LLMOperation
    private let origin: String
    private let transport: LLMTransport
    private let session: URLSession

    public init(model: String, operation: LLMOperation, origin: String, transport: LLMTransport = .shared, session: URLSession = .shared) {
        self.model = model
        self.operation = operation
        self.origin = origin
        self.transport = transport
        self.session = session
    }

    /// Text pieces in order; finishing the stream means the answer is complete.
    public func stream(
        system: String, messages: [Message], timeout: TimeInterval = 90, effort: Effort = .least,
        tools: [Tool] = [], webSearch: WebSearch? = nil
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(system: system, messages: messages, timeout: timeout, effort: effort,
                                  tools: tools, webSearch: webSearch) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Room for the answer and for thinking, which counts toward the cap even when its text is not returned.
    static let maxTokens = 16_000
    /// Web searches one exchange may make; each is billed on top of tokens.
    public static let maxSearches = 3

    /// Models that answered 400 to the thinking or effort fields: asked without
    /// them from then on (in-memory; a relaunch learns it again).
    private static let plainDepth = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Models (or an organization) that refused the search tool.
    private static let searchRefused = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Models that answered 400 to the cache fields: asked without them from then on.
    private static let cacheRefused = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Prompt caching. Tools and the system prompt are the same in every round and every
    /// exchange, so the marker on the system block gives them one read point; the
    /// top-level field moves a second one to the end of the conversation, so a round
    /// after tool results reads everything the round before it sent. Neither touches
    /// the history: the markers live in the request, not in the turns.
    static let cacheControl: [String: String] = ["type": "ephemeral"]

    /// The request fields for a depth. Claude Sonnet 5.5 rejects `disabled` and
    /// turns thinking off with `between_tools`; Haiku 5.5 takes `disabled`; the
    /// others cannot switch it off, so low effort is the least they do.
    public static func depth(_ effort: Effort, model: String) -> (thinking: [String: Any]?, effort: String?) {
        let id = model.lowercased()
        switch effort {
        case .least:
            if id.hasPrefix("claude-sonnet-5-5") { return (["type": "between_tools"], "low") }
            if id.hasPrefix("claude-haiku-5-5") { return (["type": "disabled"], "low") }
            return (nil, "low")
        case .low: return (nil, "low")
        case .medium: return (nil, "medium")
        case .modelDefault: return (nil, nil)
        }
    }

    private func run(
        system: String, messages: [Message], timeout: TimeInterval, effort: Effort,
        tools: [Tool], webSearch: WebSearch?, yield: (String) -> Void
    ) async throws {
        var history: [[String: Any]] = messages.map {
            ["role": $0.role == .user ? "user" : "assistant", "content": $0.text]
        }
        let lastUser = messages.last(where: { $0.role == .user })?.text ?? ""
        let deadline = Date().addingTimeInterval(timeout)
        var calls = 0
        var text = GeminiChatStream.RoundText()
        for step in 0..<GeminiChatStream.maxRounds {
            try Task.checkCancellation()
            text.startRound()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw URLError(.timedOut) }
            // The last round, or one after the read budget is spent, may not call
            // tools: the model answers from what it has read.
            let final = step == GeminiChatStream.maxRounds - 1 || calls >= GeminiChatStream.maxCalls
            let result = try await round(system: system, history: history, lastUser: lastUser, timeout: remaining,
                                         effort: effort, tools: tools, allowCalls: !final,
                                         webSearch: webSearch != nil, yield: { yield(text.piece($0)) })
            if let webSearch {
                let queries = Self.searchQueries(in: result.blocks)
                if !queries.isEmpty { await webSearch.onQueries(queries) }
            }
            switch result.stopReason {
            case "refusal":
                throw Self.failure(3, "Модель отказалась отвечать на этот вопрос.")
            case "pause_turn":
                // A long server-side search turn: the same assistant turn goes back unchanged and resumes.
                history.append(["role": "assistant", "content": result.blocks])
                continue
            case "tool_use":
                break
            default:
                return
            }
            let requested = result.blocks.filter { $0["type"] as? String == "tool_use" }
            guard !requested.isEmpty else { return }
            guard !tools.isEmpty else { throw Self.failure(1, "Модель запросила недоступный инструмент чтения.") }
            guard !final else { throw Self.toolLimitError }
            // Every block goes back as it came, thinking blocks and their signatures included.
            history.append(["role": "assistant", "content": result.blocks.map { block -> [String: Any] in
                var sent = block
                sent.removeValue(forKey: Parser.invalidInput) // The parser's own mark, not an API field.
                return sent
            }])
            var results: [[String: Any]] = []
            for call in requested {
                try Task.checkCancellation()
                calls += 1
                let name = call["name"] as? String ?? ""
                var block: [String: Any] = ["type": "tool_result", "tool_use_id": call["id"] as? String ?? ""]
                if calls > GeminiChatStream.maxCalls {
                    // Every call still gets its result, so the history stays well formed.
                    block["content"] = "error: the read limit of this exchange is reached; answer from what you have already read and say what is missing"
                    block["is_error"] = true
                } else if call[Parser.invalidInput] as? Bool == true {
                    block["content"] = "error: the tool input was not valid JSON; call the tool again"
                    block["is_error"] = true
                } else if let tool = tools.first(where: { $0.name == name }) {
                    let args = try JSONSerialization.data(withJSONObject: call["input"] as? [String: Any] ?? [:])
                    block["content"] = try await tool.call(String(decoding: args, as: UTF8.self))
                } else {
                    // Never executed; the model can correct itself (a misspelled name).
                    block["content"] = "error: no tool named \(name); available: \(tools.map(\.name).joined(separator: ", "))"
                    block["is_error"] = true
                }
                try Task.checkCancellation()
                // The transport checks again before the next cloud request.
                try PrivateMode.checkCloudEgress(provider: "anthropic")
                results.append(block)
            }
            // All results of one assistant turn travel in one user message.
            history.append(["role": "user", "content": results])
        }
        throw Self.toolLimitError
    }

    private static func failure(_ code: Int, _ text: String) -> NSError {
        NSError(domain: "ClaudeChatStream", code: code, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private static var toolLimitError: NSError { failure(2, "Достигнут предел чтения контекста. Уточни вопрос.") }

    /// The queries of the server-side searches among a response's blocks.
    static func searchQueries(in blocks: [[String: Any]]) -> [String] {
        blocks.filter { $0["type"] as? String == "server_tool_use" && $0["name"] as? String == "web_search" }
            .compactMap { ($0["input"] as? [String: Any])?["query"] as? String }
    }

    /// History for the event log without the opaque payloads that only the API reads.
    static func loggable(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            var copy: [String: Any] = [:]
            for (key, inner) in object where !["encrypted_content", "encrypted_index", "signature", "data"].contains(key) {
                copy[key] = loggable(inner)
            }
            return copy
        }
        if let list = value as? [Any] { return list.map(loggable) }
        return value
    }

    struct RoundResult {
        let blocks: [[String: Any]]
        let stopReason: String
    }

    private func round(
        system: String, history: [[String: Any]], lastUser: String, timeout: TimeInterval, effort: Effort,
        tools: [Tool], allowCalls: Bool, webSearch: Bool, yield: (String) -> Void
    ) async throws -> RoundResult {
        let searching = webSearch && !Self.searchRefused.withLock { $0.contains(model) }
        let plain = Self.plainDepth.withLock { $0.contains(model) }
        let cached = !Self.cacheRefused.withLock { $0.contains(model) }
        var request = try transport.makeAnthropicRequest(timeout: timeout)
        var body: [String: Any] = [
            "model": model, "max_tokens": Self.maxTokens, "stream": true,
            "system": system, "messages": history,
        ]
        if cached {
            body["system"] = [["type": "text", "text": system, "cache_control": Self.cacheControl]]
            body["cache_control"] = Self.cacheControl
        }
        if !plain {
            let depth = Self.depth(effort, model: model)
            if let thinking = depth.thinking { body["thinking"] = thinking }
            if let level = depth.effort { body["output_config"] = ["effort": level] }
        }
        var declared: [[String: Any]] = try tools.map { tool in
            ["name": tool.name, "description": tool.description,
             "input_schema": try JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8))]
        }
        if searching {
            // The basic tool: the model calls the search directly, one query per call,
            // and the query it wrote is in the `server_tool_use` block.
            declared.append(["type": "web_search_20250305", "name": "web_search", "max_uses": Self.maxSearches])
        }
        if !declared.isEmpty {
            // The history holds tool calls, so the definitions stay; `none` forbids new ones.
            body["tools"] = declared
            if !allowCalls { body["tool_choice"] = ["type": "none"] }
        }
        try Task.checkCancellation()
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let loggedUser = tools.isEmpty ? lastUser
            : String(decoding: try JSONSerialization.data(withJSONObject: Self.loggable(history)), as: UTF8.self)
        var attributes = ["operation": operation.rawValue]
        let cid = LLMLogger.shared.logRequest(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                              system: system, user: loggedUser, isStreaming: true)
        let started = Date()
        var firstPiece: Date?
        var answer = ""
        var parser = Parser()
        do {
            let (lines, response) = try await LLMTransport.stream(request, provider: "anthropic", session: session)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var text = ""
                for try await line in lines { text += line + "\n" }
                let message = Self.errorMessage(in: text)
                let lowered = message.lowercased()
                if http.statusCode == 400, !plain, lowered.contains("thinking") || lowered.contains("effort") {
                    logRefusal("thinking or effort not accepted", message, system: system, user: loggedUser, cid: cid)
                    Self.plainDepth.withLock { _ = $0.insert(model) }
                    return try await round(system: system, history: history, lastUser: lastUser, timeout: timeout,
                                           effort: effort, tools: tools, allowCalls: allowCalls, webSearch: webSearch, yield: yield)
                }
                if http.statusCode == 400, cached, lowered.contains("cache_control") {
                    // Never a reason to lose the answer: the same request goes again uncached.
                    logRefusal("cache_control not accepted", message, system: system, user: loggedUser, cid: cid)
                    Self.cacheRefused.withLock { _ = $0.insert(model) }
                    return try await round(system: system, history: history, lastUser: lastUser, timeout: timeout,
                                           effort: effort, tools: tools, allowCalls: allowCalls, webSearch: webSearch, yield: yield)
                }
                if http.statusCode == 400, searching, lowered.contains("web search") || lowered.contains("web_search") {
                    // Switched off for the organization, or a model without it: she still answers without search.
                    logRefusal("web search not accepted", message, system: system, user: loggedUser, cid: cid)
                    Self.searchRefused.withLock { _ = $0.insert(model) }
                    return try await round(system: system, history: history, lastUser: lastUser, timeout: timeout,
                                           effort: effort, tools: tools, allowCalls: allowCalls, webSearch: false, yield: yield)
                }
                throw NSError(domain: ErrorDomain.badStatus, code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Claude HTTP \(http.statusCode): \(message.prefix(400))"])
            }
            for try await line in lines {
                guard line.hasPrefix("data:") else { continue }
                try Task.checkCancellation()
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
                if let piece = try parser.consume(event), !piece.isEmpty {
                    if firstPiece == nil { firstPiece = Date() }
                    answer += piece
                    yield(piece)
                }
            }
        } catch {
            // A cancelled turn was still paid for up to here; its usage is unknown, not zero.
            LLMLogger.shared.logResponse(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                         system: system, user: loggedUser, response: answer.isEmpty ? nil : answer,
                                         error: error.localizedDescription, isStreaming: true, correlationId: cid)
            throw error
        }
        let blocks = parser.blocks()
        attributes["tool_calls"] = String(blocks.filter { $0["type"] as? String == "tool_use" }.count)
        attributes["effort"] = plain ? "plain" : effort.rawValue
        attributes["stop_reason"] = parser.stopReason
        attributes["total_ms"] = String(Int(Date().timeIntervalSince(started) * 1000))
        // Time to the first text is what a listener waits for.
        if let firstPiece { attributes["first_text_ms"] = String(Int(firstPiece.timeIntervalSince(started) * 1000)) }
        // Billed per search on top of tokens; not a token counter.
        if parser.searches > 0 { attributes["web_search_queries"] = String(parser.searches) }
        if let usage = parser.usage { attributes.merge(usage.logAttributes) { _, new in new } }
        LLMLogger.shared.logResponse(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                     system: system, user: loggedUser, response: answer, isStreaming: true, correlationId: cid)
        return RoundResult(blocks: blocks, stopReason: parser.stopReason)
    }

    private func logRefusal(_ what: String, _ message: String, system: String, user: String, cid: UUID) {
        LLMLogger.shared.logResponse(model: model, provider: "anthropic", origin: origin,
                                     attributes: ["operation": operation.rawValue], system: system, user: user,
                                     response: nil, error: "HTTP 400 (\(what)): \(message.prefix(300))",
                                     isStreaming: true, correlationId: cid)
    }

    /// `{"type":"error","error":{"type":…,"message":…}}`, else the raw body.
    static func errorMessage(in body: String) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
              let error = object["error"] as? [String: Any], let message = error["message"] as? String else {
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }

    /// Rebuilds the assistant turn from the event stream. Every block is kept as
    /// the API sent it (thinking with its signature, search results with their
    /// encrypted content), because the next request must send the turn back unchanged.
    struct Parser {
        static let invalidInput = "invalid_input"
        private var open: [Int: [String: Any]] = [:]
        private var inputs: [Int: String] = [:]
        private(set) var stopReason = ""
        private(set) var searches = 0
        private var input: Int?
        private var cacheRead: Int?
        private var cacheWrite: Int?
        private var output: Int?

        /// Text to pass on, when the event carries any.
        mutating func consume(_ event: [String: Any]) throws -> String? {
            switch event["type"] as? String {
            case "message_start":
                meter((event["message"] as? [String: Any])?["usage"] as? [String: Any])
            case "content_block_start":
                guard let index = event["index"] as? Int, let block = event["content_block"] as? [String: Any] else { return nil }
                open[index] = block
                if ["tool_use", "server_tool_use"].contains(block["type"] as? String) { inputs[index] = "" }
            case "content_block_delta":
                guard let index = event["index"] as? Int, let delta = event["delta"] as? [String: Any],
                      var block = open[index] else { return nil }
                defer { open[index] = block }
                switch delta["type"] as? String {
                case "text_delta":
                    let text = delta["text"] as? String ?? ""
                    block["text"] = (block["text"] as? String ?? "") + text
                    return text
                case "input_json_delta":
                    inputs[index, default: ""] += delta["partial_json"] as? String ?? ""
                case "thinking_delta":
                    block["thinking"] = (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
                case "signature_delta":
                    block["signature"] = (block["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
                case "citations_delta":
                    if let citation = delta["citation"] { block["citations"] = (block["citations"] as? [Any] ?? []) + [citation] }
                default: break
                }
            case "content_block_stop":
                guard let index = event["index"] as? Int, let raw = inputs.removeValue(forKey: index) else { return nil }
                if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    open[index]?["input"] = [String: Any]()
                } else if let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
                    open[index]?["input"] = parsed
                } else {
                    // Cut off mid-input (`max_tokens`): the call is answered with an error, never run.
                    open[index]?["input"] = [String: Any]()
                    open[index]?[Self.invalidInput] = true
                }
            case "message_delta":
                if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = reason }
                let usage = event["usage"] as? [String: Any]
                meter(usage)
                if let made = (usage?["server_tool_use"] as? [String: Any])?["web_search_requests"] as? Int { searches = made }
            case "error":
                let error = event["error"] as? [String: Any]
                let kind = error?["type"] as? String ?? "error"
                throw NSError(domain: ErrorDomain.badStatus, code: kind == "overloaded_error" ? 529 : 500,
                              userInfo: [NSLocalizedDescriptionKey: "Claude: \(error?["message"] as? String ?? kind)"])
            default: break
            }
            return nil
        }

        private mutating func meter(_ usage: [String: Any]?) {
            guard let usage else { return }
            if let value = usage["input_tokens"] as? Int { input = value }
            if let value = usage["cache_read_input_tokens"] as? Int { cacheRead = value }
            if let value = usage["cache_creation_input_tokens"] as? Int { cacheWrite = value }
            if let value = usage["output_tokens"] as? Int { output = value }
        }

        /// Anthropic counts cached input beside `input_tokens`; the log keeps it
        /// inside the prompt count, as for the other providers. Thinking is part
        /// of `output_tokens` here, so there is no separate thoughts counter.
        var usage: TokenUsage? {
            guard input != nil || output != nil else { return nil }
            let prompt = input.map { $0 + (cacheRead ?? 0) + (cacheWrite ?? 0) }
            return TokenUsage(inputTokens: prompt, outputTokens: output,
                              totalTokens: prompt.flatMap { p in output.map { p + $0 } },
                              cachedInputTokens: cacheRead)
        }

        /// The assistant turn in order. An empty text block is not sent back: the API rejects it.
        func blocks() -> [[String: Any]] {
            open.keys.sorted().compactMap { index -> [String: Any]? in
                guard let block = open[index] else { return nil }
                if block["type"] as? String == "text", (block["text"] as? String ?? "").isEmpty { return nil }
                return block
            }
        }
    }
}
