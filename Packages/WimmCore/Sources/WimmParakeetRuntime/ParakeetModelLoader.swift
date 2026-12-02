import Foundation
#if canImport(FluidAudio)
@preconcurrency import FluidAudio
#endif

/// Phase breakdown for loading a Parakeet model, matching the `[Parakeet] ... loaded in ...` log.
public struct ParakeetLoadTimings: Codable, Sendable, Equatable {
    public let totalSeconds: Double
    public let filesSeconds: Double
    public let compileAndLoadSeconds: Double
    public let managerSeconds: Double

    public init(
        totalSeconds: Double,
        filesSeconds: Double,
        compileAndLoadSeconds: Double,
        managerSeconds: Double
    ) {
        self.totalSeconds = totalSeconds
        self.filesSeconds = filesSeconds
        self.compileAndLoadSeconds = compileAndLoadSeconds
        self.managerSeconds = managerSeconds
    }
}

#if canImport(FluidAudio)
/// Loads Parakeet `AsrManager` instances with the fast local path (`AsrModels.loadLocal`) when
/// model files are already on disk, falling back to `AsrModels.load` for recovery/downloads.
///
/// Kept in `WimmParakeetRuntime` (depending only on `FluidAudio`) so the standalone macOS
/// `WimmParakeet` helper executable never rebuilds when Wimm app or domain code changes,
/// preserving macOS's per-executable Core ML / Neural Engine compiled cache across Studio updates.
public enum ParakeetModelLoader {
    public static func version(for variant: String) -> AsrModelVersion? {
        switch variant.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ultra": return .ultra
        case "v3": return .v3
        default: return nil
        }
    }

    public static func scriptLanguage(for appLanguage: String) -> Language? {
        let lower = appLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("ru") || lower == "русский" { return .russian }
        if lower.hasPrefix("en") { return .english }
        if lower.hasPrefix("de") || lower == "german" || lower == "deutsch" { return .german }
        if lower.hasPrefix("uk") || lower == "ukrainian" { return .ukrainian }
        return nil
    }

    public static func isInstalled(version: AsrModelVersion) -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
    }

    /// Loads `version` into a fresh `AsrManager`. Returns `nil` only when `onlyIfInstalled` is
    /// true and the model files are not yet on disk.
    public static func load(
        version: AsrModelVersion,
        onlyIfInstalled: Bool = false
    ) async throws -> (manager: AsrManager, timings: ParakeetLoadTimings)? {
        let started = Date()
        let directory: URL
        if onlyIfInstalled {
            let cached = AsrModels.defaultCacheDirectory(for: version)
            guard AsrModels.modelsExist(at: cached, version: version) else { return nil }
            directory = cached
        } else {
            directory = try await AsrModels.download(version: version)
        }
        let checked = Date()

        let models: AsrModels
        do {
            // Direct local load skips 4× ModelHub manifest checks and the multifunction
            // encoder-ladder probe (Ultra is a single-function encoder), cutting warm load
            // from ~1.3–3.6 s down to ~0.5 s.
            models = try AsrModels.loadLocal(from: directory, version: version)
        } catch {
            if onlyIfInstalled { throw error }
            // Full ModelHub path retains automatic corruption recovery and re-download.
            models = try await AsrModels.load(from: directory, version: version)
        }
        let compiled = Date()

        let manager = AsrManager(config: ASRConfig(
            tdtConfig: TdtConfig(blankId: version.blankId),
            encoderHiddenSize: version.encoderHiddenSize))
        try await manager.loadModels(models)
        let finished = Date()

        let timings = ParakeetLoadTimings(
            totalSeconds: finished.timeIntervalSince(started),
            filesSeconds: checked.timeIntervalSince(started),
            compileAndLoadSeconds: compiled.timeIntervalSince(checked),
            managerSeconds: finished.timeIntervalSince(compiled)
        )
        return (manager, timings)
    }
}
#endif
