#if os(macOS)
import Darwin
import Foundation
import WimmDomain
import WimmParakeetRuntime

/// Manages the standalone `WimmParakeet` helper process on macOS.
///
/// Running Parakeet inside a dedicated, rarely-rebuilt helper executable keeps its Mach-O bytes
/// and code signature unchanged across Studio and CLI rebuilds. macOS's `ANECompilerService` keys
/// compiled Neural Engine programs on the calling executable's path and signature, so every launch
/// after a Studio update hits the OS cache (~0.5 s) instead of recompiling `Encoder.mlmodelc`
/// from scratch (~45–140 s plugged in, up to 15 min on battery).
actor ParakeetWorkerClient {
    static let shared = ParakeetWorkerClient()

    private struct Session {
        let process: Process
        let inPipe: Pipe
        let outPipe: Pipe
        let writeFD: Int32
        let readFD: Int32
    }

    private let executableProvider: @Sendable () -> URL?
    private let ioQueue = DispatchQueue(label: "app.wimm.parakeet-worker-client.io", qos: .userInitiated)
    private var session: Session?
    private var loadedVariants: Set<String> = []
    private var nextID: UInt64 = 1
    /// Serializes wire I/O across actor suspension points so frames on the pipe can never interleave.
    private var inFlight: Task<Void, Never>?

    init(executableProvider: @escaping @Sendable () -> URL? = { ParakeetWorkerClient.locateHelper() }) {
        self.executableProvider = executableProvider
    }

    /// Resolves the installed `WimmParakeet` helper executable, or `nil` when unavailable or
    /// explicitly disabled via `WIMM_PARAKEET_IN_PROCESS=1`.
    static func locateHelper(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        runningExecutable: URL? = Bundle.main.executableURL,
        home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        isTestProcess: Bool = StoragePaths.isTestProcess
    ) -> URL? {
        if let disabled = environment["WIMM_PARAKEET_IN_PROCESS"]?.lowercased(),
           ["1", "true", "yes"].contains(disabled) {
            return nil
        }
        if let explicit = environment["WIMM_PARAKEET_HELPER"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit).standardizedFileURL
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        // Unit tests stay isolated unless they explicitly point WIMM_PARAKEET_HELPER at a binary.
        if isTestProcess { return nil }

        var candidates: [URL] = [
            home.appendingPathComponent(".local/share/wimm/WimmParakeet"),
        ]
        if let runningExecutable {
            candidates.append(runningExecutable.deletingLastPathComponent().appendingPathComponent("WimmParakeet"))
        }
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }?
            .standardizedFileURL
    }

    var isAvailable: Bool { executableProvider() != nil }

    func isLoaded(_ variant: String) -> Bool {
        guard let session, session.process.isRunning else { return false }
        return loadedVariants.contains(variant)
    }

    func preload(
        variant: String,
        onlyIfInstalled: Bool,
        qos: ParakeetWorkerQoS
    ) async throws -> ParakeetLoadTimings? {
        let response = try await send(
            op: .preload,
            variant: variant,
            onlyIfInstalled: onlyIfInstalled,
            qos: qos,
            terminateOnCancel: true)
        if response.loaded == true {
            loadedVariants.insert(variant)
            await LocalModelResources.used("parakeet:\(variant)") { await self.unload(variant) }
        }
        return response.timings
    }

    func transcribeFile(
        at fileURL: URL,
        variant: String,
        language: String,
        qos: ParakeetWorkerQoS
    ) async throws -> (transcript: ParakeetTranscript, processingTime: Double, loadTimings: ParakeetLoadTimings?) {
        let response = try await send(
            op: .file,
            variant: variant,
            language: language,
            path: fileURL.path,
            qos: qos,
            terminateOnCancel: true)
        loadedVariants.insert(variant)
        await LocalModelResources.used("parakeet:\(variant)") { await self.unload(variant) }
        return (
            transcript: makeTranscript(from: response),
            processingTime: response.processingTime ?? 0,
            loadTimings: response.timings
        )
    }

    func transcribeSamples(
        _ samples: [Float],
        variant: String,
        language: String,
        qos: ParakeetWorkerQoS
    ) async throws -> (transcript: ParakeetTranscript, loadTimings: ParakeetLoadTimings?) {
        let response = try await send(
            op: .samples,
            variant: variant,
            language: language,
            qos: qos,
            samples: samples,
            terminateOnCancel: false)
        loadedVariants.insert(variant)
        await LocalModelResources.used("parakeet:\(variant)") { await self.unload(variant) }
        return (makeTranscript(from: response), response.timings)
    }

    func unload(_ variant: String) async {
        loadedVariants.remove(variant)
        guard session != nil else { return }
        if loadedVariants.isEmpty {
            // Terminating the helper immediately returns 100% of Core ML / ANE memory to macOS;
            // respawning later hits the OS ANE cache in ~0.5 s.
            terminateSession()
            return
        }
        _ = try? await send(op: .unload, variant: variant, qos: .utility, terminateOnCancel: true)
    }

    func shutdown() {
        loadedVariants.removeAll()
        terminateSession()
    }

    private func makeTranscript(from response: ParakeetWorkerResponse) -> ParakeetTranscript {
        let tokens = (response.tokens ?? []).map {
            ParakeetModel.TimedToken(
                token: $0.token,
                startTime: $0.startTime,
                endTime: $0.endTime,
                confidence: $0.confidence)
        }
        return ParakeetTranscript(
            text: response.text ?? "",
            confidence: response.confidence ?? 0,
            audioSeconds: response.audioSeconds ?? 0,
            timedWords: ParakeetModel.timedWords(from: tokens))
    }

    private func send(
        op: ParakeetWorkerOp,
        variant: String? = nil,
        language: String? = nil,
        path: String? = nil,
        onlyIfInstalled: Bool? = nil,
        qos: ParakeetWorkerQoS? = nil,
        samples: [Float]? = nil,
        terminateOnCancel: Bool
    ) async throws -> ParakeetWorkerResponse {
        // Wait for any previous wire exchange to finish before starting the next one.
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
            let request = ParakeetWorkerRequest(
                id: requestID,
                op: op,
                variant: variant,
                language: language,
                path: path,
                onlyIfInstalled: onlyIfInstalled,
                qos: qos,
                sampleCount: samples?.count)

            do {
                let response = try await performRoundTrip(
                    session: activeSession,
                    request: request,
                    samples: samples,
                    terminateOnCancel: terminateOnCancel)
                guard response.id == requestID else {
                    terminateSession()
                    throw NSError(domain: "ParakeetWorkerClient", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Parakeet helper response ID mismatch"])
                }
                if !response.ok {
                    throw NSError(domain: "ParakeetWorkerClient", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: response.error ?? "Parakeet helper request failed"])
                }
                return response
            } catch is CancellationError {
                throw CancellationError()
            } catch let frameError as ParakeetFrameError {
                // Broken pipe / unexpected helper exit: drop the dead session. If the caller
                // cancelled (triggering terminateOnCancel), surface CancellationError instead of retrying.
                terminateSession()
                if Task.isCancelled { throw CancellationError() }
                lastError = frameError
                if attempt == 0 {
                    log("[Parakeet] helper exited unexpectedly (\(frameError.localizedDescription)); restarting once")
                    continue
                }
                throw frameError
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        throw lastError ?? NSError(domain: "ParakeetWorkerClient", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Parakeet helper unavailable"])
    }

    private func performRoundTrip(
        session: Session,
        request: ParakeetWorkerRequest,
        samples: [Float]?,
        terminateOnCancel: Bool
    ) async throws -> ParakeetWorkerResponse {
        let queue = ioQueue
        let writeFD = session.writeFD
        let readFD = session.readFD
        let process = session.process

        let ioTask = Task<ParakeetWorkerResponse, Error> {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try ParakeetFrameIO.writeRequest(request, samples: samples, to: writeFD)
                        let response = try ParakeetFrameIO.readResponse(from: readFD)
                        continuation.resume(returning: response)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        inFlight = Task { _ = try? await ioTask.value }
        defer { inFlight = nil }

        return try await withTaskCancellationHandler {
            let response = try await ioTask.value
            try Task.checkCancellation()
            return response
        } onCancel: {
            if terminateOnCancel, process.isRunning {
                // Closing the helper wakes any blocked read/write on the pipe immediately so the
                // next caller is not stuck behind a cancelled long file run or cold compile.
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
            throw NSError(domain: "ParakeetWorkerClient", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "WimmParakeet helper binary not found"])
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
        // Close the child-side ends in the parent immediately so an unexpected child exit
        // delivers EOF to readResponse instead of hanging on an open write descriptor.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        let writeFD = inPipe.fileHandleForWriting.fileDescriptor
        let readFD = outPipe.fileHandleForReading.fileDescriptor
        // Prevent SIGPIPE from killing the host app if the helper exits mid-write.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        let created = Session(
            process: process,
            inPipe: inPipe,
            outPipe: outPipe,
            writeFD: writeFD,
            readFD: readFD)
        self.session = created
        return created
    }

    private func terminateSession() {
        guard let session else { return }
        self.session = nil
        loadedVariants.removeAll()
        try? session.inPipe.fileHandleForWriting.close()
        if session.process.isRunning {
            session.process.terminate()
        }
        try? session.outPipe.fileHandleForReading.close()
    }
}
#endif
