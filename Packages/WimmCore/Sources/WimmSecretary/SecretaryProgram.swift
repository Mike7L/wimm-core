import Foundation
import WimmInfrastructure

/// One start of an agent's program: the prompt goes in on stdin, and each line of stdout is handed on as it comes.
struct SecretaryProgram: Sendable {
    let program: URL
    let arguments: [String]
    let directory: URL
    /// For the prompt while it is given over.
    let scratch: URL
    let stdin: String
    /// Then it is stopped.
    let seconds: Double

    struct Outcome: Sendable {
        let status: Int32
        let isSignaled: Bool
        let isTimedOut: Bool
        let stderr: String
        /// Its answer could not be read to the end.
        let broken: String?
    }

    /// An agent started from inside a Claude Code session must not look nested.
    static func environment(_ inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = inherited
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let current = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        environment["PATH"] = (current + extra.filter { !current.contains($0) }).joined(separator: ":")
        return environment
    }

    /// Throws only when nothing was started. A cancelled task stops the program.
    func run(environment: [String: String], line: (String) throws -> Void) async throws -> Outcome {
        #if os(macOS)
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        let input = try unlinkedInput()
        defer { try? input.close() }
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        try Task.checkCancellation()
        // The mode may have changed while the request was made.
        try PrivateMode.checkCloudEgress(provider: program.lastPathComponent)
        let end = try ProcessEnd(starting: process)

        let stderr = Task.detached { String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        let deadline = Task.detached { [seconds] in
            try await Task.sleep(for: .seconds(seconds))
            guard process.isRunning else { return false }
            Self.stop(process)
            return true
        }
        var broken: String?
        do {
            try await withTaskCancellationHandler {
                // `bytes.lines` would also end a line at U+2028, which JSON may hold as it is.
                for try await text in ByteLines(output.fileHandleForReading.bytes) { try line(text) }
            } onCancel: {
                Self.stop(process)
            }
        } catch {
            broken = error is CancellationError ? nil : error.localizedDescription
            Self.stop(process)
        }
        await end.wait()
        deadline.cancel()
        return Outcome(status: process.terminationStatus, isSignaled: process.terminationReason == .uncaughtSignal,
                       isTimedOut: (try? await deadline.value) ?? false,
                       stderr: await stderr.value.trimmingCharacters(in: .whitespacesAndNewlines), broken: broken)
        #else
        throw SecretaryError.unsupportedPlatform
        #endif
    }

    #if os(macOS)
    /// A large packet can fill a pipe before the program starts to read. A file without a name also lets it end early
    /// without a broken pipe.
    private func unlinkedInput() throws -> FileHandle {
        let file = scratch.appendingPathComponent("stdin-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let input = try FileHandle(forUpdating: file)
        try input.write(contentsOf: Data(stdin.utf8))
        try input.seek(toOffset: 0)
        return input
    }

    /// Asks first: an agent that has the time still reports what it spent.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
    #endif
}
