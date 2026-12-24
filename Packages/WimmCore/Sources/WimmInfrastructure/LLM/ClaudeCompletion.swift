import Foundation

/// One tool-free Claude request answered in full through the Messages API: the
/// secretary's packet. Streamed, because a packet reply can run to tens of
/// thousands of tokens and a plain request would sit silent until the end; the
/// caller still gets one complete answer. Built through `LLMTransport`, so
/// private mode refuses it. No sampling fields, and thinking is left to the
/// model's default (adaptive): depth is set with `effort` only.
public struct ClaudeCompletion: Sendable {
    public struct Result: Sendable {
        public let text: String
        /// `end_turn` is the only complete answer; `max_tokens` is a cut one.
        public let stopReason: String
        public let usage: TokenUsage?
        /// The body sent and the event lines received, for the run's own record.
        public let request: Data
        public let events: Data
    }

    /// Room for the reply and its thinking; the same ceiling as the cost estimate.
    public static let maxTokens = 64_000

    public let model: String
    private let operation: LLMOperation
    private let origin: String
    private let transport: LLMTransport
    private let session: URLSession

    public init(model: String, operation: LLMOperation, origin: String,
                transport: LLMTransport = .shared, session: URLSession = .shared) {
        self.model = model
        self.operation = operation
        self.origin = origin
        self.transport = transport
        self.session = session
    }

    /// The request body: one user message under a system prompt.
    public static func body(model: String, system: String, user: String, effort: String?) -> [String: Any] {
        var body: [String: Any] = [
            "model": model, "max_tokens": maxTokens, "stream": true,
            "system": system, "messages": [["role": "user", "content": user]],
        ]
        if let effort { body["output_config"] = ["effort": effort] }
        return body
    }

    /// `timeout` is the longest silence between two pieces of the stream.
    public func run(system: String, user: String, effort: String? = nil, timeout: TimeInterval = 600,
                    apiKey: String? = nil) async throws -> Result {
        var request = try transport.makeAnthropicRequest(timeout: timeout, apiKey: apiKey)
        let payload = try JSONSerialization.data(withJSONObject: Self.body(model: model, system: system, user: user, effort: effort),
                                                 options: [.sortedKeys])
        request.httpBody = payload
        var attributes = ["operation": operation.rawValue]
        // The packet itself stays in the run's files, not in the event log.
        let logged = "tool-free packet, \(user.utf8.count) bytes"
        let cid = LLMLogger.shared.logRequest(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                              system: nil, user: logged, isStreaming: true)
        let started = Date()
        var parser = Reply()
        var answer = "", events = Data()
        do {
            let (lines, response) = try await LLMTransport.stream(request, provider: "anthropic", session: session)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var text = ""
                for try await line in lines { text += line + "\n" }
                throw NSError(domain: ErrorDomain.badStatus, code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Claude HTTP \(http.statusCode): \(Self.errorMessage(in: text).prefix(400))"])
            }
            for try await line in lines {
                guard line.hasPrefix("data:") else { continue }
                try Task.checkCancellation()
                events.append(Data((line + "\n").utf8))
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
                answer += try parser.consume(event)
            }
        } catch {
            // A cut request was still paid for up to here; its usage is unknown, not zero.
            LLMLogger.shared.logResponse(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                         system: nil, user: logged, response: nil,
                                         error: error.localizedDescription, isStreaming: true, correlationId: cid)
            throw error
        }
        attributes["stop_reason"] = parser.stopReason
        attributes["total_ms"] = String(Int(Date().timeIntervalSince(started) * 1000))
        if let effort { attributes["effort"] = effort }
        if let usage = parser.usage { attributes.merge(usage.logAttributes) { _, new in new } }
        LLMLogger.shared.logResponse(model: model, provider: "anthropic", origin: origin, attributes: attributes,
                                     system: nil, user: logged, response: "\(answer.utf8.count) bytes",
                                     isStreaming: true, correlationId: cid)
        return Result(text: answer, stopReason: parser.stopReason, usage: parser.usage, request: payload, events: events)
    }

    /// `{"type":"error","error":{"type":…,"message":…}}`, else the raw body.
    private static func errorMessage(in body: String) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
              let error = object["error"] as? [String: Any], let message = error["message"] as? String else {
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }

    /// What one packet needs of the event stream; chats are read in the Rust core.
    private struct Reply {
        private(set) var stopReason = ""
        private var input: Int?
        private var cacheRead: Int?
        private var cacheWrite: Int?
        private var output: Int?

        /// The text the event carries, "" for none.
        mutating func consume(_ event: [String: Any]) throws -> String {
            switch event["type"] as? String {
            case "message_start":
                meter((event["message"] as? [String: Any])?["usage"] as? [String: Any])
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta" else { break }
                return delta["text"] as? String ?? ""
            case "message_delta":
                if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = reason }
                meter(event["usage"] as? [String: Any])
            case "error":
                let error = event["error"] as? [String: Any]
                let kind = error?["type"] as? String ?? "error"
                throw NSError(domain: ErrorDomain.badStatus, code: kind == "overloaded_error" ? 529 : 500,
                              userInfo: [NSLocalizedDescriptionKey: "Claude: \(error?["message"] as? String ?? kind)"])
            default: break
            }
            return ""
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
    }
}
