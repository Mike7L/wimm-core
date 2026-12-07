import CoreML
import CryptoKit
import Foundation
import WimmDomain
import WimmTeraRuntime
import zlib

public typealias RussianAccentor = WimmTeraRuntime.RussianAccentor
public typealias OmographTokenizer = WimmTeraRuntime.OmographTokenizer
public typealias RussianNumberExpander = WimmTeraRuntime.RussianNumberExpander

/// On-device Russian text-to-speech powered by TeraTTSv2 (`ru_f2` INT8) converted to
/// Core ML (`iOS 17+ / macOS 14+`) plus `RussianAccentor` (SQLite + Core ML homographs).
///
/// On macOS, synthesis automatically routes through the standalone `WimmTera` helper binary
/// (`~/.local/share/wimm/WimmTera`) when installed, keeping macOS's per-executable ANE
/// compiled cache warm across Studio and CLI rebuilds and releasing 100% of helper memory
/// on idle unload. Falls back to in-process `TeraCoreEngine` on iOS, in tests, or when
/// `WIMM_TERA_IN_PROCESS=1`.
///
/// Synthesis runs completely offline on Apple Silicon Neural Engine (Mac M1+ and iPhone 14+)
/// with zero third-party C++ / ONNX Runtime dependencies, so private mode does not apply to
/// synthesis. On-demand asset download checks `PrivateMode` before any network request.
public actor TeraSpeech {
    public static let shared = TeraSpeech()

    public static let sampleRate: Double = TeraCoreEngine.sampleRate
    public static let bundleDirectoryName = TeraCoreEngine.bundleDirectoryName
    public static let defaultSpeed: Float = TeraCoreEngine.defaultSpeed
    public static let defaultDownloadURL = URL(
        string: "https://github.com/Mike7L/wimm-tts-models/releases/download/teratts-v2-coreml-v1/teratts-v2-coreml-v1.tar.gz"
    )!
    public static let publishedArchiveSHA256 = "66b078f7d57e2541d93d63771eaa4087ae5847f3896b492e0bcbcf6c6b0a000b"

    /// Built-in Russian TeraTTSv2 voices (all share the same 4 Core ML models; ~51 KB style each).
    public enum Voice: String, CaseIterable, Hashable, Sendable {
        case ruF2 = "ru_f2"
        case ruF1 = "ru_f1"
        case ruM1 = "ru_m1"
        case ruM5 = "ru_m5"

        public static let defaultVoice: Voice = .ruF2

        public var displayName: String {
            switch self {
            case .ruF2: return "TeraTTSv2 ru_f2 · женский"
            case .ruF1: return "TeraTTSv2 ru_f1 · женский"
            case .ruM1: return "TeraTTSv2 ru_m1 · мужской"
            case .ruM5: return "TeraTTSv2 ru_m5 · мужской"
            }
        }
    }

    public init() {}

    public static var defaultModelDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["WIMM_TERA_TTS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if StoragePaths.isTestProcess {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("wimm-test-teratts-absent", isDirectory: true)
        }
        return TeraCoreEngine.defaultModelDirectory
    }

    public static func isInstalled(at directory: URL = defaultModelDirectory) -> Bool {
        TeraCoreEngine.isInstalled(at: directory)
    }

    public static var isInstalled: Bool { isInstalled(at: defaultModelDirectory) }

    /// True when assets are already on disk or can be fetched on demand
    /// (non-test process with private mode disabled).
    public static var canPrepare: Bool {
        if isInstalled { return true }
        return !StoragePaths.isTestProcess && !PrivateMode.isEnabled
    }

    private var engine: TeraCoreEngine?
    private var preparedWithHelper = false
    private var preparedModelDirectory: URL?
    private var warmed = false
    private let modelDownload = SingleFlight()
    private var activeDownloads: [String: Task<Void, Error>] = [:]
    private let modelLoad = SingleFlight()
    private let warmUp = SingleFlight()
    private let startGate = StartGate()

    public nonisolated func loadAfter(_ gate: @escaping @Sendable () async -> Void) {
        startGate.set(gate)
    }

    /// Holds the gate set by `loadAfter`. Set synchronously at launch, before any player
    /// asks for the voice, so no actor hop can reorder the two.
    final class StartGate: @unchecked Sendable {
        private let lock = NSLock()
        private var gate: (@Sendable () async -> Void)?
        func set(_ gate: @escaping @Sendable () async -> Void) {
            lock.lock(); defer { lock.unlock() }
            self.gate = gate
        }
        var current: (@Sendable () async -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return gate
        }
    }

    public var isReady: Bool {
        #if os(macOS)
        if preparedWithHelper { return true }
        #endif
        return warmed && engine != nil
    }

    /// Downloads and extracts the TeraTTSv2 Core ML bundle if it is not yet installed.
    /// Checks `PrivateMode` before any network request and verifies SHA-256 before extraction.
    public func ensureInstalled(
        to directory: URL? = nil,
        downloadURL: URL? = nil,
        expectedSHA256: String? = nil
    ) async throws {
        let modelDir = directory ?? Self.defaultModelDirectory
        if Self.isInstalled(at: modelDir) { return }

        try PrivateMode.checkCloudEgress(provider: "github-release-teratts")

        if StoragePaths.isTestProcess && downloadURL == nil {
            throw NSError(domain: "TeraSpeech", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "TeraTTSv2 download is disabled during tests without an explicit downloadURL"
            ])
        }

        let (resolvedURL, resolvedDigest) = try Self.resolveDownloadSource(
            explicitURL: downloadURL,
            explicitSHA256: expectedSHA256
        )

        if directory == nil && downloadURL == nil {
            try await modelDownload.run(priority: .utility) {
                if Self.isInstalled(at: modelDir) { return }
                try await Self.downloadAndInstall(from: resolvedURL, to: modelDir, expectedSHA256: resolvedDigest)
            }
        } else {
            let key = modelDir.standardizedFileURL.path
            if let existing = activeDownloads[key] {
                try await existing.value
                return
            }
            let task = Task(priority: .utility) {
                if Self.isInstalled(at: modelDir) { return }
                try await Self.downloadAndInstall(from: resolvedURL, to: modelDir, expectedSHA256: resolvedDigest)
            }
            activeDownloads[key] = task
            defer { activeDownloads[key] = nil }
            try await task.value
        }
    }

    /// Compiles (once, cached in `compiled/`) and loads the Core ML TTS models + SQLite accentor,
    /// downloading the bundle on demand if missing (`downloadIfMissing` defaults to `true` when
    /// `directory == nil`), then optionally runs a 1-word warm-up so ANE pipelines are resident.
    ///
    /// Pass `interactive: true` (e.g. from `wimm-cli speak`) to load at default QoS instead of
    /// background utility QoS, and `warmUp: false` for single-shot CLI invocations.
    public func prepare(
        from directory: URL? = nil,
        downloadIfMissing: Bool? = nil,
        interactive: Bool = false,
        warmUp runWarmUp: Bool = true
    ) async throws {
        let modelDir = (directory ?? Self.defaultModelDirectory).standardizedFileURL
        let shouldDownload = downloadIfMissing ?? (directory == nil)
        if !Self.isInstalled(at: modelDir) {
            if shouldDownload {
                try await ensureInstalled(to: modelDir)
            }
            guard Self.isInstalled(at: modelDir) else {
                throw NSError(domain: "TeraSpeech", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "TeraTTSv2 Core ML assets are not installed at \(modelDir.path)"
                ])
            }
        }

        let gate = startGate.current
        let taskPriority: TaskPriority = interactive ? .userInitiated : .utility

        #if os(macOS)
        if await TeraWorkerClient.shared.isAvailable {
            let workerQoS: TeraWorkerQoS = interactive ? .default : .utility
            try await modelLoad.run(priority: taskPriority) {
                if let gate { await gate() }
                let started = Date()
                let timings = try await TeraWorkerClient.shared.prepare(
                    modelDirectory: modelDir,
                    qos: workerQoS,
                    warmAccentor: false,
                    warmSynth: runWarmUp
                )
                await self.markHelperPrepared(directory: modelDir)
                if let timings {
                    log(String(
                        format: "[TeraSpeech] Core ML bundle ready via helper in %.2fs (tts4 %.2fs, warm %.2fs)",
                        timings.totalSeconds,
                        timings.ttsModelsSeconds,
                        timings.warmUpSeconds
                    ))
                } else {
                    log(String(format: "[TeraSpeech] Core ML bundle ready via helper in %.2fs", Date().timeIntervalSince(started)))
                }
            }
            return
        }
        #endif

        let execPriority: LocalInferenceScheduler.Priority = interactive ? .live : .file
        try await modelLoad.run(priority: taskPriority) {
            if let gate { await gate() }
            let started = Date()
            let (loaded, timings): (TeraCoreEngine, TeraLoadTimings) = try await LocalInferenceExecution.run(priority: execPriority) {
                try await TeraCoreEngine.load(from: modelDir, warmAccentor: false, warmSynth: false)
            }
            await self.setEngine(loaded, directory: modelDir)
            await LocalModelResources.used("tera") { await self.unloadInProcess() }
            log(String(
                format: "[TeraSpeech] Core ML bundle ready in %.2fs (tts4 %.2fs)",
                Date().timeIntervalSince(started),
                timings.ttsModelsSeconds
            ))
        }

        if runWarmUp {
            try await warmUp.run(priority: taskPriority) {
                let started = Date()
                _ = try await self.synthesize("Да, хорошо.")
                await self.markWarmed()
                log(String(format: "[TeraSpeech] warm-up synthesized in %.2fs", Date().timeIntervalSince(started)))
            }
        } else {
            self.warmed = true
        }
    }

    private func setEngine(_ loaded: TeraCoreEngine, directory: URL) {
        self.engine = loaded
        self.preparedModelDirectory = directory
    }

    private func markHelperPrepared(directory: URL) {
        self.preparedWithHelper = true
        self.preparedModelDirectory = directory
        self.warmed = true
    }

    private func markWarmed() { self.warmed = true }

    private func unloadInProcess() {
        engine = nil
    }

    /// Releases the helper process (or in-process engine) when shutting down.
    public func unload() async {
        engine = nil
        #if os(macOS)
        await TeraWorkerClient.shared.unload()
        #endif
    }

    /// Synthesizes Russian (or mixed) `text` to 44.1 kHz mono Float32 samples using `voice` (`ru_f2` default).
    /// Long paragraphs are automatically split into sentence/clause chunks so every chunk fits
    /// within the static ANE bucket (`T=256`, `L=160` ≈ 11.1 s).
    public func synthesize(
        _ text: String,
        voice: Voice = .defaultVoice,
        speed: Float = TeraSpeech.defaultSpeed,
        seed: UInt64 = 1234
    ) async throws -> [Float] {
        #if os(macOS)
        if preparedWithHelper {
            let modelDir = preparedModelDirectory ?? Self.defaultModelDirectory
            let reply = try await TeraWorkerClient.shared.synthesize(
                text: text,
                voice: voice.rawValue,
                speed: speed,
                seed: seed,
                modelDirectory: modelDir,
                qos: .default
            )
            return reply.samples
        }
        #endif

        if engine == nil, let dir = preparedModelDirectory, Self.isInstalled(at: dir) {
            let (reloaded, _) = try await TeraCoreEngine.load(from: dir, warmAccentor: false, warmSynth: false)
            self.engine = reloaded
            await LocalModelResources.used("tera") { await self.unloadInProcess() }
        }
        guard let engine else {
            throw NSError(domain: "TeraSpeech", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "TeraSpeech is not loaded"
            ])
        }
        await LocalModelResources.touch("tera")
        return try engine.synthesize(text, voice: voice.rawValue, speed: speed, seed: seed)
    }

    /// Splits arbitrary-length paragraphs into chunks guaranteed to stay well within
    /// the static ANE bucket (`T=256` NFKD chars, `L=160` ≈ 11.1 s).
    public static func chunkText(_ text: String, maxCharacters: Int = 155) -> [String] {
        TeraCoreEngine.chunkText(text, maxCharacters: maxCharacters)
    }
}

// MARK: - On-Demand Model Bundle Download & Streaming .tar.gz Extraction

public enum TeraSpeechArchiveError: LocalizedError, Equatable, Sendable {
    case invalidDownloadURL(String)
    case httpFailure(Int)
    case sha256Mismatch(expected: String, actual: String)
    case corruptGzip(Int32)
    case truncatedGzip
    case invalidTarHeader
    case unsafeTarPath(String)
    case unsupportedTarEntryType(UInt8, String)
    case truncatedTar
    case incompleteBundle(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDownloadURL(let raw):
            return "Invalid WIMM_TERA_TTS_URL: \(raw)"
        case .httpFailure(let code):
            return "Failed to download TeraTTSv2 models (HTTP \(code))"
        case .sha256Mismatch(let expected, let actual):
            return "TeraTTSv2 archive SHA-256 mismatch (expected \(expected), got \(actual))"
        case .corruptGzip(let status):
            return "Corrupt gzip stream while extracting TeraTTSv2 (zlib \(status))"
        case .truncatedGzip:
            return "Truncated gzip stream while extracting TeraTTSv2"
        case .invalidTarHeader:
            return "Invalid POSIX ustar header in TeraTTSv2 archive"
        case .unsafeTarPath(let path):
            return "Unsafe tar entry path rejected: \(path)"
        case .unsupportedTarEntryType(let typeFlag, let path):
            return "Unsupported tar entry type \(typeFlag) for \(path)"
        case .truncatedTar:
            return "Truncated tar archive while extracting TeraTTSv2"
        case .incompleteBundle(let path):
            return "Extracted TeraTTSv2 archive is missing required assets at \(path)"
        }
    }
}

extension TeraSpeech {
    static func resolveDownloadSource(
        explicitURL: URL?,
        explicitSHA256: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (url: URL, expectedSHA256: String?) {
        if let explicitURL {
            return (explicitURL, explicitSHA256)
        }
        if let raw = environment["WIMM_TERA_TTS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            guard let envURL = URL(string: raw), envURL.scheme != nil else {
                throw TeraSpeechArchiveError.invalidDownloadURL(raw)
            }
            return (envURL, explicitSHA256)
        }
        return (defaultDownloadURL, explicitSHA256 ?? publishedArchiveSHA256)
    }

    private static func downloadAndInstall(
        from url: URL,
        to destinationDirectory: URL,
        expectedSHA256: String?
    ) async throws {
        let fm = FileManager.default
        let parentDir = destinationDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let started = Date()
        log("[TeraSpeech] Downloading TeraTTSv2 bundle from \(url.absoluteString)")
        let (downloadedFileURL, response) = try await URLSession.shared.download(for: URLRequest(url: url))
        defer { try? fm.removeItem(at: downloadedFileURL) }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TeraSpeechArchiveError.httpFailure(http.statusCode)
        }

        let stagingDir = parentDir.appendingPathComponent(
            ".\(destinationDirectory.lastPathComponent).staging-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: stagingDir) }

        try extractTarGz(archiveURL: downloadedFileURL, to: stagingDir, expectedSHA256: expectedSHA256)

        guard isInstalled(at: stagingDir) else {
            throw TeraSpeechArchiveError.incompleteBundle(stagingDir.path)
        }

        if fm.fileExists(atPath: destinationDirectory.path) {
            let backupDir = parentDir.appendingPathComponent(
                ".\(destinationDirectory.lastPathComponent).backup-\(UUID().uuidString)",
                isDirectory: true
            )
            try fm.moveItem(at: destinationDirectory, to: backupDir)
            do {
                try fm.moveItem(at: stagingDir, to: destinationDirectory)
                try? fm.removeItem(at: backupDir)
            } catch {
                try? fm.moveItem(at: backupDir, to: destinationDirectory)
                throw error
            }
        } else {
            try fm.moveItem(at: stagingDir, to: destinationDirectory)
        }

        log(String(format: "[TeraSpeech] Bundle installed in %.1fs at %@", Date().timeIntervalSince(started), destinationDirectory.path))
    }

    /// Streaming SHA-256 verification (optional) + streaming `zlib` gunzip + POSIX `ustar` extraction.
    /// Rejects absolute paths, `..` traversal, and link entries.
    public static func extractTarGz(
        archiveURL: URL,
        to destinationDirectory: URL,
        expectedSHA256: String? = nil
    ) throws {
        if let expectedSHA256 {
            let actual = try sha256Hex(ofFileAt: archiveURL)
            if actual.caseInsensitiveCompare(expectedSHA256) != .orderedSame {
                throw TeraSpeechArchiveError.sha256Mismatch(expected: expectedSHA256.lowercased(), actual: actual)
            }
        }

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }

        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw TeraSpeechArchiveError.corruptGzip(initStatus)
        }
        defer { inflateEnd(&stream) }

        var tarExtractor = try UStarTarExtractor(destinationDirectory: destinationDirectory)
        var outBuffer = Data(count: 64 * 1024)
        var sawStreamEnd = false

        while true {
            guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                break
            }
            try chunk.withUnsafeBytes { rawIn in
                guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: inBase)
                stream.avail_in = uInt(chunk.count)

                var keepDraining = true
                while keepDraining {
                    var producedCount = 0
                    let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOut in
                        let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress!
                        stream.next_out = outBase
                        stream.avail_out = uInt(rawOut.count)
                        let rc = inflate(&stream, Z_NO_FLUSH)
                        producedCount = rawOut.count - Int(stream.avail_out)
                        return rc
                    }
                    if producedCount > 0 {
                        try tarExtractor.feed(outBuffer.prefix(producedCount))
                    }
                    if status == Z_STREAM_END {
                        sawStreamEnd = true
                        if stream.avail_in > 0 {
                            let resetRC = inflateReset(&stream)
                            guard resetRC == Z_OK else {
                                throw TeraSpeechArchiveError.corruptGzip(resetRC)
                            }
                            sawStreamEnd = false
                            keepDraining = true
                        } else {
                            keepDraining = false
                        }
                    } else if status == Z_OK {
                        keepDraining = stream.avail_in > 0 || producedCount == outBuffer.count
                    } else if status == Z_BUF_ERROR && stream.avail_in == 0 {
                        keepDraining = false
                    } else {
                        throw TeraSpeechArchiveError.corruptGzip(status)
                    }
                }
            }
        }

        if !sawStreamEnd {
            stream.next_in = nil
            stream.avail_in = 0
            while !sawStreamEnd {
                var producedCount = 0
                let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOut in
                    let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = outBase
                    stream.avail_out = uInt(rawOut.count)
                    let rc = inflate(&stream, Z_FINISH)
                    producedCount = rawOut.count - Int(stream.avail_out)
                    return rc
                }
                if producedCount > 0 {
                    try tarExtractor.feed(outBuffer.prefix(producedCount))
                }
                if status == Z_STREAM_END {
                    sawStreamEnd = true
                } else if status == Z_OK || (status == Z_BUF_ERROR && producedCount == outBuffer.count) {
                    continue
                } else {
                    throw TeraSpeechArchiveError.truncatedGzip
                }
            }
        }

        try tarExtractor.finish()
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private struct UStarTarExtractor {
    private enum State {
        case header
        case filePayload(remaining: Int64, padding: Int, handle: FileHandle)
        case skipPadding(remaining: Int)
        case finished
    }

    private let destinationDirectory: URL
    private let destinationPrefix: String
    private let fm = FileManager.default
    private var state: State = .header
    private var headerBuffer = Data()
    private var zeroBlockCount = 0

    init(destinationDirectory: URL) throws {
        self.destinationDirectory = destinationDirectory.standardizedFileURL
        let path = self.destinationDirectory.path
        self.destinationPrefix = path.hasSuffix("/") ? path : path + "/"
    }

    mutating func feed(_ chunk: Data.SubSequence) throws {
        var offset = chunk.startIndex
        while offset < chunk.endIndex {
            switch state {
            case .finished:
                return

            case .skipPadding(var remaining):
                let available = chunk.distance(from: offset, to: chunk.endIndex)
                let skip = min(remaining, available)
                offset = chunk.index(offset, offsetBy: skip)
                remaining -= skip
                state = remaining > 0 ? .skipPadding(remaining: remaining) : .header

            case .filePayload(var remaining, let padding, let handle):
                let available = chunk.distance(from: offset, to: chunk.endIndex)
                let take = Int(min(Int64(available), remaining))
                let end = chunk.index(offset, offsetBy: take)
                try handle.write(contentsOf: chunk[offset..<end])
                offset = end
                remaining -= Int64(take)
                if remaining == 0 {
                    try handle.close()
                    state = padding > 0 ? .skipPadding(remaining: padding) : .header
                } else {
                    state = .filePayload(remaining: remaining, padding: padding, handle: handle)
                }

            case .header:
                let needed = 512 - headerBuffer.count
                let available = chunk.distance(from: offset, to: chunk.endIndex)
                let take = min(needed, available)
                let end = chunk.index(offset, offsetBy: take)
                headerBuffer.append(contentsOf: chunk[offset..<end])
                offset = end

                if headerBuffer.count == 512 {
                    let block = headerBuffer
                    headerBuffer.removeAll(keepingCapacity: true)
                    try processHeaderBlock(block)
                }
            }
        }
    }

    mutating func finish() throws {
        switch state {
        case .finished:
            return
        case .header:
            guard headerBuffer.isEmpty else {
                throw TeraSpeechArchiveError.truncatedTar
            }
        case .filePayload(_, _, let handle):
            try? handle.close()
            throw TeraSpeechArchiveError.truncatedTar
        case .skipPadding:
            throw TeraSpeechArchiveError.truncatedTar
        }
    }

    private mutating func processHeaderBlock(_ block: Data) throws {
        if block.allSatisfy({ $0 == 0 }) {
            zeroBlockCount += 1
            if zeroBlockCount >= 2 {
                state = .finished
            }
            return
        }
        zeroBlockCount = 0

        guard let expectedChecksum = Self.parseOctal(block[148..<156]) else {
            throw TeraSpeechArchiveError.invalidTarHeader
        }
        var computedChecksum: Int64 = 0
        for idx in 0..<512 {
            let byte = (148..<156).contains(idx) ? UInt8(ascii: " ") : block[idx]
            computedChecksum += Int64(byte)
        }
        guard computedChecksum == expectedChecksum else {
            throw TeraSpeechArchiveError.invalidTarHeader
        }

        let name = Self.parseCString(block[0..<100])
        let prefix = Self.parseCString(block[345..<500])
        let rawPath = prefix.isEmpty ? name : "\(prefix)/\(name)"
        let typeFlag = block[156]
        let size = Self.parseOctal(block[124..<136]) ?? 0

        guard let components = try Self.validatedRelativeComponents(for: rawPath) else {
            guard (typeFlag == UInt8(ascii: "5") || typeFlag == 0) && size == 0 else {
                throw TeraSpeechArchiveError.unsafeTarPath(rawPath)
            }
            return
        }

        var targetURL = destinationDirectory
        for component in components {
            targetURL.appendPathComponent(component, isDirectory: false)
        }
        let standardizedPath = targetURL.standardizedFileURL.path
        guard standardizedPath.hasPrefix(destinationPrefix) else {
            throw TeraSpeechArchiveError.unsafeTarPath(rawPath)
        }

        switch typeFlag {
        case UInt8(ascii: "5"): // Directory
            try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            if size > 0 {
                let padding = Int((512 - (size % 512)) % 512)
                state = .skipPadding(remaining: Int(size) + padding)
            }

        case UInt8(ascii: "0"), 0: // Regular file
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: targetURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: targetURL)
            let padding = Int((512 - (size % 512)) % 512)
            if size == 0 {
                try handle.close()
            } else {
                state = .filePayload(remaining: size, padding: padding, handle: handle)
            }

        default:
            throw TeraSpeechArchiveError.unsupportedTarEntryType(typeFlag, rawPath)
        }
    }

    private static func validatedRelativeComponents(for rawPath: String) throws -> [String]? {
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("/"),
              !rawPath.contains("\0"),
              !rawPath.contains("\\") else {
            throw TeraSpeechArchiveError.unsafeTarPath(rawPath)
        }
        var cleaned: [String] = []
        for part in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
            let component = String(part)
            if component == ".." {
                throw TeraSpeechArchiveError.unsafeTarPath(rawPath)
            }
            if component.isEmpty || component == "." {
                continue
            }
            cleaned.append(component)
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func parseCString(_ slice: Data.SubSequence) -> String {
        let bytes = slice.prefix(while: { $0 != 0 })
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func parseOctal(_ slice: Data.SubSequence) -> Int64? {
        let raw = parseCString(slice).trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        if raw.isEmpty { return 0 }
        return Int64(raw, radix: 8)
    }
}
