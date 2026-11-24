import CoreML
import CryptoKit
import Foundation
import WimmDomain
import zlib

/// On-device Russian text-to-speech powered by TeraTTSv2 (`ru_f2` INT8) converted to
/// Core ML (`iOS 17+ / macOS 14+`) plus `RussianAccentor` (SQLite + Core ML homographs).
///
/// Synthesis runs completely offline on Apple Silicon Neural Engine (Mac M1+ and iPhone 14+)
/// with zero third-party C++ / ONNX Runtime dependencies, so private mode does not apply to
/// synthesis. On-demand asset download checks `PrivateMode` before any network request.
public actor TeraSpeech {
    public static let shared = TeraSpeech()

    public static let sampleRate: Double = 44_100
    public static let bundleDirectoryName = "teratts-v2-coreml-v1"
    public static let defaultSpeed: Float = 1.05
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

    private static let textBucketSize = 256
    private static let latentBucketSize = 160
    private static let vocoderWindowFrames = 64
    private static let vocoderContextFrames = 20
    private static let samplesPerFrame = 3_072
    private static let samplerSteps = 8

    private static let requiredAssets: [String] = [
        "duration_predictor.mlpackage",
        "text_encoder.mlpackage",
        "sampler_step_int8.mlpackage",
        "vocoder.mlpackage",
        "nn_accent.mlpackage",
        "nn_omograph_int8.mlpackage",
        "ruaccent.sqlite",
        "unicode_indexer.bin",
        "nn_accent_vocab.txt",
        "nn_accent_config.json",
        "nn_omograph_vocab.json",
        "nn_omograph_merges.txt",
        "nn_omograph_added.json",
    ] + Voice.allCases.flatMap { ["\($0.rawValue)_style_dp.bin", "\($0.rawValue)_style_ttl.bin"] }

    public static var defaultModelDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["WIMM_TERA_TTS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if StoragePaths.isTestProcess {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("wimm-test-teratts-absent", isDirectory: true)
        }
        if let bundled = Bundle.main.url(forResource: bundleDirectoryName, withExtension: nil) {
            return bundled
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches
            .appendingPathComponent("WimmTTS", isDirectory: true)
            .appendingPathComponent(bundleDirectoryName, isDirectory: true)
    }

    public static func isInstalled(at directory: URL = defaultModelDirectory) -> Bool {
        let fm = FileManager.default
        return requiredAssets.allSatisfy { name in
            fm.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }

    public static var isInstalled: Bool { isInstalled(at: defaultModelDirectory) }

    /// True when assets are already on disk or can be fetched on demand
    /// (non-test process with private mode disabled).
    public static var canPrepare: Bool {
        if isInstalled { return true }
        return !StoragePaths.isTestProcess && !PrivateMode.isEnabled
    }

    private struct VoiceStyle: @unchecked Sendable {
        let dp: MLMultiArray
        let ttl: MLMultiArray
    }

    private struct LoadedEngine: @unchecked Sendable {
        let durationPredictor: MLModel
        let textEncoder: MLModel
        let samplerStep: MLModel
        let vocoder: MLModel
        let styles: [Voice: VoiceStyle]
        let unicodeTable: [Int32]
        let accentor: RussianAccentor
    }

    private var engine: LoadedEngine?
    private var warmed = false
    private let modelDownload = SingleFlight()
    private var activeDownloads: [String: Task<Void, Error>] = [:]
    private let modelLoad = SingleFlight()
    private let warmUp = SingleFlight()
    private let startGate = NeuralSpeech.StartGate()

    public nonisolated func loadAfter(_ gate: @escaping @Sendable () async -> Void) {
        startGate.set(gate)
    }

    public var isReady: Bool { warmed && engine != nil }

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

    /// Compiles (once, cached in `compiled/`) and loads all Core ML models + SQLite accentor,
    /// downloading the bundle on demand if missing (`downloadIfMissing` defaults to `true` when
    /// `directory == nil`), then runs a 1-word warm-up so ANE pipelines are resident.
    public func prepare(from directory: URL? = nil, downloadIfMissing: Bool? = nil) async throws {
        let modelDir = directory ?? Self.defaultModelDirectory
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
        try await modelLoad.run(priority: .utility) {
            if let gate { await gate() }
            let started = Date()
            let loaded: LoadedEngine = try await LocalInferenceExecution.run(priority: .file) {
                let compiledDir = modelDir.appendingPathComponent("compiled", isDirectory: true)
                try FileManager.default.createDirectory(at: compiledDir, withIntermediateDirectories: true)

                let dp = try TeraCoreMLSupport.loadModel(
                    packageURL: modelDir.appendingPathComponent("duration_predictor.mlpackage"),
                    compiledCacheDirectory: compiledDir
                )
                let te = try TeraCoreMLSupport.loadModel(
                    packageURL: modelDir.appendingPathComponent("text_encoder.mlpackage"),
                    compiledCacheDirectory: compiledDir
                )
                let step = try TeraCoreMLSupport.loadModel(
                    packageURL: modelDir.appendingPathComponent("sampler_step_int8.mlpackage"),
                    compiledCacheDirectory: compiledDir
                )
                let voc = try TeraCoreMLSupport.loadModel(
                    packageURL: modelDir.appendingPathComponent("vocoder.mlpackage"),
                    compiledCacheDirectory: compiledDir
                )

                var styles: [Voice: VoiceStyle] = [:]
                for voice in Voice.allCases {
                    let dpStyle = try TeraCoreMLSupport.loadFloat32Array(
                        url: modelDir.appendingPathComponent("\(voice.rawValue)_style_dp.bin"),
                        shape: [1, 8, 16]
                    )
                    let ttlStyle = try TeraCoreMLSupport.loadFloat32Array(
                        url: modelDir.appendingPathComponent("\(voice.rawValue)_style_ttl.bin"),
                        shape: [1, 50, 256]
                    )
                    styles[voice] = VoiceStyle(dp: dpStyle, ttl: ttlStyle)
                }
                let unicodeTable = try TeraCoreMLSupport.loadInt32Table(
                    url: modelDir.appendingPathComponent("unicode_indexer.bin"),
                    expectedCount: 65_536
                )
                let accentor = try RussianAccentor(bundleDirectory: modelDir, compiledDirectory: compiledDir)

                return LoadedEngine(
                    durationPredictor: dp,
                    textEncoder: te,
                    samplerStep: step,
                    vocoder: voc,
                    styles: styles,
                    unicodeTable: unicodeTable,
                    accentor: accentor
                )
            }
            await self.setEngine(loaded)
            log(String(format: "[TeraSpeech] Core ML bundle ready in %.1fs", Date().timeIntervalSince(started)))
        }

        try await warmUp.run(priority: .utility) {
            let started = Date()
            _ = try await self.synthesize("Да, дома.")
            await self.markWarmed()
            log(String(format: "[TeraSpeech] warm-up synthesized in %.2fs", Date().timeIntervalSince(started)))
        }
    }

    private func setEngine(_ loaded: LoadedEngine) { self.engine = loaded }
    private func markWarmed() { self.warmed = true }

    /// Synthesizes Russian (or mixed) `text` to 44.1 kHz mono Float32 samples using `voice` (`ru_f2` default).
    /// Long paragraphs are automatically split into sentence/clause chunks so every chunk fits
    /// within the static ANE bucket (`T=256`, `L=160` ≈ 11.1 s).
    public func synthesize(
        _ text: String,
        voice: Voice = .defaultVoice,
        speed: Float = TeraSpeech.defaultSpeed,
        seed: UInt64 = 1234
    ) async throws -> [Float] {
        guard let engine else {
            throw NSError(domain: "TeraSpeech", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "TeraSpeech is not loaded"
            ])
        }
        guard let style = engine.styles[voice] else {
            throw NSError(domain: "TeraSpeech", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "TeraSpeech voice \(voice.rawValue) is not loaded"
            ])
        }
        let chunks = Self.chunkText(text)
        guard !chunks.isEmpty else { return [] }

        var allSamples: [Float] = []
        let sentencePauseSamples = Int(Self.sampleRate * 0.12)
        for (idx, chunk) in chunks.enumerated() {
            let chunkSamples = try synthesizeChunk(chunk, engine: engine, style: style, speed: speed, seed: seed)
            allSamples.append(contentsOf: chunkSamples)
            if idx + 1 < chunks.count && !chunkSamples.isEmpty {
                allSamples.append(contentsOf: repeatElement(Float(0), count: sentencePauseSamples))
            }
        }
        return allSamples
    }

    private func synthesizeChunk(
        _ rawText: String,
        engine: LoadedEngine,
        style: VoiceStyle,
        speed: Float,
        seed: UInt64
    ) throws -> [Float] {
        let clampedSpeed = max(0.65, min(2.0, speed))
        let expanded = RussianNumberExpander.expand(in: rawText)
        let spaced = Self.normalizeSpacing(expanded)
        let stressed = engine.accentor.accent(spaced)
        let tagged = "<ru>\(stressed)</ru>"
        let nfkdModel = tagged.decomposedStringWithCompatibilityMapping
        let nfkdDuration = nfkdModel.replacingOccurrences(of: "+", with: "")

        let (textIDs, textMask) = encodePadded(nfkdModel, table: engine.unicodeTable)
        let (durIDs, durMask) = encodePadded(nfkdDuration, table: engine.unicodeTable)
        guard !textIDs.isEmpty else { return [] }

        let textIDArr = try TeraCoreMLSupport.makeInt32Array(shape: [1, Self.textBucketSize], values: textIDs)
        let textMaskArr = try TeraCoreMLSupport.makeFloat32Array(shape: [1, 1, Self.textBucketSize], values: textMask)
        let durIDArr = try TeraCoreMLSupport.makeInt32Array(shape: [1, Self.textBucketSize], values: durIDs)
        let durMaskArr = try TeraCoreMLSupport.makeFloat32Array(shape: [1, 1, Self.textBucketSize], values: durMask)

        // 1. Text encoder
        let teIn = try MLDictionaryFeatureProvider(dictionary: [
            "text_ids": MLFeatureValue(multiArray: textIDArr),
            "style_ttl": MLFeatureValue(multiArray: style.ttl),
            "text_mask": MLFeatureValue(multiArray: textMaskArr),
        ])
        let teOut = try engine.textEncoder.prediction(from: teIn)
        guard let textEmb = teOut.featureValue(for: "text_emb")?.multiArrayValue else {
            throw NSError(domain: "TeraSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing text_emb output"])
        }

        // 2. Duration predictor
        let dpIn = try MLDictionaryFeatureProvider(dictionary: [
            "text_ids": MLFeatureValue(multiArray: durIDArr),
            "style_dp": MLFeatureValue(multiArray: style.dp),
            "text_mask": MLFeatureValue(multiArray: durMaskArr),
        ])
        let dpOut = try engine.durationPredictor.prediction(from: dpIn)
        guard let durArr = dpOut.featureValue(for: "duration")?.multiArrayValue else {
            throw NSError(domain: "TeraSpeech", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing duration output"])
        }
        let rawDur = TeraCoreMLSupport.readFloats(durArr, count: 1).first ?? 0
        let durationSeconds = Double(rawDur) / Double(clampedSpeed)
        guard durationSeconds.isFinite && durationSeconds > 0 else { return [] }

        let latentLength = min(
            Self.latentBucketSize,
            max(1, Int(ceil(durationSeconds * Self.sampleRate / Double(Self.samplesPerFrame))))
        )

        // 3. 8-step distilled Euler flow-matching sampler
        var rng = SplitMix64(seed: seed)
        var latentValues = Array(repeating: Float(0), count: 144 * Self.latentBucketSize)
        for ch in 0..<144 {
            let rowBase = ch * Self.latentBucketSize
            for f in 0..<latentLength {
                latentValues[rowBase + f] = rng.nextGaussian()
            }
        }
        var latentArr = try TeraCoreMLSupport.makeFloat32Array(
            shape: [1, 144, Self.latentBucketSize],
            values: latentValues
        )

        var latentMaskValues = Array(repeating: Float(0), count: Self.latentBucketSize)
        for f in 0..<latentLength { latentMaskValues[f] = 1.0 }
        let latentMaskArr = try TeraCoreMLSupport.makeFloat32Array(
            shape: [1, 1, Self.latentBucketSize],
            values: latentMaskValues
        )

        for step in 0..<Self.samplerSteps {
            let iterArr = try TeraCoreMLSupport.makeInt32Array(shape: [1], values: [Int32(step)])
            let stepIn = try MLDictionaryFeatureProvider(dictionary: [
                "iteration": MLFeatureValue(multiArray: iterArr),
                "noisy_latent": MLFeatureValue(multiArray: latentArr),
                "text_emb": MLFeatureValue(multiArray: textEmb),
                "style_ttl": MLFeatureValue(multiArray: style.ttl),
                "latent_mask": MLFeatureValue(multiArray: latentMaskArr),
                "text_mask": MLFeatureValue(multiArray: textMaskArr),
            ])
            let stepOut = try engine.samplerStep.prediction(from: stepIn)
            guard let nextLatent = stepOut.featureValue(for: "latent")?.multiArrayValue else {
                throw NSError(domain: "TeraSpeech", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing sampler latent output"])
            }
            latentArr = nextLatent
        }

        // 4. Causal overlap-save vocoder (fixed 64-frame ANE window: 20 context + 44 new frames)
        let fullLatent = TeraCoreMLSupport.readFloats(latentArr, count: 144 * Self.latentBucketSize)
        let maxSamples = min(
            latentLength * Self.samplesPerFrame,
            max(0, Int((durationSeconds * Self.sampleRate).rounded()))
        )
        let chunkStep = Self.vocoderWindowFrames - Self.vocoderContextFrames // 44 frames
        var outputSamples: [Float] = []
        outputSamples.reserveCapacity(maxSamples)

        var start = 0
        while start < latentLength && outputSamples.count < maxSamples {
            let end = min(start + chunkStep, latentLength)
            let inputStart = max(0, start - Self.vocoderContextFrames)
            let windowLen = end - inputStart

            var windowData = Array(repeating: Float(0), count: 144 * Self.vocoderWindowFrames)
            for ch in 0..<144 {
                let srcBase = ch * Self.latentBucketSize + inputStart
                let dstBase = ch * Self.vocoderWindowFrames
                for f in 0..<windowLen {
                    windowData[dstBase + f] = fullLatent[srcBase + f]
                }
            }
            let vocArr = try TeraCoreMLSupport.makeFloat32Array(
                shape: [1, 144, Self.vocoderWindowFrames],
                values: windowData
            )
            let vocIn = try MLDictionaryFeatureProvider(dictionary: [
                "latent": MLFeatureValue(multiArray: vocArr)
            ])
            let vocOut = try engine.vocoder.prediction(from: vocIn)
            guard let wavArr = vocOut.featureValue(for: "waveform")?.multiArrayValue else {
                throw NSError(domain: "TeraSpeech", code: 6, userInfo: [NSLocalizedDescriptionKey: "Missing vocoder waveform output"])
            }
            let decoded = TeraCoreMLSupport.readFloats(wavArr, count: Self.vocoderWindowFrames * Self.samplesPerFrame)
            let discard = (start - inputStart) * Self.samplesPerFrame
            let newCount = (end - start) * Self.samplesPerFrame
            let remaining = maxSamples - outputSamples.count
            let take = min(newCount, remaining)
            if discard + take <= decoded.count {
                outputSamples.append(contentsOf: decoded[discard..<(discard + take)])
            }
            start = end
        }
        return outputSamples
    }

    private func encodePadded(_ nfkdText: String, table: [Int32]) -> (ids: [Int32], mask: [Float]) {
        var ids = Array(repeating: Int32(0), count: Self.textBucketSize)
        var mask = Array(repeating: Float(0), count: Self.textBucketSize)
        var cursor = 0
        for scalar in nfkdText.unicodeScalars {
            guard cursor < Self.textBucketSize else { break }
            let code = Int(scalar.value)
            if code < table.count {
                let token = table[code]
                if token >= 0 {
                    ids[cursor] = token
                    mask[cursor] = 1.0
                    cursor += 1
                }
            }
        }
        if cursor == 0 { return ([], []) }
        return (ids, mask)
    }

    private static let punctSpaceRegex = try! NSRegularExpression(pattern: #"([,.!?;:…])(?=[^\s<])"#)
    private static let digitLetterRegex = try! NSRegularExpression(pattern: #"(?<=\d)(?=[A-Za-zА-Яа-яЁё])"#)

    private static func normalizeSpacing(_ text: String) -> String {
        var s = text.precomposedStringWithCanonicalMapping
        let r1 = NSRange(location: 0, length: (s as NSString).length)
        s = punctSpaceRegex.stringByReplacingMatches(in: s, range: r1, withTemplate: "$1 ")
        let r2 = NSRange(location: 0, length: (s as NSString).length)
        s = digitLetterRegex.stringByReplacingMatches(in: s, range: r2, withTemplate: " ")
        return s
    }

    /// Splits arbitrary-length paragraphs into chunks guaranteed to stay well within
    /// the static ANE bucket (`T=256` NFKD chars, `L=160` ≈ 11.1 s).
    public static func chunkText(_ text: String, maxCharacters: Int = 155) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // First split by newlines and sentence terminators.
        var sentences: [String] = []
        var current = ""
        for ch in trimmed {
            if ch.isNewline {
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { sentences.append(piece) }
                current = ""
                continue
            }
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" || ch == "…" {
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { sentences.append(piece) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }

        // Pack short consecutive sentences up to maxCharacters, and split overly long sentences at clauses/words.
        var result: [String] = []
        var buffer = ""
        for sentence in sentences {
            if sentence.count > maxCharacters {
                if !buffer.isEmpty {
                    result.append(buffer)
                    buffer = ""
                }
                result.append(contentsOf: splitLongSentence(sentence, maxCharacters: maxCharacters))
            } else if buffer.isEmpty {
                buffer = sentence
            } else if buffer.count + 1 + sentence.count <= maxCharacters {
                buffer += " " + sentence
            } else {
                result.append(buffer)
                buffer = sentence
            }
        }
        if !buffer.isEmpty { result.append(buffer) }
        return result
    }

    private static func splitLongSentence(_ sentence: String, maxCharacters: Int) -> [String] {
        var chunks: [String] = []
        var remaining = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        while remaining.count > maxCharacters {
            let prefix = remaining.prefix(maxCharacters)
            // Prefer clause punctuation, then whitespace.
            let splitIdx = prefix.lastIndex(where: { $0 == "," || $0 == ";" || $0 == ":" || $0 == "—" })
                .map { remaining.index(after: $0) }
                ?? prefix.lastIndex(where: \.isWhitespace)
                ?? prefix.endIndex
            let head = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { chunks.append(head) }
            remaining = String(remaining[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !remaining.isEmpty { chunks.append(remaining) }
        return chunks
    }
}

// MARK: - Core ML & Deterministic RNG Helpers

enum TeraCoreMLSupport {
    static func loadModel(packageURL: URL, compiledCacheDirectory: URL) throws -> MLModel {
        let baseName = packageURL.deletingPathExtension().lastPathComponent
        let cachedCompiledURL = compiledCacheDirectory.appendingPathComponent("\(baseName).mlmodelc", isDirectory: true)
        let fm = FileManager.default

        let config = MLModelConfiguration()
        config.computeUnits = .all

        if fm.fileExists(atPath: cachedCompiledURL.path) {
            if let model = try? MLModel(contentsOf: cachedCompiledURL, configuration: config) {
                return model
            }
            try? fm.removeItem(at: cachedCompiledURL)
        }

        let tempCompiled = try MLModel.compileModel(at: packageURL)
        defer { try? fm.removeItem(at: tempCompiled) }
        try? fm.removeItem(at: cachedCompiledURL)
        try fm.copyItem(at: tempCompiled, to: cachedCompiledURL)
        return try MLModel(contentsOf: cachedCompiledURL, configuration: config)
    }

    static func makeInt32Array(shape: [Int], values: [Int32]) throws -> MLMultiArray {
        let arr = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .int32)
        let ptr = arr.dataPointer.bindMemory(to: Int32.self, capacity: values.count)
        values.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                ptr.update(from: base, count: buf.count)
            }
        }
        return arr
    }

    static func makeFloat32Array(shape: [Int], values: [Float]) throws -> MLMultiArray {
        let arr = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
        let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: values.count)
        values.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                ptr.update(from: base, count: buf.count)
            }
        }
        return arr
    }

    static func loadFloat32Array(url: URL, shape: [Int]) throws -> MLMultiArray {
        let data = try Data(contentsOf: url)
        let count = shape.reduce(1, *)
        guard data.count == count * MemoryLayout<Float>.size else {
            throw NSError(domain: "TeraSpeech", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Unexpected byte length in \(url.lastPathComponent)"
            ])
        }
        let values = data.withUnsafeBytes { raw -> [Float] in
            Array(raw.bindMemory(to: Float.self))
        }
        return try makeFloat32Array(shape: shape, values: values)
    }

    static func loadInt32Table(url: URL, expectedCount: Int) throws -> [Int32] {
        let data = try Data(contentsOf: url)
        guard data.count == expectedCount * MemoryLayout<Int32>.size else {
            throw NSError(domain: "TeraSpeech", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "Unexpected byte length in \(url.lastPathComponent)"
            ])
        }
        return data.withUnsafeBytes { raw -> [Int32] in
            Array(raw.bindMemory(to: Int32.self))
        }
    }

    static func readFloats(_ array: MLMultiArray, count: Int) -> [Float] {
        let n = min(count, array.count)
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: n)
            return Array(UnsafeBufferPointer(start: ptr, count: n))
        case .float16:
            let ptr = array.dataPointer.bindMemory(to: Float16.self, capacity: n)
            return (0..<n).map { Float(ptr[$0]) }
        case .double:
            let ptr = array.dataPointer.bindMemory(to: Double.self, capacity: n)
            return (0..<n).map { Float(ptr[$0]) }
        default:
            return (0..<n).map { array[$0].floatValue }
        }
    }
}

/// Deterministic Box-Muller Gaussian generator for reproducible flow-matching latents.
struct SplitMix64 {
    private var state: UInt64
    private var spare: Float?

    init(seed: UInt64) { self.state = seed }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }

    mutating func nextUniform() -> Double {
        let v = nextUInt64() >> 11
        return (Double(v) + 0.5) * (1.0 / Double(1 << 53))
    }

    mutating func nextGaussian() -> Float {
        if let spare {
            self.spare = nil
            return spare
        }
        let u1 = max(1e-12, nextUniform())
        let u2 = nextUniform()
        let mag = sqrt(-2.0 * log(u1))
        let angle = 2.0 * Double.pi * u2
        spare = Float(mag * sin(angle))
        return Float(mag * cos(angle))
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
