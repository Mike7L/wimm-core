import Foundation

public enum ModelSelection {
    public static let defaultGeminiModel = "gemini-3.5-flash"

    /// Default for streamed conversations: fast enough to answer by voice.
    public static let defaultConversationModel = "gemini-3.8-flash"

    /// True for an id `GeminiChatStream` can call directly.
    public static func isGeminiModel(_ modelId: String) -> Bool {
        trimModelPrefix(modelId.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased().hasPrefix("gemini-")
    }

    /// True for an id `ClaudeChatStream` can call (Anthropic's Messages API).
    public static func isClaudeModel(_ modelId: String) -> Bool {
        trimModelPrefix(modelId.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased().hasPrefix("claude-")
    }

    /// Alyona speaks Gemini or Claude; the id decides which stream answers.
    public static func isVikModel(_ modelId: String) -> Bool { isGeminiModel(modelId) || isClaudeModel(modelId) }

    /// Claude models offered for Alyona; any other `claude-…` id can be typed.
    public static let claudeConversationModels = ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"]

    /// The model behind Studio's streamed conversations («Ангел и Демон», and Алёна until she has her own).
    /// They speak Gemini only, so a stored id of another provider is ignored here
    /// and refused by ``setConversationModel(_:)`` rather than swapped silently.
    public static var conversationModel: String {
        for store in [SharedUserDefaults.store, UserDefaults.standard] {
            if let saved = store.string(forKey: DefaultsKey.conversationModel), isGeminiModel(saved) {
                return trimModelPrefix(saved.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return defaultConversationModel
    }

    /// Stores the conversation model; false (and nothing stored) for a non-Gemini id.
    @discardableResult
    public static func setConversationModel(_ modelId: String) -> Bool {
        guard isGeminiModel(modelId) else { return false }
        let trimmed = trimModelPrefix(modelId.trimmingCharacters(in: .whitespacesAndNewlines))
        SharedUserDefaults.store.set(trimmed, forKey: DefaultsKey.conversationModel)
        UserDefaults.standard.set(trimmed, forKey: DefaultsKey.conversationModel)
        return true
    }

    /// Alyona's own model (Gemini or Claude); falls back to ``conversationModel`` when unset.
    public static var vikModel: String {
        for store in [SharedUserDefaults.store, UserDefaults.standard] {
            if let saved = store.string(forKey: DefaultsKey.vikModel), isVikModel(saved) {
                return trimModelPrefix(saved.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return conversationModel
    }

    /// Stores Alyona's model; false (and nothing stored) for an id of another provider.
    @discardableResult
    public static func setVikModel(_ modelId: String) -> Bool {
        guard isVikModel(modelId) else { return false }
        let trimmed = trimModelPrefix(modelId.trimmingCharacters(in: .whitespacesAndNewlines))
        SharedUserDefaults.store.set(trimmed, forKey: DefaultsKey.vikModel)
        UserDefaults.standard.set(trimmed, forKey: DefaultsKey.vikModel)
        return true
    }

    /// True for an id of another provider's catalog (`vendor/model`): no route here can call it.
    public static func namesAnotherProvider(_ modelId: String) -> Bool {
        let id = trimModelPrefix(modelId.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        return id.contains("/") && !id.hasPrefix("whisper/")
    }

    /// The model that transcribes recordings. A stored id of another provider is
    /// ignored, so such a setting transcribes with the default instead of failing every time.
    public static var transcribeModel: String {
        let shared = SharedUserDefaults.store
        for (store, key) in [(shared, DefaultsKey.capabilityHearModel), (shared, DefaultsKey.transcribeModel),
                             (.standard, DefaultsKey.capabilityHearModel), (.standard, DefaultsKey.transcribeModel)] {
            guard let saved = usable(store.string(forKey: key)) else { continue }
            if store != shared { shared.set(saved, forKey: key) }
            return trimModelPrefix(saved)
        }
        let env = ProcessInfo.processInfo.environment
        return trimModelPrefix(usable(env["GEMINI_TRANSCRIBE_MODEL"]) ?? usable(env["GEMINI_MODEL"]) ?? defaultGeminiModel)
    }

    /// Stores the transcription model; false (and nothing stored) for an id no route can call.
    @discardableResult
    public static func setTranscribeModel(_ modelId: String) -> Bool {
        guard let id = usable(modelId) else { return false }
        SharedUserDefaults.store.set(id, forKey: DefaultsKey.capabilityHearModel)
        UserDefaults.standard.set(id, forKey: DefaultsKey.capabilityHearModel)
        return true
    }

    private static func usable(_ raw: String?) -> String? {
        guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
              !namesAnotherProvider(id) else { return nil }
        return id
    }

    private static func trimModelPrefix(_ value: String) -> String {
        if value.hasPrefix("models/") {
            return String(value.dropFirst("models/".count))
        }
        return value
    }
}
