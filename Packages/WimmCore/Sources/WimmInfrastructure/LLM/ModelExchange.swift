import Foundation
import WimmDomain

/// Why a chat could not go through the Rust core. `code` is one of the core's own
/// error codes, `no_core` or `bad_reply`, never any text of the chat.
struct ModelCoreError: LocalizedError, Equatable {
    let code: String
    var errorDescription: String? { "Модель сейчас недоступна (\(code))" }
}

/// One question to a chat model with all its tool rounds. What is said to the model is
/// decided in Rust (`Rust/crates/wimm-core/src/model.rs`): request bodies, reading the
/// reply, the history, repeats after a refused field, limits and usage. Here are the
/// connection, the key, the clock, cancellation, the tools and the event log.
/// Alyona's exchanges (`AlenaExchange`) go through the same loop.
struct ModelExchange: Sendable {
    enum Provider: String, Encodable, Sendable {
        case claude, gemini
        /// As the event log and the private mode refusal name it.
        var logName: String { self == .claude ? "anthropic" : "gemini" }
        var errorDomain: String { self == .claude ? "ClaudeChatStream" : "GeminiChatStream" }
    }

    let provider: Provider
    let model: String
    let operation: LLMOperation
    let origin: String
    let transport: LLMTransport
    let session: URLSession
    /// Nil where the core is not built: every question then fails with a message.
    let core: RustCore?

    private struct Start: RustCoreRequest {
        struct Message: Encodable { let role, text: String }
        struct Tool: Encodable { let name, description, parameters: String }
        let op = "model_start"
        let `private` = PrivateMode.isEnabled
        let provider: Provider
        let model, system: String
        let messages: [Message]
        let depth: String?
        let temperature: Double?
        let tools: [Tool]
        let search: Bool
        let log_text: Bool
    }

    struct Started: Decodable {
        let exchange: UInt64
        let send: Answer.Send
    }

    /// What the caller does with an exchange beside the sending.
    struct Handling {
        /// Asked before every request; throws when it must not go out.
        let mayGoOn: () async throws -> Void
        /// Every answer of the core about what arrived.
        let read: (Answer) async -> Void
        /// Gets the results of these calls to the core and returns its answer.
        let run: ([Answer.Call]) async throws -> Answer
    }

    /// Exactly one of the last four.
    private struct Feed: RustCoreRequest {
        struct Refused: Encodable { let status: Int; let body: String }
        let op = "model_feed"
        /// Stated as of the moment it is sent.
        let `private` = PrivateMode.isEnabled
        let exchange: UInt64
        var line: String?
        var refused: Refused?
        var end: Bool?
        var results: [String]?
    }

    private struct Close: RustCoreRequest {
        let op = "model_close"
        let exchange: UInt64
    }

    private struct Closed: Decodable {}

    struct Answer: Decodable {
        struct Send: Decodable { let body: String; let log_user: String? }
        /// `action`, `say`, `asks`, `silent` and `ran` come only in Alyona's exchanges.
        struct Call: Decodable { let name, arguments: String; let action: Bool? }
        struct Ran: Decodable { let name: String; let ms: Int }
        struct Failed: Decodable { let status: Bool; let code: Int; let message: String }
        // What was read.
        let text: String?
        /// The text begins a new round and needs a space before it.
        let space: Bool?
        let say: [String]?
        let queries: [String]?
        let log: [String: String]?
        let log_error: String?
        // What comes next.
        let send: Send?
        let calls: [Call]?
        let ran: [Ran]?
        let done, asks, silent: Bool?
        let failed: Failed?
        /// There is another request to send, and private mode holds it back.
        let `private`: Bool?

        /// The text as it goes on from what was read before.
        var piece: String? { text.map { space == true ? " " + $0 : $0 } }
    }

    /// Text pieces in order; finishing the stream means the answer is complete.
    func stream(
        system: String, messages: [GeminiChatStream.Message], depth: String?, temperature: Double? = nil,
        timeout: TimeInterval, tools: [GeminiChatStream.Tool], webSearch: GeminiChatStream.WebSearch?
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try PrivateMode.checkCloudEgress(provider: provider.logName)
                    let start = Start(
                        provider: provider, model: model, system: system,
                        messages: messages.map { .init(role: $0.role.rawValue, text: $0.text) },
                        depth: depth, temperature: temperature,
                        tools: tools.map { .init(name: $0.name, description: $0.description, parameters: $0.parametersJSON) },
                        search: webSearch != nil,
                        log_text: UserDefaults.standard.bool(forKey: DefaultsKey.llmLoggingEnabled))
                    let started: Started = try call(start)
                    let deadline = Date().addingTimeInterval(timeout)
                    _ = try await run(started, system: system, until: deadline, .init(
                        mayGoOn: { try PrivateMode.checkCloudEgress(provider: provider.logName) },
                        read: { answer in
                            if let piece = answer.piece { continuation.yield(piece) }
                            if let queries = answer.queries { await webSearch?.onQueries(queries) }
                        },
                        run: { calls in
                            var results: [String] = []
                            for call in calls {
                                try Task.checkCancellation()
                                // The core hands out only calls of the tools it was given.
                                guard let tool = tools.first(where: { $0.name == call.name }) else { throw ModelCoreError(code: "bad_reply") }
                                results.append(try await tool.call(call.arguments))
                                try Task.checkCancellation()
                                try PrivateMode.checkCloudEgress(provider: provider.logName)
                            }
                            return try self.call(Feed(exchange: started.exchange, results: results))
                        }))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Sends and reads until the model is done; returns the core's last answer, the exchange closed.
    func run(_ started: Started, system: String, until deadline: Date, _ handling: Handling) async throws -> Answer {
        let exchange = started.exchange
        defer { _ = try? call(Close(exchange: exchange)) as Closed }
        var send = started.send
        while true {
            try Task.checkCancellation()
            try await handling.mayGoOn()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw URLError(.timedOut) }
            var next = try await round(send, exchange: exchange, system: system, timeout: remaining, read: handling.read)
            if let calls = next.calls {
                try Task.checkCancellation()
                try await handling.mayGoOn()
                next = try await handling.run(calls)
            }
            if let failed = next.failed { throw error(failed) }
            if next.done == true { return next }
            if next.private == true { throw PrivateModeError.cloudRequestRefused("a \(provider.logName) request") }
            guard let following = next.send else { throw ModelCoreError(code: "bad_reply") }
            send = following
        }
    }

    /// One request and its reply; the answer says what comes next.
    private func round(
        _ send: Answer.Send, exchange: UInt64, system: String, timeout: TimeInterval, read: (Answer) async -> Void
    ) async throws -> Answer {
        var request = try await self.request(timeout: timeout)
        try Task.checkCancellation()
        request.httpBody = Data(send.body.utf8)
        let user = send.log_user ?? ""
        let operation = ["operation": self.operation.rawValue]
        let cid = LLMLogger.shared.logRequest(model: model, provider: provider.logName, origin: origin, attributes: operation,
                                              system: system, user: user, isStreaming: true)
        func record(_ attributes: [String: String] = [:], response: String?, error: String? = nil) {
            LLMLogger.shared.logResponse(model: model, provider: provider.logName, origin: origin,
                                         attributes: attributes.merging(operation) { _, new in new }, system: system, user: user,
                                         response: response, error: error, isStreaming: true, correlationId: cid)
        }
        let started = Date()
        func milliseconds(to end: Date) -> String { String(Int(end.timeIntervalSince(started) * 1000)) }
        var firstText: Date?
        var answer = ""
        let next: Answer
        do {
            let (lines, response) = try await LLMTransport.stream(request, provider: provider.logName, session: session)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var body = ""
                for try await line in lines { body += line + "\n" }
                let refused: Answer = try call(Feed(exchange: exchange, refused: .init(status: http.statusCode, body: body)))
                // Either the same request goes again without the refused field, or the exchange ends.
                record(response: nil, error: refused.log_error ?? refused.failed?.message)
                return refused
            }
            for try await line in lines {
                try Task.checkCancellation()
                let arrived: Answer = try call(Feed(exchange: exchange, line: line))
                if let failed = arrived.failed { throw error(failed) }
                if let text = arrived.text {
                    if firstText == nil { firstText = Date() }
                    answer += text
                }
                await read(arrived)
            }
            next = try call(Feed(exchange: exchange, end: true))
        } catch {
            // A cancelled turn was still paid for up to here; its usage is unknown, not zero.
            record(response: answer.isEmpty ? nil : answer, error: error.localizedDescription)
            throw error
        }
        var attributes = next.log ?? [:]
        attributes["total_ms"] = milliseconds(to: Date())
        // Time to the first text is what a listener waits for.
        if let firstText { attributes["first_text_ms"] = milliseconds(to: firstText) }
        record(attributes, response: answer)
        await read(next)
        return next
    }

    private func request(timeout: TimeInterval) async throws -> URLRequest {
        guard provider == .gemini else { return try transport.makeAnthropicRequest(timeout: timeout) }
        var request = try await transport.makeGeminiRequest(model: model, timeout: timeout, endpoint: "streamGenerateContent")
        if var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false) {
            components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "alt", value: "sse")]
            request.url = components.url
        }
        return request
    }

    /// The provider's answer (`status`) or the core's own end of the exchange.
    private func error(_ failed: Answer.Failed) -> NSError {
        NSError(domain: failed.status ? ErrorDomain.badStatus : provider.errorDomain, code: failed.code,
                userInfo: [NSLocalizedDescriptionKey: failed.message])
    }

    func call<Reply: Decodable>(_ request: some RustCoreRequest) throws -> Reply {
        guard let core else { throw ModelCoreError(code: "no_core") }
        do { return try core.call(request) } catch let error as NoteReadError { throw ModelCoreError(code: error.code) }
    }
}
