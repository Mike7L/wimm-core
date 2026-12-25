import Foundation
import WimmInfrastructure

/// A line of progress from the agent, for the live log.
public struct SecretaryEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Decodable { case info, text, tool, error }
    public let kind: Kind
    public let message: String
    public init(_ kind: Kind, _ message: String) { self.kind = kind; self.message = message }
}

/// Where Claude Code is, and what its process gets. Its arguments are the core's (`docs/Secretary_Dispatcher.md` §4).
public enum ClaudeCodeExecutor {
    public static let pathDefaultsKey = "Secretary.claudePath"

    /// `WIMM_CLAUDE_PATH`, the defaults key, PATH and the usual install
    /// places, then the copy the Claude desktop app manages (newest version).
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              defaults: UserDefaults = .standard,
                              home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let explicit = environment["WIMM_CLAUDE_PATH"] { candidates.append(explicit) }
        if let configured = defaults.string(forKey: pathDefaultsKey) { candidates.append(configured) }
        candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
        candidates += [".local/bin/claude", ".claude/local/claude"].map { home.appendingPathComponent($0).path }
        candidates += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        for path in candidates where !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) { return URL(fileURLWithPath: expanded) }
        }
        return desktopManagedCopy(home: home)
    }

    static func desktopManagedCopy(home: URL) -> URL? {
        let base = home.appendingPathComponent("Library/Application Support/Claude/claude-code", isDirectory: true)
        let fm = FileManager.default
        let versions = ((try? fm.contentsOfDirectory(atPath: base.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for version in versions {
            let versionURL = base.appendingPathComponent(version, isDirectory: true)
            for build in ((try? fm.contentsOfDirectory(atPath: versionURL.path)) ?? []).sorted() {
                let binary = versionURL.appendingPathComponent("\(build)/claude.app/Contents/MacOS/claude")
                if fm.isExecutableFile(atPath: binary.path) { return binary }
            }
        }
        return nil
    }

    /// The child's environment, with whoever pays.
    static func environment(tell: (SecretaryEvent) -> Void) throws -> [String: String] {
        let auth = ClaudeAuth.current(), environment = try environment(auth: auth)
        tell(.init(.info, "auth \(auth == .apiKey ? "api key" : "subscription")"))
        return environment
    }

    /// `auth` and `key` default to Studio's choice and the saved key (`ClaudeAuth`).
    static func environment(_ inherited: [String: String] = ProcessInfo.processInfo.environment,
                            auth: ClaudeAuth? = nil, key: String? = nil) throws -> [String: String] {
        let auth = auth ?? ClaudeAuth.current(environment: inherited)
        // Read before the host's CLAUDE* variables go: `CLAUDE_KEY` is one of them.
        let key = auth == .apiKey ? (key ?? ClaudeAuth.storedKey(environment: inherited)) : nil
        var environment = inherited
        environment.removeValue(forKey: ClaudeAuth.environmentKey)
        // Started from inside a Claude Code session (a terminal in the Claude
        // app, a `wimm-cli` run by an agent), the host's session variables and
        // its API proxy would leak into the child, which then is not the
        // owner's own login ("Credit balance is too low", seen 2026-10-25).
        if inherited["CLAUDECODE"] != nil {
            for key in environment.keys where key.hasPrefix("CLAUDE") || key == "ANTHROPIC_BASE_URL" {
                environment.removeValue(forKey: key)
            }
        }
        // A run's turns follow each other within seconds, so the 5-minute
        // cache holds; the default 1-hour write costs 2× input instead of 1.25×.
        environment["FORCE_PROMPT_CACHING_5M"] = "1"
        // The owner's auto-memory index is not the secretary's business.
        environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        try ClaudeAuth.apply(auth, key: key, to: &environment)
        return SecretaryProgram.environment(environment)
    }
}

/// A preset model choice for an outside secretary agent.
public struct SecretaryModelOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// The outside agents a run can be given to. The window and the CLI pick one;
/// everything else about a run is the same for all of them.
public enum SecretaryAgent: String, CaseIterable, Sendable, Identifiable {
    case codex, claude
    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codex: "ChatGPT (Codex)"
        case .claude: "Claude Code"
        }
    }

    public var modelDefaultsKey: String { "Secretary.model.\(rawValue)" }

    /// Default model when none is stored in UserDefaults.
    /// Claude Code CLI defaults to Opus on a subscription when `--model` is omitted,
    /// so Wimm explicitly defaults Claude secretary runs to `sonnet`.
    public var defaultModel: String {
        switch self {
        case .codex: ""
        case .claude: "sonnet"
        }
    }

    public var modelOptions: [SecretaryModelOption] {
        switch self {
        case .codex:
            []
        case .claude:
            [
                SecretaryModelOption(id: "sonnet", displayName: "Sonnet"),
                SecretaryModelOption(id: "opus", displayName: "Opus"),
                SecretaryModelOption(id: "haiku", displayName: "Haiku"),
            ]
        }
    }

    public func modelOptions(including current: String) -> [SecretaryModelOption] {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !modelOptions.isEmpty, !modelOptions.contains(where: { $0.id == trimmed }) else {
            return modelOptions
        }
        return modelOptions + [SecretaryModelOption(id: trimmed, displayName: trimmed)]
    }

    public func preferredModel(defaults: UserDefaults = .standard) -> String {
        if let stored = defaults.string(forKey: modelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored
        }
        return defaultModel
    }

    public func resolvedModel(override: String?, defaults: UserDefaults = .standard) -> String? {
        let explicit = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = explicit.isEmpty ? preferredModel(defaults: defaults) : explicit
        return model.isEmpty ? nil : model
    }

    /// The CLI has a separate defaults domain from the macOS Settings window.
    /// Isolated/test processes must never consult the user's app preferences.
    public func cliModel(override: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard !APIKeySecureStore.isRunningTests() else { return resolvedModel(override: override) }
        let configuredDomain = environment["WIMM_APP_DEFAULTS_DOMAIN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let domain = configuredDomain.isEmpty ? appSettingsDefaultsDomain : configuredDomain
        let defaults = UserDefaults(suiteName: domain) ?? .standard
        return resolvedModel(override: override, defaults: defaults)
    }

    public static let defaultsKey = "Secretary.agent"
    /// ChatGPT first: it is the one whose login works from a plain subprocess.
    public static var preferred: SecretaryAgent {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(SecretaryAgent.init(rawValue:)) ?? .codex
    }

    /// The agent's file.
    public func program(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        let found = switch self {
        case .claude: ClaudeCodeExecutor.locate(environment: environment)
        case .codex: CodexExecutor.locate(environment: environment)
        }
        guard let found else { throw SecretaryError.executorMissing(displayName) }
        return found
    }

    /// For `SecretaryAsk`.
    public func model(_ model: String?, effort: String? = nil, budgetUSD: Double,
                      environment: [String: String] = ProcessInfo.processInfo.environment) throws -> SecretaryModel {
        SecretaryModel(self == .claude ? .claudeCode : .codex, program: try program(environment: environment), model: model, effort: effort, budgetUSD: budgetUSD)
    }
}
