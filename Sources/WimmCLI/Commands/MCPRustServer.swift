import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The MCP server is the Rust program `wimm` that `scripts/make_cli.sh` installs with this one.
/// What it writes is in `Rust/docs/adr-002-writes.md`.
///
/// `wimm-cli` stays the command an agent starts: a run also needs its `comments` and `secretary`,
/// and the Rust server its `mcp-helper` and `transcript drain-queue`.
enum MCPRustServer {
    static let environmentKey = "WIMM_MCP_RUST"

    /// Turns this process into the Rust server and does not return, or returns why it cannot.
    static func takeOver(taskProbe: Bool) -> String {
        let environment = ProcessInfo.processInfo.environment
        let path: String
        switch executable(named: environment[environmentKey], beside: Bundle.main.executableURL,
                          home: FileManager.default.homeDirectoryForCurrentUser) {
        case .success(let found): path = found
        case .failure(let missing): return missing.reason
        }
        var arguments = ["--library", StoragePaths.baseDirectory().path, "mcp"]
        // This very program is the helper of the server, not another copy on PATH.
        if let own = Bundle.main.executableURL { setenv("WIMM_SWIFT_CLI", own.path, 1) }
        if taskProbe {
            arguments.append("--task-probe")
        } else {
            // A session that names no tools gets all of them. Rust offers those that write only by
            // name, so here they are named.
            if environment[MCPRecallServer.toolsEnvironmentKey] == nil {
                let tools = MCPRecallServer.ordinaryTools + SecretaryDocumentTools.mcpTools(document: { nil }).map(\.name)
                setenv(MCPRecallServer.toolsEnvironmentKey, tools.joined(separator: ","), 1)
            }
            if let reason = obstacle(executable: path, arguments: arguments) { return "\(path) cannot serve: \(reason)" }
        }
        return "\(path) could not be started: \(String(cString: strerror(replaceProcess(with: [path] + arguments))))"
    }

    struct Missing: Error { let reason: String }

    /// The `wimm` that `name` gives by its absolute path, else the one beside this program, else the
    /// installed one: a development build and `WimmCLI.app` have none beside them.
    static func executable(named name: String?, beside own: URL?, home: URL) -> Result<String, Missing> {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            if name == "off" { return .failure(.init(reason: "\(environmentKey)=off: there is no Swift server any more; remove the setting")) }
            return name.hasPrefix("/") ? .success(name) : .failure(.init(reason: "\(environmentKey) is not an absolute path: \(name)"))
        }
        // `wimm-cli` on PATH is a link to the installed program.
        let folders = [own?.resolvingSymlinksInPath().deletingLastPathComponent(), home.appendingPathComponent(".local/share/wimm")]
        for folder in folders.compactMap({ $0 }) {
            // By its listed name: in `Wimm.app` the path `wimm` is also `Wimm`, the old Mac app.
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.contains("wimm") == true else { continue }
            let path = folder.appendingPathComponent("wimm").path
            if FileManager.default.isExecutableFile(atPath: path) { return .success(path) }
        }
        return .failure(.init(reason: "the server program `wimm` is not installed; run scripts/make_cli.sh"))
    }

    /// Why the Rust server cannot serve these tools; nil when it can.
    private static func obstacle(executable: String, arguments: [String]) -> String? {
        // The program itself says whether it can: an older one does not know the question.
        let check = Process(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
        check.executableURL = URL(fileURLWithPath: executable)
        check.arguments = arguments + ["--check"]
        check.standardInput = FileHandle.nullDevice
        check.standardOutput = FileHandle.nullDevice
        check.standardError = errors
        check.terminationHandler = { _ in ended.signal() }
        do { try check.run() } catch { return error.localizedDescription }
        guard ended.wait(timeout: .now() + 5) == .success else {
            kill(check.processIdentifier, SIGKILL)
            return "it did not answer within 5 seconds"
        }
        guard check.terminationReason == .exit, check.terminationStatus == 0 else {
            // What is there now: something the program left running may still hold the pipe.
            let pipe = errors.fileHandleForReading.fileDescriptor
            _ = fcntl(pipe, F_SETFL, O_NONBLOCK)
            var bytes = [UInt8](repeating: 0, count: 4_096)
            let count = read(pipe, &bytes, bytes.count)
            let said = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
            return said.split(separator: "\n").first.map(String.init) ?? "it ended with status \(check.terminationStatus)"
        }
        return nil
    }

    /// `execve` with a clean start: the same process ID, parent, environment and standard streams,
    /// no other open file, and no signal blocked by the thread that calls this. Returns the error.
    private static func replaceProcess(with command: [String]) -> Int32 {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        var streams: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&streams)
        defer { posix_spawn_file_actions_destroy(&streams) }
        for stream: Int32 in [0, 1, 2] { posix_spawn_file_actions_addinherit_np(&streams, stream) }
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, command[0], &streams, &attributes, argv, environ)
    }
}
