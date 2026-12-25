import Foundation

/// OpenAI's Codex CLI: the copy inside ChatGPT.app is signed in with the ChatGPT account (`docs/Secretary_Dispatcher.md`).
public enum CodexExecutor {
    public static let pathDefaultsKey = "Secretary.codexPath"

    /// `WIMM_CODEX_PATH`, the defaults key, PATH, then ChatGPT.app's bundled copy.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              defaults: UserDefaults = .standard,
                              home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL? {
        var candidates: [String] = []
        if let explicit = environment["WIMM_CODEX_PATH"] { candidates.append(explicit) }
        if let configured = defaults.string(forKey: pathDefaultsKey) { candidates.append(configured) }
        candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/codex" }
        let bundled = "ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        candidates += ["/Applications/\(bundled)", home.appendingPathComponent("Applications/\(bundled)").path,
                       "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        for path in candidates where !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: expanded) { return URL(fileURLWithPath: expanded) }
        }
        return nil
    }
}
