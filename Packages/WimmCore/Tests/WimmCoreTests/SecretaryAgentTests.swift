import WimmDomain
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// The programs that a run starts, what they inherit, and the workspace they work in.
final class SecretaryAgentTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("secretary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("secretary"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "# Я\n\nЯ очень люблю горы и море.\n".write(to: document, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private var document: URL { root.appendingPathComponent("docs/me.md") }

    func testModelResolutionUsesExplicitThenSavedThenAgentDefault() throws {
        let suite = "wimm-secretary-model-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SecretaryAgent.claude.resolvedModel(override: nil, defaults: defaults), "sonnet")
        XCTAssertNil(SecretaryAgent.codex.resolvedModel(override: nil, defaults: defaults))
        defaults.set(" opus ", forKey: SecretaryAgent.claude.modelDefaultsKey)
        XCTAssertEqual(SecretaryAgent.claude.resolvedModel(override: nil, defaults: defaults), "opus")
        XCTAssertEqual(SecretaryAgent.claude.resolvedModel(override: "  ", defaults: defaults), "opus")
        XCTAssertEqual(SecretaryAgent.claude.resolvedModel(override: " haiku ", defaults: defaults), "haiku")
        defaults.set(" ", forKey: SecretaryAgent.claude.modelDefaultsKey)
        XCTAssertEqual(SecretaryAgent.claude.resolvedModel(override: nil, defaults: defaults), "sonnet")
    }

    func testWorkspaceNeedsASecretaryFolder() throws {
        try useBuiltCore()
        let workspace = try XCTUnwrap(SecretaryWorkspace(document: document))
        XCTAssertEqual(workspace.root.path, root.standardizedFileURL.path)
        XCTAssertEqual(workspace.doc, "docs/me.md")
        XCTAssertEqual(workspace.relative(workspace.runDirectory("x")), "secretary/runs/x")

        let loose = FileManager.default.temporaryDirectory.appendingPathComponent("loose-\(UUID().uuidString).md")
        try "x".write(to: loose, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: loose) }
        XCTAssertNil(try SecretaryWorkspace(document: loose))
        RustCore.current = nil
        XCTAssertThrowsError(try SecretaryWorkspace(document: document), "without the core it is unknown, not \"no\"")
    }

    func testLockIsExclusiveAndTakesOverADeadHolder() throws {
        let runs = root.appendingPathComponent("secretary/runs")
        let lock = try SecretaryRunLock.acquire(in: runs, runID: "a")
        XCTAssertThrowsError(try SecretaryRunLock.acquire(in: runs, runID: "b")) { error in
            XCTAssertEqual(error as? SecretaryError, .busy("a"))
        }
        lock.release()
        // A lock left by a process that no longer exists is stale.
        try Data("{\"pid\":999999,\"run\":\"dead\"}".utf8).write(to: runs.appendingPathComponent(".lock"))
        let taken = try SecretaryRunLock.acquire(in: runs, runID: "c")
        XCTAssertEqual(SecretaryRunLock.holder(of: taken.url).run, "c")
        taken.release()
    }

    func testCLICheckNamesWhatAnOldCopyLacks() {
        func tool(_ name: String, _ properties: [String], limitMaximum: Int? = nil) -> [String: Any] {
            var props: [String: Any] = Dictionary(uniqueKeysWithValues: properties.map { ($0, ["type": "string"] as [String: Any]) })
            if properties.contains("limit") { props["limit"] = limitMaximum.map { ["type": "integer", "maximum": $0] } ?? ["type": "integer"] }
            return ["name": name, "inputSchema": ["type": "object", "properties": props]]
        }
        let read = [tool("search_notes", ["query", "limit"], limitMaximum: 20), tool("get_note", ["id"]),
                    tool("recent_notes", ["since", "limit"], limitMaximum: 20), tool("secretary_review_document", ["page"])]
        XCTAssertEqual(SecretaryCLICheck.missing(tools: read, pageLimit: 20), ["get_note.full", "get_note.read_receipts", "get_note.text_coverage", "get_note.image_evidence", "get_note.document_layout"])
        let uncapped = [tool("search_notes", ["query", "limit"]), tool("recent_notes", ["since", "limit"])] + read[1...1] + read[3...]
        XCTAssertEqual(Set(SecretaryCLICheck.missing(tools: uncapped, pageLimit: 20)).subtracting(SecretaryCLICheck.missing(tools: read, pageLimit: 20)),
                       ["recent_notes.limit ≤ 20", "search_notes.limit ≤ 20"])
    }

    /// The real pair, with `WIMM_MCP_RUST` as the caller sets it: a run is refused when anything is missing.
    func testCLICheckAcceptsABuiltCLI() async throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SECRETARY_CLI"], !path.isEmpty else {
            throw XCTSkip("Set WIMM_TEST_SECRETARY_CLI to a WimmCLI.")
        }
        for folder in ["Recordings", "AgentState"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let environment = SecretaryCLICheck.environment([:]).merging(["WIMM_BASE_DIR": root.path, "WIMM_PRIVATE_MODE": "0"]) { $1 }
        let missing = await SecretaryCLICheck.missing(cli: URL(fileURLWithPath: path), environment: environment)
        XCTAssertEqual(missing, [])
    }

    func testCLICheckBoundsUnresponsiveCommands() async throws {
        let cli = root.appendingPathComponent("stuck-cli")
        // No child process holding stdout open; the CLI itself ignores SIGTERM.
        try "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let start = Date()
        let missing = await SecretaryCLICheck.missing(cli: cli, environment: [:], timeout: 0.1)
        XCTAssertEqual(missing.count, 3)
        XCTAssertEqual(missing.first, "comments reply")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testChildDropsTheHostSessionOnlyWhenNested() throws {
        let nested = try ClaudeCodeExecutor.environment(["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s", "ANTHROPIC_BASE_URL": "http://proxy",
                                                     "HOME": "/h", "PATH": "/usr/bin"])
        XCTAssertNil(nested["CLAUDECODE"]); XCTAssertNil(nested["CLAUDE_CODE_SESSION_ID"]); XCTAssertNil(nested["ANTHROPIC_BASE_URL"])
        XCTAssertEqual(nested["HOME"], "/h")
        // Set after the host's CLAUDE* variables are dropped, so they survive.
        XCTAssertEqual(nested["FORCE_PROMPT_CACHING_5M"], "1")
        XCTAssertEqual(nested["CLAUDE_CODE_DISABLE_AUTO_MEMORY"], "1")
        XCTAssertTrue(nested["PATH"]!.hasPrefix("/usr/bin:/opt/homebrew/bin"))
        // A user's own proxy setting outside a host session stays.
        XCTAssertEqual(try ClaudeCodeExecutor.environment(["ANTHROPIC_BASE_URL": "http://mine"])["ANTHROPIC_BASE_URL"], "http://mine")
    }

    func testClaudeAuthChoosesWhatPays() throws {
        let inherited = ["ANTHROPIC_API_KEY": "sk-ant-api03-inherited", "CLAUDE_KEY": "sk-ant-api03-fixture", "HOME": "/h"]
        // Subscription: an inherited key must not pay instead of the CLI login.
        let subscription = try ClaudeCodeExecutor.environment(inherited, auth: .subscription)
        XCTAssertNil(subscription["ANTHROPIC_API_KEY"]); XCTAssertNil(subscription["CLAUDE_KEY"])
        // Under tests the default is always the subscription, whatever defaults say.
        XCTAssertNil(try ClaudeCodeExecutor.environment(inherited)["ANTHROPIC_API_KEY"])

        let api = try ClaudeCodeExecutor.environment(inherited, auth: .apiKey, key: "sk-ant-api03-saved")
        XCTAssertEqual(api["ANTHROPIC_API_KEY"], "sk-ant-api03-saved"); XCTAssertNil(api["CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertNil(api["CLAUDE_KEY"], "the child gets the key only under the variable Claude Code reads")

        let token = try ClaudeCodeExecutor.environment(inherited, auth: .apiKey, key: "sk-ant-oat01-saved")
        XCTAssertEqual(token["CLAUDE_CODE_OAUTH_TOKEN"], "sk-ant-oat01-saved"); XCTAssertNil(token["ANTHROPIC_API_KEY"])

        // Nested in a Claude Code session the key survives the CLAUDE* cleanup.
        let nested = try ClaudeCodeExecutor.environment(["CLAUDECODE": "1"], auth: .apiKey, key: "sk-ant-api03-x")
        XCTAssertEqual(nested["ANTHROPIC_API_KEY"], "sk-ant-api03-x")
        // Key mode without a key fails instead of quietly using the subscription.
        XCTAssertThrowsError(try ClaudeCodeExecutor.environment(["HOME": "/h"], auth: .apiKey)) {
            XCTAssertEqual($0 as? ClaudeAuthError, .missingKey)
        }
    }

    func testCodexIsFoundInTheChatGPTAppAndNamedByTheAgentEnum() throws {
        let app = root.appendingPathComponent("Applications/ChatGPT.app/Contents/Resources/codex-cli/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let binary = app.appendingPathComponent("codex")
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let defaults = UserDefaults(suiteName: "secretary-test-\(UUID().uuidString)")!
        XCTAssertEqual(CodexExecutor.locate(environment: ["PATH": app.path], defaults: defaults, home: root)?.path, binary.path)
        XCTAssertEqual(CodexExecutor.locate(environment: ["WIMM_CODEX_PATH": binary.path], defaults: defaults, home: root)?.path, binary.path)
        XCTAssertEqual(SecretaryAgent.allCases.map(\.rawValue), ["codex", "claude"])
        XCTAssertEqual(SecretaryAgent.codex.displayName, "ChatGPT (Codex)")
        XCTAssertEqual(try SecretaryAgent.codex.program(environment: ["WIMM_CODEX_PATH": binary.path]).path, binary.path)
    }

    func testWimmCLINeverResolvesToTheCopyInsideTheApp() throws {
        let dir = root.appendingPathComponent("Wimm.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inside = dir.appendingPathComponent("WimmCLI")
        try Data().write(to: inside)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inside.path)
        XCTAssertNil(SecretaryCLICheck.locate(environment: [:], appBundle: nil, runningExecutable: inside, home: root))

        let sibling = root.appendingPathComponent("WimmCLI.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data().write(to: sibling.appendingPathComponent("WimmCLI"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sibling.appendingPathComponent("WimmCLI").path)
        XCTAssertEqual(SecretaryCLICheck.locate(environment: [:], appBundle: root.appendingPathComponent("Wimm.app"),
                                                         runningExecutable: inside, home: root)?.path,
                       sibling.appendingPathComponent("WimmCLI").standardizedFileURL.path)
    }

    func testAnAppTakesTheInstalledCLIBeforeACopyLeftBesideItAndACLITakesItself() throws {
        func executable(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.standardizedFileURL
        }
        let sibling = try executable("apps/WimmCLI.app/Contents/MacOS/WimmCLI")
        let studio = root.appendingPathComponent("apps/Wimm Studio.app")
        let studioBinary = studio.appendingPathComponent("Contents/MacOS/wimm-studio")
        func located(running: URL) -> String? {
            SecretaryCLICheck.locate(environment: [:], appBundle: running == studioBinary ? studio : nil,
                                              runningExecutable: running, home: root)?.path
        }
        XCTAssertEqual(located(running: studioBinary), sibling.path)
        let installed = try executable(".local/share/wimm/WimmCLI")
        XCTAssertEqual(located(running: studioBinary), installed.path)
        let development = try executable("build/debug/WimmCLI")
        XCTAssertEqual(located(running: development), development.path)
        XCTAssertEqual(SecretaryCLICheck.locate(environment: ["WIMM_CLI_PATH": sibling.path], appBundle: studio,
                                                         runningExecutable: studioBinary, home: root)?.path, sibling.path)
    }
}
