#if os(macOS)
import Darwin
import Foundation
import WimmDomain
import WimmTeraRuntime

/// Manages the standalone `WimmTera` helper process on macOS.
///
/// Running TeraTTSv2 inside a dedicated, rarely-rebuilt helper executable keeps its Mach-O bytes
/// and code signature unchanged across Studio and CLI rebuilds. macOS's `ANECompilerService` keys
/// compiled Neural Engine programs on the calling executable's path and signature, so launches
/// after updates hit the OS cache (~0.5–1 s) instead of recompiling all Core ML models from
/// scratch (~32 s).
actor TeraWorkerClient {
    static let shared = TeraWorkerClient()

    private struct Session {
        let process: Process
        let inPipe: Pipe
        let outPipe: Pipe
        let writeFD: Int32
        let readFD: Int32
    }

    private let executableProvider: @Sendable () -> URL?
    private let ioQueue = DispatchQueue(label: "app.wimm.tera-worker-client.io", qos: .userInitiated)
    private var session: Session?
    private var loaded = false
    private var nextID: UInt64 = 1
    /// Serializes wire I/O across actor suspension points so frames on the pipe can never interleave.
    private var inFlight: Task<Void, Never>?

    init(executableProvider: @escaping @Sendable () -> URL? = { TeraWorkerClient.locateHelper() }) {
        self.executableProvider = executableProvider
    }

    /// Resolves the installed `WimmTera` helper executable, or `nil` when unavailable or
    /// explicitly disabled via `WIMM_TERA_IN_PROCESS=1`.
    static func locateHelper(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        runningExecutable: URL? = Bundle.main.executableURL,
        home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        isTestProcess: Bool = StoragePaths.isTestProcess
    ) -> URL? {
        if let disabled = environment["WIMM_TERA_IN_PROCESS"]?.lowercased(),
           ["1", "true", "yes"].contains(disabled) {
            return nil
        }
        if let explicit = environment["WIMM_TERA_HELPER"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit).standardizedFileURL
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        // Unit tests stay isolated unless they explicitly point WIMM_TERA_HELPER at a binary.
        if isTestProcess { return nil }

        var candidates: [URL] = [
            home.appendingPathComponent(".local/share/wimm/WimmTera"),
        ]
        if let runningExecutable {
            candidates.append(runningExecutable.deletingLastPathComponent().appendingPathComponent("WimmTera"))
        }
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }?
            .standardizedFileURL
    }

    var isAvailable: Bool { executableProvider() != nil }

    var isLoaded: Bool {
        guard let session, session.process.isRunning else { return false }
        return loaded
    }

    func prepare(
        modelDirectory: URL,
        qos: TeraWorkerQoS,
        warmAccentor: Bool = false,
        warmSynth: Bool = false
    ) async throws -> TeraLoadTimings? {
        let (response, _) = try await send(
            op: .prepare,
            modelDir: modelDirectory.path,
            qos: qos,
            warmAccentor: warmAccentor,
            warmSynth: warmSynth,
            terminateOnCancel: true
        )
        if response.loaded == true {
            loaded = true
            await LocalModelResources.used("tera") { await self.unload() }
        }
        return response.timings
    }

    func synthesize(
        text: String,
        voice: String,
        speed: Float,
        seed: UInt64,
        modelDirectory: URL,
        qos: TeraWorkerQoS = .default
    ) async throws -> (samples: [Float], synthSeconds: Double, timings: TeraLoadTimings?) {
        let (response, samples) = try await send(
            op: .synthesize,
            modelDir: modelDirectory.path,
            text: text,
            voice: voice,
            speed: speed,
            seed: seed,
            qos: qos,
            terminateOnCancel: false
        )
        loaded = true
        await LocalModelResources.used("tera") { await self.unload() }
        return (samples, response.synthSeconds ?? 0, response.timings)
    }

    func unload() async {
        loaded = false
        guard session != nil else { return }
        // Terminating the helper immediately returns 100% of Core ML / ANE memory to macOS;
        // respawning later hits the OS ANE cache in ~0.5–1 s.
        terminateSession()
    }

    func shutdown() {
        loaded = false
        terminateSession()
    }

    private func send(
        op: TeraWorkerOp,
        modelDir: String? = nil,
        text: String? = nil,
        voice: String? = nil,
        speed: Float? = nil,
        seed: UInt64? = nil,
        outPath: String? = nil,
        qos: TeraWorkerQoS? = nil,
        warmAccentor: Bool? = nil,
        warmSynth: Bool? = nil,
        terminateOnCancel: Bool
    ) async throws -> (TeraWorkerResponse, [Float]) {
        while let previous = inFlight {
            await previous.value
            try Task.checkCancellation()
        }

        var lastError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let activeSession = try ensureSession()
            let requestID = nextID
            nextID &+= 1
            let request = TeraWorkerRequest(
                id: requestID,
                op: op,
                modelDir: modelDir,
                text: text,
                voice: voice,
                speed: speed,
                seed: seed,
                outPath: outPath,
                qos: qos,
                warmAccentor: warmAccentor,
                warmSynth: warmSynth
            )

            do {
                let (response, samples) = try await performRoundTrip(
                    session: activeSession,
                    request: request,
                    terminateOnCancel: terminateOnCancel
                )
                guard response.id == requestID else {
                    terminateSession()
                    throw NSError(domain: "TeraWorkerClient", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Tera helper response ID mismatch"
                    ])
                }
                if !response.ok {
                    throw NSError(domain: "TeraWorkerClient", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: response.error ?? "Tera helper request failed"
                    ])
                }
                return (response, samples)
            } catch is CancellationError {
                throw CancellationError()
            } catch let frameError as TeraFrameError {
                terminateSession()
                if Task.isCancelled { throw CancellationError() }
                lastError = frameError
                if attempt == 0 {
                    log("[TeraSpeech] helper exited unexpectedly (\(frameError.localizedDescription)); restarting once")
                    continue
                }
                throw frameError
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        throw lastError ?? NSError(domain: "TeraWorkerClient", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Tera helper unavailable"
        ])
    }

    private func performRoundTrip(
        session: Session,
        request: TeraWorkerRequest,
        terminateOnCancel: Bool
    ) async throws -> (TeraWorkerResponse, [Float]) {
        let queue = ioQueue
        let writeFD = session.writeFD
        let readFD = session.readFD
        let process = session.process

        let ioTask = Task<(TeraWorkerResponse, [Float]), Error> {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try TeraFrameIO.writeRequest(request, to: writeFD)
                        let result = try TeraFrameIO.readResponse(from: readFD)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        inFlight = Task { _ = try? await ioTask.value }
        defer { inFlight = nil }

        return try await withTaskCancellationHandler {
            let result = try await ioTask.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            if terminateOnCancel, process.isRunning {
                process.terminate()
            }
        }
    }

    private func ensureSession() throws -> Session {
        if let session, session.process.isRunning {
            return session
        }
        terminateSession()
        guard let executable = executableProvider() else {
            throw NSError(domain: "TeraWorkerClient", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "WimmTera helper binary not found"
            ])
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["serve"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        // Inherit stderr so Core ML / worker diagnostics never deadlock a pipe buffer.
        process.standardError = FileHandle.standardError
        try process.run()
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        let writeFD = inPipe.fileHandleForWriting.fileDescriptor
        let readFD = outPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        let created = Session(
            process: process,
            inPipe: inPipe,
            outPipe: outPipe,
            writeFD: writeFD,
            readFD: readFD
        )
        self.session = created
        return created
    }

    private func terminateSession() {
        guard let session else { return }
        self.session = nil
        loaded = false
        try? session.inPipe.fileHandleForWriting.close()
        if session.process.isRunning {
            session.process.terminate()
        }
        try? session.outPipe.fileHandleForReading.close()
    }
}
#endif
