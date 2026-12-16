import Darwin
import Foundation
import WimmDomain

/// Private JSON-lines connection to one bundled queue owner. No listening
/// socket, shell, prompt in argv or Swift fallback that can replay a run.
final class WimmWorker {
    struct Event: Decodable {
        let event: String
        let version: Int?
        /// The question a `herdr` answer belongs to.
        let call: Int?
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
    private let herdr: HerdrLink?

    /// `hc` replaces the Herdr tool the worker would find itself: tests only.
    /// `herdr` gets the worker's answers to Herdr questions and asks through this pipe.
    init(file: URL, fixture: URL?, hc: URL? = nil, herdr: HerdrLink? = nil,
         receive: @escaping @MainActor (Event?) -> Void) throws {
        self.herdr = herdr
        let path = file.deletingPathExtension().appendingPathExtension("sqlite3")
        var args = [path.path]
        if StoragePaths.isTestProcess {
            guard let fixture, let binary = ProcessInfo.processInfo.environment["WIMM_TEST_WORKER"] else {
                throw CocoaError(.fileNoSuchFile)
            }
            process.executableURL = URL(fileURLWithPath: binary)
            args += ["--synthetic", fixture.path]
            if let hc { args += ["--hc", hc.path] }
        } else {
            guard fixture == nil, hc == nil else { throw CocoaError(.fileReadNoPermission) }
            process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/wimm-worker")
        }
        let input = Pipe(), output = Pipe()
        process.arguments = args
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // The worker's own run clears its environment; `hc` (Herdr) gets this one:
        // where its core listens and what ssh needs to reach another machine.
        var environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH", "SSH_AUTH_SOCK", "HC_SOCKET", "XDG_RUNTIME_DIR",
             "XDG_STATE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "WIMM_TEST_MODE"].contains($0.key)
        }
        // A worker started by a test never finds the real `agy` or `hc` by itself.
        if StoragePaths.isTestProcess { environment["WIMM_TEST_MODE"] = "1" }
        process.environment = environment
        let writer = input.fileHandleForWriting
        self.writer = writer
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        herdr?.connect { [writes] data in
            writes.async {
                do { try writer.write(contentsOf: data) } catch { try? writer.close() }
            }
        }
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer {
                herdr?.disconnect()
                DispatchQueue.main.async { receive(nil) }
            }
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                guard !chunk.isEmpty else { return }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    guard let event = try? JSONDecoder().decode(Event.self, from: buffer[..<end]) else { return }
                    // A Herdr answer goes to whoever waits for it, off the main actor.
                    if event.event == "herdr" {
                        if let call = event.call { herdr?.answer(call, Data(buffer[..<end])) }
                    } else {
                        DispatchQueue.main.async { receive(event) }
                    }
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
        herdr?.disconnect()
        // EOF asks Rust to stop the child group. Never kill its supervisor first.
        writes.async { [writer] in try? writer.close() }
    }
}
