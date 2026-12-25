import Foundation
import WimmInfrastructure

/// Whether a Wimm CLI can serve a secretary run, asked from the CLI itself:
/// `mcp` with the run's environment, `initialize` + `tools/list`, nothing else.
/// An old copy answers to unknown arguments by ignoring them — on 2026-10-26 the
/// copy in `~/.local/share/wimm/` listed 1894 "changed" notes where the real
/// queue was 1694, because it did not know `marked_changes` — so a run refuses
/// such a copy before the agent spends anything. Capabilities, not versions:
/// a build from any branch passes as long as it has what the task asks for.
public enum SecretaryCLICheck {
    /// Wimm's tools that an agent gets: it only reads. `src/conversation/comments.rs` in the Rust core allows the same ones.
    static let tools = ["search_notes", "get_note", "recent_notes", "secretary_review_document"]
    /// Every page stays in the context of every later turn.
    static let pageLimit = 20

    /// Of the MCP server that an agent starts. Without the library and the profile of this program it would read the default one.
    public static func environment(_ inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let kept = ["WIMM_BASE_DIR", "WIMM_DEFAULTS_SUITE", "WIMM_APP_DEFAULTS_DOMAIN", "WIMM_PRIVATE_MODE", "WIMM_MCP_RUST"]
        return inherited.filter { kept.contains($0.key) }
            .merging([MCPRecallServer.pageLimitEnvironmentKey: String(pageLimit), MCPRecallServer.toolsEnvironmentKey: tools.joined(separator: ",")]) { $1 }
    }

    /// The Wimm CLI an agent may run: `WIMM_CLI_PATH`, `WimmCLI.app` beside
    /// the app, the running CLI itself, then the MCP install. Never the copy
    /// inside `Wimm.app` — its iCloud entitlements get it killed outside the app.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     appBundle: URL? = Bundle.main.bundleURL,
                                     runningExecutable: URL? = Bundle.main.executableURL,
                                     home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL? {
        var candidates: [URL] = []
        if let explicit = environment["WIMM_CLI_PATH"], !explicit.isEmpty { candidates.append(URL(fileURLWithPath: explicit)) }
        // A CLI hands out itself. An app takes the one installed copy
        // (`make_cli.sh`), the same one MCP is registered with: a `WimmCLI.app`
        // beside an app installed outside the checkout is whatever was left
        // there, and was once two days older than the code Studio ran.
        if let runningExecutable, runningExecutable.lastPathComponent == "WimmCLI",
           !runningExecutable.path.contains("/Wimm.app/") {
            candidates.append(runningExecutable)
        }
        candidates.append(home.appendingPathComponent(".local/share/wimm/WimmCLI"))
        if let appBundle, appBundle.pathExtension == "app" {
            candidates.append(appBundle.deletingLastPathComponent().appendingPathComponent("WimmCLI.app/Contents/MacOS/WimmCLI"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }?.standardizedFileURL
    }

    /// The MCP tools and arguments a task relies on.
    static let required = ["search_notes": ["query", "limit"], "get_note": ["id", "full"], "recent_notes": ["since", "limit"], "secretary_review_document": ["page"]]

    /// What is missing from a `tools/list` reply; empty when the CLI fits.
    /// With a page cap the listing tools must advertise it as `maximum`, or the
    /// server ignores the cap.
    static func missing(tools: [[String: Any]], pageLimit: Int?) -> [String] {
        var byName: [String: [String: Any]] = [:]
        for tool in tools {
            if let name = tool["name"] as? String { byName[name] = (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:] }
        }
        var missing: [String] = []
        for (tool, arguments) in required.sorted(by: { $0.key < $1.key }) {
            guard let properties = byName[tool] else { missing.append(tool); continue }
            missing += arguments.filter { properties[$0] == nil }.map { "\(tool).\($0)" }
            if let pageLimit, arguments.contains("limit"), let limit = properties["limit"] as? [String: Any],
               (limit["maximum"] as? NSNumber)?.intValue != pageLimit {
                missing.append("\(tool).limit ≤ \(pageLimit)")
            }
        }
        if tools.first(where: { $0["name"] as? String == "get_note" })?[SecretaryReadReceipt.capability] as? Int != 1 {
            missing.append("get_note.read_receipts")
        }
        if tools.first(where: { $0["name"] as? String == "get_note" })?[SecretaryReadReceipt.coverageCapability] as? Int != 1 {
            missing.append("get_note.text_coverage")
        }
        if tools.first(where: { $0["name"] as? String == "get_note" })?["x-wimm-image-evidence"] as? Int != 1 {
            missing.append("get_note.image_evidence")
        }
        if tools.first(where: { $0["name"] as? String == "get_note" })?["x-wimm-document-layout"] as? Int != 1 {
            missing.append("get_note.document_layout")
        }
        return missing
    }

    /// Starts `<cli> mcp`, asks for its tools and stops it. A CLI that does not
    /// answer within `timeout` is missing everything.
    public static func missing(cli: URL, environment: [String: String],
                               timeout: TimeInterval = 15) async -> [String] {
        // Every task answers threads with `<cli> comments reply|status`.
        var comments = commandExists(cli: cli, arguments: ["comments", "reply", "--help"], timeout: timeout) ? [] : ["comments reply"]
        // `secretary registry` answers from the Rust core: the check loads it, a help text would not.
        if !commandExists(cli: cli, arguments: ["secretary", "core-check"], timeout: timeout) {
            comments.append("secretary core-check (libwimm_core.dylib)")
        }
        guard let tools = await listTools(cli: cli, environment: environment, timeout: timeout) else {
            return comments + ["mcp (no answer from \(cli.path))"]
        }
        return comments + missing(tools: tools, pageLimit: MCPRecallServer.pageLimit(from: environment))
    }

    #if os(macOS)
    static func commandExists(cli: URL, arguments: [String], timeout: TimeInterval) -> Bool {
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard let end = try? ProcessEnd(starting: process) else { return false }
        let deadline = stopAfterDeadline(process, timeout: timeout)
        defer { deadline.cancel() }
        end.waitHere()
        return process.terminationStatus == 0
    }

    static func listTools(cli: URL, environment: [String: String], timeout: TimeInterval) async -> [[String: Any]]? {
        let process = Process()
        process.executableURL = cli
        process.arguments = ["mcp"]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"wimm-secretary-check","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        ]
        input.fileHandleForWriting.write(Data((requests.joined(separator: "\n") + "\n").utf8))
        let deadline = stopAfterDeadline(process, timeout: timeout)
        defer {
            deadline.cancel()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        do {
            for try await line in output.fileHandleForReading.bytes.lines {
                guard let reply = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      (reply["id"] as? NSNumber)?.intValue == 2 else { continue }
                return (reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
            }
        } catch { return nil }
        return nil
    }
    /// Both probes are bounded, including a CLI that ignores SIGTERM.
    private static func stopAfterDeadline(_ process: Process, timeout: TimeInterval) -> Task<Void, Error> {
        Task.detached {
            try await Task.sleep(for: .seconds(timeout))
            guard process.isRunning else { return }
            process.terminate()
            try await Task.sleep(for: .milliseconds(250))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
    #else
    // iOS cannot launch the external CLI. Fail the capability check closed.
    static func commandExists(cli: URL, arguments: [String], timeout: TimeInterval) -> Bool { false }
    static func listTools(cli: URL, environment: [String: String], timeout: TimeInterval) async -> [[String: Any]]? { nil }
    #endif

}
