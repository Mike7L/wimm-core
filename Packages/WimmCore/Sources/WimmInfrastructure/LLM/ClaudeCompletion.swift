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
        var parser = ClaudeChatStream.Parser()
        var answer = "", events = Data()
        do {
            let (lines, response) = try await LLMTransport.stream(request, provider: "anthropic", session: session)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var text = ""
                for try await line in lines { text += line + "\n" }
                throw NSError(domain: ErrorDomain.badStatus, code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Claude HTTP \(http.statusCode): \(ClaudeChatStream.errorMessage(in: text).prefix(400))"])
            }
            for try await line in lines {
                guard line.hasPrefix("data:") else { continue }
                try Task.checkCancellation()
                events.append(Data((line + "\n").utf8))
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
                if let piece = try parser.consume(event) { answer += piece }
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
}
