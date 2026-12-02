#if os(macOS) && canImport(FluidAudio)
import Darwin
import Foundation
@preconcurrency import FluidAudio

/// Entrypoint for the standalone `WimmParakeet` helper executable.
///
/// Keeping Parakeet in a dedicated, rarely-rebuilt executable preserves macOS's per-executable
/// Core ML / ANE compiled cache (`ANECompilerService`) across every Studio and CLI rebuild,
/// reducing warm-up after updates from ~45–140 s (or 15 min on battery) down to ~0.5 s.
public enum ParakeetWorkerServer {
    public static func run(arguments: [String]) async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(arguments.dropFirst())
        if args.contains("--version") {
            print("wimm-parakeet protocol=\(ParakeetWorkerProtocol.version)")
            return 0
        }
        if let warmIndex = args.firstIndex(of: "--warm") {
            let variant = (warmIndex + 1 < args.count && !args[warmIndex + 1].hasPrefix("-"))
                ? args[warmIndex + 1]
                : "ultra"
            return await runWarm(variant: variant)
        }
        if args.isEmpty || args.first == "serve" {
            return await runServe()
        }
        fputs("Usage: WimmParakeet [serve | --warm [ultra|v3] | --version]\n", stderr)
        return 2
    }

    private static func runWarm(variant: String) async -> Int32 {
        guard let version = ParakeetModelLoader.version(for: variant) else {
            fputs("Unknown Parakeet variant: \(variant)\n", stderr)
            return 2
        }
        guard ParakeetModelLoader.isInstalled(version: version) else {
            fputs("[WimmParakeet] \(variant) is not installed on disk; skipping warm-up.\n", stderr)
            return 0
        }
        do {
            guard let loaded = try await ParakeetModelLoader.load(version: version, onlyIfInstalled: true) else {
                return 0
            }
            let t = loaded.timings
            print(String(format: "[WimmParakeet] warmed %@ in %.2fs (files %.2fs, compile/load %.2fs, manager %.2fs)",
                         variant, t.totalSeconds, t.filesSeconds, t.compileAndLoadSeconds, t.managerSeconds))
            await loaded.manager.cleanup()
            return 0
        } catch {
            fputs("[WimmParakeet] warm-up failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func runServe() async -> Int32 {
        // Dedicate a private FD for the framed binary protocol and send stdout to stderr so
        // Core ML / FluidAudio console output can never corrupt protocol frames.
        let outFD = dup(STDOUT_FILENO)
        guard outFD >= 0 else { return 1 }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        defer { close(outFD) }

        let state = WorkerState()
        while true {
            let request: ParakeetWorkerRequest
            let samples: [Float]
            do {
                (request, samples) = try ParakeetFrameIO.readRequest(from: STDIN_FILENO)
            } catch ParakeetFrameError.eof {
                await state.unloadAll()
                return 0
            } catch {
                fputs("[WimmParakeet] read error: \(error.localizedDescription)\n", stderr)
                await state.unloadAll()
                return 1
            }

            let response = await state.handle(request, samples: samples)
            do {
                try ParakeetFrameIO.writeResponse(response, to: outFD)
            } catch {
                fputs("[WimmParakeet] write error: \(error.localizedDescription)\n", stderr)
                await state.unloadAll()
                return 1
            }
        }
    }
}

private actor WorkerState {
    private var managers: [AsrModelVersion: AsrManager] = [:]

    func unloadAll() async {
        let all = managers
        managers.removeAll()
        for manager in all.values {
            await manager.cleanup()
        }
    }

    func handle(_ request: ParakeetWorkerRequest, samples: [Float]) async -> ParakeetWorkerResponse {
        switch request.op {
        case .ping:
            let variant = request.variant ?? "ultra"
            let loaded = ParakeetModelLoader.version(for: variant).map { managers[$0] != nil } ?? false
            return ParakeetWorkerResponse(id: request.id, ok: true, loaded: loaded)

        case .unload:
            if let variant = request.variant, let version = ParakeetModelLoader.version(for: variant) {
                let manager = managers.removeValue(forKey: version)
                await manager?.cleanup()
            } else {
                await unloadAll()
            }
            return ParakeetWorkerResponse(id: request.id, ok: true, loaded: false)

        case .preload:
            let variant = request.variant ?? "ultra"
            guard let version = ParakeetModelLoader.version(for: variant) else {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: "Unknown Parakeet variant: \(variant)")
            }
            if managers[version] != nil {
                return ParakeetWorkerResponse(id: request.id, ok: true, loaded: true)
            }
            do {
                let result = try await runAtQoS(request.qos ?? .utility) {
                    try await ParakeetModelLoader.load(
                        version: version,
                        onlyIfInstalled: request.onlyIfInstalled ?? false)
                }
                guard let loaded = result else {
                    return ParakeetWorkerResponse(id: request.id, ok: true, loaded: false)
                }
                managers[version] = loaded.manager
                return ParakeetWorkerResponse(id: request.id, ok: true, loaded: true, timings: loaded.timings)
            } catch {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: error.localizedDescription)
            }

        case .file:
            let variant = request.variant ?? "ultra"
            guard let version = ParakeetModelLoader.version(for: variant) else {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: "Unknown Parakeet variant: \(variant)")
            }
            guard let path = request.path, !path.isEmpty else {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: "Missing audio file path")
            }
            let qos = request.qos ?? .utility
            do {
                let (manager, timings) = try await ensureManager(version: version, qos: qos)
                let language = ParakeetModelLoader.scriptLanguage(for: request.language ?? "Auto")
                let result = try await runAtQoS(qos) {
                    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                    return try await manager.transcribe(
                        URL(fileURLWithPath: path),
                        decoderState: &state,
                        language: language)
                }
                return makeTranscriptResponse(id: request.id, result: result, timings: timings)
            } catch {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: error.localizedDescription)
            }

        case .samples:
            let variant = request.variant ?? "ultra"
            guard let version = ParakeetModelLoader.version(for: variant) else {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: "Unknown Parakeet variant: \(variant)")
            }
            let qos = request.qos ?? .default
            do {
                let (manager, timings) = try await ensureManager(version: version, qos: qos)
                let language = ParakeetModelLoader.scriptLanguage(for: request.language ?? "Auto")
                let result = try await runAtQoS(qos) {
                    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                    return try await manager.transcribe(
                        samples,
                        decoderState: &state,
                        language: language)
                }
                return makeTranscriptResponse(id: request.id, result: result, timings: timings)
            } catch {
                return ParakeetWorkerResponse(id: request.id, ok: false, error: error.localizedDescription)
            }
        }
    }

    private func ensureManager(
        version: AsrModelVersion,
        qos: ParakeetWorkerQoS
    ) async throws -> (AsrManager, ParakeetLoadTimings?) {
        if let existing = managers[version] { return (existing, nil) }
        guard let loaded = try await runAtQoS(qos, operation: {
            try await ParakeetModelLoader.load(version: version, onlyIfInstalled: false)
        }) else {
            throw NSError(domain: "WimmParakeet", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Parakeet model could not be loaded"])
        }
        managers[version] = loaded.manager
        return (loaded.manager, loaded.timings)
    }

    private func makeTranscriptResponse(
        id: UInt64,
        result: ASRResult,
        timings: ParakeetLoadTimings?
    ) -> ParakeetWorkerResponse {
        let tokens = (result.tokenTimings ?? []).map {
            ParakeetWorkerToken(
                token: $0.token,
                startTime: $0.startTime,
                endTime: $0.endTime,
                confidence: $0.confidence)
        }
        return ParakeetWorkerResponse(
            id: id,
            ok: true,
            loaded: true,
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            confidence: result.confidence,
            audioSeconds: result.duration,
            processingTime: result.processingTime,
            tokens: tokens,
            timings: timings)
    }
}

private func runAtQoS<T: Sendable>(
    _ qos: ParakeetWorkerQoS,
    operation: @Sendable () async throws -> T
) async throws -> T {
    if #available(macOS 15, *), qos != .default {
        let executor = qos == .background ? WorkerExecutor.background : WorkerExecutor.utility
        return try await withTaskExecutorPreference(executor, operation: operation)
    }
    return try await operation()
}

@available(macOS 15, *)
private final class WorkerExecutor: TaskExecutor {
    static let background = WorkerExecutor(qos: .background)
    static let utility = WorkerExecutor(qos: .utility)
    private let queue: DispatchQueue
    private let qos: DispatchQoS

    private init(qos: DispatchQoS) {
        self.qos = qos
        queue = DispatchQueue(label: "app.wimm.parakeet-worker.\(qos.qosClass)", qos: qos, attributes: .concurrent)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async(qos: qos, flags: [.detached, .enforceQoS]) {
            job.runSynchronously(on: executor)
        }
    }
}
#endif
