import Foundation
import WimmDomain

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
/// usage like every other paid call. What is said to the model is in the Rust core
/// (`ModelExchange`). Raw HTTP: Anthropic ships no Swift SDK.
public struct ClaudeChatStream: Sendable {
    public typealias Message = GeminiChatStream.Message
    public typealias Tool = GeminiChatStream.Tool
    public typealias WebSearch = GeminiChatStream.WebSearch

    /// How much the model may think before it answers. `least` is for a voice:
    /// the lowest setting the model accepts. The names are the core's.
    public enum Effort: String, Sendable { case least, low, medium, modelDefault }

    private let exchange: ModelExchange

    public init(model: String, operation: LLMOperation, origin: String, core: RustCore?,
                transport: LLMTransport = .shared, session: URLSession = .shared) {
        exchange = ModelExchange(provider: .claude, model: model, operation: operation, origin: origin,
                                 transport: transport, session: session, core: core)
    }

    /// Text pieces in order; finishing the stream means the answer is complete.
    public func stream(
        system: String, messages: [Message], timeout: TimeInterval = 90, effort: Effort = .least,
        tools: [Tool] = [], webSearch: WebSearch? = nil
    ) -> AsyncThrowingStream<String, Error> {
        exchange.stream(system: system, messages: messages, depth: effort.rawValue, timeout: timeout,
                        tools: tools, webSearch: webSearch)
    }
}
