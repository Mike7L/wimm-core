import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// `wimm-cli mcp` connects Wimm to an agent, which can then search and read the
/// notes and save a discussion as a new one. Register it once, e.g.
/// `claude mcp add wimm -- /path/to/WimmCLI mcp`. The server is the Rust program
/// `wimm`; it calls back `mcp-helper` and starts `transcript drain-queue`.
struct MCP: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the note library to an AI agent over MCP (stdio)"
    )

    @Flag(help: "Serve only temporary synthetic test tasks, without note tools or workers.")
    var taskProbe = false

    func run() throws {
        if !taskProbe {
            // Marks and requests live in `AgentState`, and the server never makes the folder.
            // A library named by hand is not made: the name may be mistyped.
            let base = StoragePaths.baseDirectory().path
            if ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]?.isEmpty == false,
               !FileManager.default.fileExists(atPath: base) {
                FileHandle.standardError.write(Data("mcp: the library folder \(base) does not exist\n".utf8))
                throw ExitCode.failure
            }
            try? FileManager.default.createDirectory(at: RetranscriptionQueue().directory, withIntermediateDirectories: true)
            // Requests left over from a worker that died (or a Mac that slept) resume.
            do {
                if try RetranscriptionQueue().hasQueued, let executable = Bundle.main.executableURL {
                    Self.startDetachedWorker(executable: executable)
                }
            } catch { FileHandle.standardError.write(Data("mcp: \(error.localizedDescription)\n".utf8)) }
        }
        // stdout is the protocol.
        let reason = MCPRustServer.takeOver(taskProbe: taskProbe)
        FileHandle.standardError.write(Data("mcp: \(reason)\n".utf8))
        throw ExitCode.failure
    }

    /// The document the document tools read: `WIMM_DOCUMENT`, else the one open in
    /// Studio (the app's defaults domain), else the conventional workspace file.
    /// Resolved per call, so a document chosen later is picked up.
    static func personalDocument() -> URL? {
        if let path = ProcessInfo.processInfo.environment["WIMM_DOCUMENT"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return PersonalDocumentLocation.current(defaults: UserDefaults(suiteName: appSettingsDefaultsDomain) ?? .standard)
    }

    /// Starts `transcript drain-queue` in a session of its own, through a shell
    /// that exits at once: the worker is reparented to launchd and outlives
    /// this server — and the agent session that would kill it. Its output goes
    /// to `AgentState/retranscription-worker.log`; stdout here is the protocol.
    static func startDetachedWorker(executable: URL) {
        let queue = RetranscriptionQueue()
        try? FileManager.default.createDirectory(at: queue.directory, withIntermediateDirectories: true)
        let logPath = queue.directory.appendingPathComponent("retranscription-worker.log").path
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "nohup \(quoted(executable.path)) transcript drain-queue </dev/null >>\(quoted(logPath)) 2>&1 &"

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        let argv: [UnsafeMutablePointer<CChar>?] = ["/bin/sh", "-c", command].map { (s: String) in strdup(s) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, environ) == 0 else {
            FileHandle.standardError.write(Data("mcp: could not start the retranscription worker\n".utf8))
            return
        }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}

/// Child half of `LibraryRecallSource`: recording paths on stdin, built notes on stdout.
struct MCPBuild: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp-build",
        abstract: "Internal: build notes for the secretary",
        shouldDisplay: false
    )

    @Flag(name: .long, help: "Include content fingerprints for secretary preparation")
    var fingerprints = false

    func run() async throws {
        await LibraryRecallSource.serveBuild(includeFingerprints: fingerprints)
    }
}
