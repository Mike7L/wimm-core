import Foundation
import WimmDomain

/// A multi-turn Gemini chat answered as a stream: text arrives in pieces as
/// the model writes it, so a voice can start on the first sentence while the
/// rest is still being generated. Built through `LLMTransport`, so private
/// mode refuses it (the conversation sends unmasked personal text), and logged
/// with its `tokens_*` usage like every other paid call. What is said to the model
/// is in the Rust core (`ModelExchange`).
public struct GeminiChatStream: Sendable {
    public struct Message: Sendable, Equatable {
        public enum Role: String, Sendable { case user, model }
        public let role: Role
        public var text: String

        public init(role: Role, text: String) {
            self.role = role
            self.text = text
        }
    }

    /// A caller-owned, read-only capability. JSON strings keep provider payloads
    /// out of app actors; raw response parts (including thought signatures) stay here.
    public struct Tool: Sendable {
        public let name: String
        public let description: String
        public let parametersJSON: String
        public let call: @Sendable (String) async throws -> String

        public init(name: String, description: String, parametersJSON: String,
                    call: @escaping @Sendable (String) async throws -> String) {
            self.name = name; self.description = description
            self.parametersJSON = parametersJSON; self.call = call
        }
    }

    /// Google Search grounding beside the caller's function tools, in the same
    /// request (Gemini 3+, preview: `toolConfig.includeServerSideToolInvocations`).
    /// The search runs on Google's side and is billed per query the model makes;
    /// the query is written by the model, so the caller only learns it afterwards.
    public struct WebSearch: Sendable {
        /// The queries one model response searched for (for the caller's record).
        public let onQueries: @Sendable ([String]) async -> Void

        public init(onQueries: @escaping @Sendable ([String]) async -> Void = { _ in }) {
            self.onQueries = onQueries
        }
    }

    public let model: String
    private let exchange: ModelExchange

    public init(model: String, operation: LLMOperation, origin: String, core: RustCore?,
                transport: LLMTransport = .shared, session: URLSession = .shared) {
        self.model = model
        exchange = ModelExchange(provider: .gemini, model: model, operation: operation, origin: origin,
                                 transport: transport, session: session, core: core)
    }

    /// Text pieces in order; finishing the stream means the answer is complete.
    /// `thinking` nil asks for the least thinking the model accepts.
    public func stream(
        system: String, messages: [Message], temperature: Double? = nil, timeout: TimeInterval = 90,
        thinking: Thinking? = nil, tools: [Tool] = [], webSearch: WebSearch? = nil
    ) -> AsyncThrowingStream<String, Error> {
        exchange.stream(system: system, messages: messages, depth: thinking?.rawValue,
                        temperature: ModelSampling.temperature(temperature, model: model), timeout: timeout,
                        tools: tools, webSearch: webSearch)
    }

    /// The whole answer at once, for a one-off preparation call.
    public func complete(system: String, messages: [Message], temperature: Double? = nil, timeout: TimeInterval = 240) async throws -> String {
        var text = ""
        for try await piece in stream(system: system, messages: messages, temperature: temperature, timeout: timeout) {
            text += piece
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A spoken reply has to start fast, and hidden reasoning is the main delay
    /// (a `gemini-flash-latest` turn thought for ~1,000–1,500 tokens, 12–23 s).
    /// Gemini 3 takes `thinkingLevel`, 2.5 takes `thinkingBudget`, and each
    /// rejects the other's field; an alias like `gemini-flash-latest` does not
    /// say which, so a 400 about thinking steps down to the next form.
    /// `lowLevel`/`mediumLevel` are for a caller who wants more thought; a
    /// model that rejects levels gets its own default instead.
    /// The names are the core's.
    public enum Thinking: String, Sendable {
        case minimalLevel, zeroBudget, lowLevel, mediumLevel, modelDefault
    }
}
