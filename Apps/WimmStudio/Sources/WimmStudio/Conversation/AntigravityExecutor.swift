import Darwin
import Foundation
import WimmDomain
import WimmInfrastructure

struct VikExecution: Sendable {
    let folder: URL
    let prompt: String
    let conversation: String?
}

struct VikExecutionReport: Sendable {
    let conversation: String
    let text: String
}

protocol VikExecutor: Sendable {
    func run(_ request: VikExecution) async throws -> VikExecutionReport
}

enum AgyError: String, Error {
    case missing = "Не нашла agy. Установи Antigravity CLI."
    case failed = "Antigravity не вернул успешный ответ. Проверь вход в agy и разрешения проекта."
    case invalid = "Не удалось проверить ответ Antigravity."
    case large = "Ответ Antigravity слишком большой."
}

/// One user turn per process. Only an explicit continuation carries a conversation ID.
/// The prompt goes through stdin, never through the shell or the process list.
struct AntigravityExecutor: VikExecutor {
    var executable: URL?

    static var installed: URL? {
        guard !StoragePaths.isTestProcess else { return nil }
        return ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func run(_ request: VikExecution) async throws -> VikExecutionReport {
        guard let binary = executable ?? Self.installed else { throw AgyError.missing }
        let job = Job()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try job.execute(binary, request) })
                }
            }
        } onCancel: { job.stop() }
    }

    private final class Job: @unchecked Sendable {
        private let process = Process()
        private let lock = NSLock()
        private var stopped = false

        func stop() {
            lock.withLock {
                stopped = true
                guard process.isRunning else { return }
                let pid = process.processIdentifier
                // Only signal a group if this very child is its leader.
                if pid > 1, getpgid(pid) == pid { kill(-pid, SIGKILL) }
                else if pid > 1 { kill(pid, SIGKILL) }
            }
        }

        func execute(_ binary: URL, _ request: VikExecution) throws -> VikExecutionReport {
            let input = Pipe(), output = Pipe()
            let writer = input.fileHandleForWriting
            defer { try? writer.close(); try? output.fileHandleForReading.close() }
            var args = ["--input-format", "stream-json", "--output-format", "stream-json",
                        "--sandbox", "--disable-slash-commands", "--print-timeout", "15m"]
            if let id = request.conversation { args += ["--conversation", id] }
            process.executableURL = binary
            process.arguments = args
            process.currentDirectoryURL = request.folder
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            var environment = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            environment["PATH"] = [environment["PATH"] ?? "/usr/bin:/bin", "/opt/homebrew/bin",
                                   "/usr/local/bin", home + "/.local/bin"].joined(separator: ":")
            process.environment = environment
            let message: [String: Any] = ["event": "user", "message": ["content": request.prompt]]
            let line = try JSONSerialization.data(withJSONObject: message) + Data([10])
            guard line.count <= 16_384 else { throw AgyError.invalid }
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                try PrivateMode.checkCloudEgress(provider: "Antigravity")
                try process.run()
            }
            defer { if process.isRunning { stop() } }
            try PrivateMode.checkCloudEgress(provider: "Antigravity")
            try writer.write(contentsOf: line)
            try writer.close()
            var buffer = Data()
            var result: VikExecutionReport?
            let reader = output.fileHandleForReading
            while true {
                let chunk = reader.availableData
                buffer.append(chunk)
                if chunk.isEmpty { buffer.append(10) }
                while let end = buffer.firstIndex(of: 10) {
                    let event = buffer[..<end]
                    if !event.isEmpty, let report = try AntigravityExecutor.parse(event) {
                        guard result == nil else { throw AgyError.invalid }
                        result = report
                    }
                    buffer.removeSubrange(...end)
                }
                guard buffer.count < 8 * 1024 * 1024 else { throw AgyError.large }
                if chunk.isEmpty { break }
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0, let result else { throw AgyError.failed }
            guard request.conversation == nil || result.conversation == request.conversation else { throw AgyError.invalid }
            return result
        }
    }

    static func parse(_ line: Data) throws -> VikExecutionReport? {
        guard let event = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = event["event"] as? String else { throw AgyError.invalid }
        guard type == "result" else { return nil }
        guard let result = event["result"] as? [String: Any], result["status"] as? String == "SUCCESS"
        else { throw AgyError.failed }
        guard let id = result["conversation_id"] as? String, UUID(uuidString: id) != nil,
              let text = (result["response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { throw AgyError.invalid }
        guard text.utf8.count <= 256_000 else { throw AgyError.large }
        return VikExecutionReport(conversation: id, text: text)
    }
}
