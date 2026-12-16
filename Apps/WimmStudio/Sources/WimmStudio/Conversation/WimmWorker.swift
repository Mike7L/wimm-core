import Darwin
import Foundation
import WimmDomain

/// Private JSON-lines connection to one bundled queue owner. No listening
/// socket, shell, prompt in argv or Swift fallback that can replay a run.
final class WimmWorker {
    struct Event: Decodable {
        let event: String
        let version: Int?
        let job: VikJob?
        let record: ExecutionRecord?
    }
    struct Command: Encodable {
        let op: String
        var id: UUID?
        var job: VikJob?
        var record: ExecutionRecord?
    }

    private let process = Process()
    private let writer: FileHandle
    private let writes = DispatchQueue(label: "wimm.worker.stdin")

    init(file: URL, fixture: URL?, receive: @escaping @MainActor (Event?) -> Void) throws {
        let path = file.deletingPathExtension().appendingPathExtension("sqlite3")
        var args = [path.path]
        if StoragePaths.isTestProcess {
            guard let fixture, let binary = ProcessInfo.processInfo.environment["WIMM_TEST_WORKER"] else {
                throw CocoaError(.fileNoSuchFile)
            }
            process.executableURL = URL(fileURLWithPath: binary)
            args += ["--synthetic", fixture.path]
        } else {
            guard fixture == nil else { throw CocoaError(.fileReadNoPermission) }
            process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/wimm-worker")
        }
        let input = Pipe(), output = Pipe()
        process.arguments = args
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "TMPDIR", "LANG", "WIMM_TEST_MODE"].contains($0.key)
        }
        writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { DispatchQueue.main.async { receive(nil) } }
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                guard !chunk.isEmpty else { return }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    guard let event = try? JSONDecoder().decode(Event.self, from: buffer[..<end]) else { return }
                    DispatchQueue.main.async { receive(event) }
                    buffer.removeSubrange(...end)
                }
                guard buffer.count <= 2 * 1024 * 1024 else { return }
            }
        }
    }

    func send(_ op: String, id: UUID? = nil, job: VikJob? = nil, record: ExecutionRecord? = nil) {
        let command = Command(op: op, id: id, job: job, record: record)
        writes.async { [writer] in
            do {
                var data = try JSONEncoder().encode(command)
                data.append(10)
                try writer.write(contentsOf: data)
            } catch { try? writer.close() }
        }
    }

    deinit {
        // EOF asks Rust to stop the child group. Never kill its supervisor first.
        writes.async { [writer] in try? writer.close() }
    }
}
