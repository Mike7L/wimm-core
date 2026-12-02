#if os(macOS)
import Darwin
import Foundation

/// Entrypoint for the standalone `WimmTera` helper executable.
///
/// Keeping TeraTTSv2 in a dedicated, rarely-rebuilt executable preserves macOS's per-executable
/// Core ML / ANE compiled cache (`ANECompilerService`) across every Studio and CLI rebuild,
/// eliminating the ~32 s cold compile on updates and keeping models resident across Studio Web
/// read-aloud chunks (~0.3–0.6 s per chunk instead of ~6 s).
public enum TeraWorkerServer {
    public static func run(arguments: [String]) async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(arguments.dropFirst())
        if args.contains("--version") {
            print("wimm-tera protocol=\(TeraWorkerProtocol.version)")
            return 0
        }
        if args.contains("--warm") {
            let dir = optionValue("--dir", in: args).map { URL(fileURLWithPath: $0, isDirectory: true) }
            return await runWarm(modelDirectory: dir)
        }
        if args.isEmpty || args.first == "serve" {
            return await runServe()
        }
        fputs("Usage: WimmTera [serve | --warm [--dir <path>] | --version]\n", stderr)
        return 2
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        let val = args[idx + 1]
        return val.hasPrefix("-") ? nil : val
    }

    private static func runWarm(modelDirectory: URL?) async -> Int32 {
        let dir = modelDirectory ?? TeraCoreEngine.defaultModelDirectory
        guard TeraCoreEngine.isInstalled(at: dir) else {
            fputs("[WimmTera] TeraTTSv2 bundle is not installed at \(dir.path); skipping warm-up.\n", stderr)
            return 0
        }
        do {
            // Prime all 6 Core ML models (4 TTS + nn_omograph_int8 + nn_accent) and run one short
            // utterance at default QoS so macOS populates its per-executable ANE bundle cache once.
            let (_, timings) = try await TeraCoreEngine.load(
                from: dir,
                warmAccentor: true,
                warmSynth: true
            )
            print(String(
                format: "[WimmTera] warmed in %.2fs (tts4 %.2fs, accentor %.2fs, synth %.2fs)",
                timings.totalSeconds,
                timings.ttsModelsSeconds,
                timings.accentorSeconds,
                timings.warmUpSeconds
            ))
            return 0
        } catch {
            fputs("[WimmTera] warm-up failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func runServe() async -> Int32 {
        // Dedicate a private FD for the framed binary protocol and redirect stdout to stderr so
        // Core ML / runtime logs can never corrupt protocol frames.
        let outFD = dup(STDOUT_FILENO)
        guard outFD >= 0 else { return 1 }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        defer { close(outFD) }

        let state = TeraWorkerState()
        while true {
            let request: TeraWorkerRequest
            do {
                request = try TeraFrameIO.readRequest(from: STDIN_FILENO)
            } catch TeraFrameError.eof {
                await state.unload()
                return 0
            } catch {
                fputs("[WimmTera] read error: \(error.localizedDescription)\n", stderr)
                await state.unload()
                return 1
            }

            let (response, samples) = await state.handle(request)
            do {
                try TeraFrameIO.writeResponse(response, samples: samples, to: outFD)
            } catch {
                fputs("[WimmTera] write error: \(error.localizedDescription)\n", stderr)
                await state.unload()
                return 1
            }
        }
    }
}

private actor TeraWorkerState {
    private var engine: TeraCoreEngine?
    private var loadedDirectoryPath: String?

    func unload() {
        engine = nil
        loadedDirectoryPath = nil
    }

    func handle(_ request: TeraWorkerRequest) async -> (TeraWorkerResponse, [Float]?) {
        switch request.op {
        case .ping:
            return (TeraWorkerResponse(id: request.id, ok: true, loaded: engine != nil), nil)

        case .unload:
            unload()
            return (TeraWorkerResponse(id: request.id, ok: true, loaded: false), nil)

        case .prepare:
            let dir = resolvedDirectory(request.modelDir)
            let qos = request.qos ?? .utility
            do {
                let (_, timings) = try await ensureEngine(
                    at: dir,
                    qos: qos,
                    warmAccentor: request.warmAccentor ?? false,
                    warmSynth: request.warmSynth ?? false
                )
                return (
                    TeraWorkerResponse(
                        id: request.id,
                        ok: true,
                        loaded: true,
                        sampleRate: Int(TeraCoreEngine.sampleRate),
                        timings: timings
                    ),
                    nil
                )
            } catch {
                return (TeraWorkerResponse(id: request.id, ok: false, error: error.localizedDescription), nil)
            }

        case .synthesize:
            guard let text = request.text else {
                return (TeraWorkerResponse(id: request.id, ok: false, error: "Missing text"), nil)
            }
            let dir = resolvedDirectory(request.modelDir)
            let qos = request.qos ?? .default
            let voice = request.voice ?? "ru_f2"
            let speed = request.speed ?? TeraCoreEngine.defaultSpeed
            let seed = request.seed ?? 1234
            do {
                let (activeEngine, timings) = try await ensureEngine(
                    at: dir,
                    qos: qos,
                    warmAccentor: false,
                    warmSynth: false
                )
                let synthStart = CFAbsoluteTimeGetCurrent()
                let samples: [Float] = try await runAtQoS(qos) {
                    try activeEngine.synthesize(text, voice: voice, speed: speed, seed: seed)
                }
                let synthElapsed = CFAbsoluteTimeGetCurrent() - synthStart
                let sampleRate = Int(TeraCoreEngine.sampleRate)
                let audioSeconds = Double(samples.count) / TeraCoreEngine.sampleRate

                if let outPath = request.outPath, !outPath.isEmpty {
                    let outURL = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath).standardizedFileURL
                    try TeraWAVWriter.writeMonoPCM16(samples: samples, sampleRate: sampleRate, to: outURL)
                    return (
                        TeraWorkerResponse(
                            id: request.id,
                            ok: true,
                            loaded: true,
                            sampleRate: sampleRate,
                            sampleCount: samples.count,
                            audioSeconds: audioSeconds,
                            synthSeconds: synthElapsed,
                            timings: timings
                        ),
                        nil
                    )
                }

                return (
                    TeraWorkerResponse(
                        id: request.id,
                        ok: true,
                        loaded: true,
                        sampleRate: sampleRate,
                        sampleCount: samples.count,
                        audioSeconds: audioSeconds,
                        synthSeconds: synthElapsed,
                        timings: timings
                    ),
                    samples
                )
            } catch {
                return (TeraWorkerResponse(id: request.id, ok: false, error: error.localizedDescription), nil)
            }
        }
    }

    private func resolvedDirectory(_ raw: String?) -> URL {
        if let raw, !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        return TeraCoreEngine.defaultModelDirectory.standardizedFileURL
    }

    private func ensureEngine(
        at directory: URL,
        qos: TeraWorkerQoS,
        warmAccentor: Bool,
        warmSynth: Bool
    ) async throws -> (TeraCoreEngine, TeraLoadTimings?) {
        let key = directory.standardizedFileURL.path
        if let existing = engine, loadedDirectoryPath == key {
            if warmAccentor {
                try await runAtQoS(qos) {
                    try existing.warmAccentor()
                }
            }
            return (existing, nil)
        }
        let loaded = try await runAtQoS(qos) {
            try await TeraCoreEngine.load(
                from: directory,
                warmAccentor: warmAccentor,
                warmSynth: warmSynth
            )
        }
        self.engine = loaded.engine
        self.loadedDirectoryPath = key
        return loaded
    }
}

private func runAtQoS<T: Sendable>(
    _ qos: TeraWorkerQoS,
    operation: @Sendable () async throws -> T
) async throws -> T {
    if #available(macOS 15, *), qos != .default {
        let executor = qos == .background ? TeraWorkerExecutor.background : TeraWorkerExecutor.utility
        return try await withTaskExecutorPreference(executor, operation: operation)
    }
    return try await operation()
}

@available(macOS 15, *)
private final class TeraWorkerExecutor: TaskExecutor {
    static let background = TeraWorkerExecutor(qos: .background)
    static let utility = TeraWorkerExecutor(qos: .utility)
    private let queue: DispatchQueue
    private let qos: DispatchQoS

    private init(qos: DispatchQoS) {
        self.qos = qos
        queue = DispatchQueue(label: "app.wimm.tera-worker.\(qos.qosClass)", qos: qos, attributes: .concurrent)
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
