import Foundation
import WimmInfrastructure

/// How the Claude Code secretary pays: the CLI's own claude.ai login
/// (subscription, the default) or the owner's Anthropic key, billed per token.
/// Chosen in Studio's «Модели» window; the CLI reads Studio's choice.
public enum ClaudeAuth: String, CaseIterable, Sendable, Identifiable {
    case subscription, apiKey

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .subscription: "Подписка Claude"
        case .apiKey: "API-ключ"
        }
    }

    public static let defaultsKey = "Secretary.claudeAuth"
    /// Keychain account (`APIKeySecureStore`) for the key typed in Studio.
    /// Alyona's Claude stream reads the same key (`AnthropicKey`).
    public static let keychainKey = AnthropicKey.keychainAccount
    /// Fallback when no key is saved in Studio (a shell, `launchctl setenv`).
    public static let environmentKey = "CLAUDE_KEY"

    /// Studio's choice; from another process (wimm-cli) its defaults domain.
    /// Tests and isolated instances always get the subscription.
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> ClaudeAuth {
        guard !APIKeySecureStore.isRunningTests() else { return .subscription }
        let configured = environment["WIMM_APP_DEFAULTS_DOMAIN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let domain = configured.isEmpty ? appSettingsDefaultsDomain : configured
        let defaults = Bundle.main.bundleIdentifier == domain ? .standard : (UserDefaults(suiteName: domain) ?? .standard)
        return defaults.string(forKey: defaultsKey).flatMap(ClaudeAuth.init(rawValue:)) ?? .subscription
    }

    /// The saved key, else `CLAUDE_KEY`. Never read under tests.
    public static func storedKey(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard !APIKeySecureStore.isRunningTests() else { return nil }
        if let saved = APIKeySecureStore.read(keychainKey) { return saved }
        let value = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// Where the saved key came from, for the settings window.
    public static var keySource: String? {
        if APIKeySecureStore.read(keychainKey) != nil { return "ключ сохранён" }
        if storedKey() != nil { return "ключ берётся из \(environmentKey)" }
        return nil
    }

    /// The variable Claude Code reads a credential from: a `claude setup-token`
    /// token is an OAuth token, anything else an API key.
    static func variable(for key: String) -> String {
        key.hasPrefix("sk-ant-oat") ? "CLAUDE_CODE_OAUTH_TOKEN" : "ANTHROPIC_API_KEY"
    }

    /// Applies the choice to a child environment. Subscription drops an
    /// inherited API key, so the CLI's own login is what pays; key mode sets
    /// only the key's variable and drops the other one.
    static func apply(_ auth: ClaudeAuth, key: String?, to environment: inout [String: String]) throws {
        switch auth {
        case .subscription:
            environment.removeValue(forKey: "ANTHROPIC_API_KEY")
        case .apiKey:
            guard let key, !key.isEmpty else { throw ClaudeAuthError.missingKey }
            environment.removeValue(forKey: "ANTHROPIC_API_KEY")
            environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
            environment[variable(for: key)] = key
        }
    }
}

public enum ClaudeAuthError: LocalizedError, Equatable {
    case missingKey

    public var errorDescription: String? {
        "Claude secretary is set to pay with an API key, but no key is saved (Studio → Модели) and \(ClaudeAuth.environmentKey) is not set."
    }
}
