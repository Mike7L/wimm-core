import CoreML
import Foundation

public struct TeraLoadTimings: Codable, Sendable, Equatable {
    public let totalSeconds: Double
    public let ttsModelsSeconds: Double
    public let accentorSeconds: Double
    public let warmUpSeconds: Double

    public init(
        totalSeconds: Double,
        ttsModelsSeconds: Double,
        accentorSeconds: Double,
        warmUpSeconds: Double
    ) {
        self.totalSeconds = totalSeconds
        self.ttsModelsSeconds = ttsModelsSeconds
        self.accentorSeconds = accentorSeconds
        self.warmUpSeconds = warmUpSeconds
    }
}

/// Minimal self-contained TeraTTSv2 Core ML synthesis engine with zero third-party dependencies.
///
/// Kept in `WimmTeraRuntime` (depending only on Foundation, CoreML, and SQLite3) so the
/// standalone macOS `WimmTera` helper links only Apple frameworks and preserves macOS's
/// per-executable ANE compiled cache across every Studio and CLI rebuild.
public final class TeraCoreEngine: @unchecked Sendable {
    public static let sampleRate: Double = 44_100
    public static let bundleDirectoryName = "teratts-v2-coreml-v1"
    public static let defaultSpeed: Float = 1.05
    public static let supportedVoices = ["ru_f2", "ru_f1", "ru_m1", "ru_m5"]

    private static let textBucketSize = 256
    private static let latentBucketSize = 160
    private static let vocoderWindowFrames = 64
    private static let vocoderContextFrames = 20
    private static let samplesPerFrame = 3_072
    private static let samplerSteps = 8

    public static let requiredAssets: [String] = [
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
    ] + supportedVoices.flatMap { ["\($0)_style_dp.bin", "\($0)_style_ttl.bin"] }

    public static var defaultModelDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["WIMM_TERA_TTS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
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

    private struct VoiceStyle: @unchecked Sendable {
        let dp: MLMultiArray
        let ttl: MLMultiArray
    }

    private let durationPredictor: MLModel
    private let textEncoder: MLModel
    private let samplerStep: MLModel
    private let vocoder: MLModel
    private let styles: [String: VoiceStyle]
    private let unicodeTable: [Int32]
    private let accentor: RussianAccentor
    private let synthLock = NSLock()

    private init(
        durationPredictor: MLModel,
        textEncoder: MLModel,
        samplerStep: MLModel,
        vocoder: MLModel,
        styles: [String: VoiceStyle],
        unicodeTable: [Int32],
        accentor: RussianAccentor
    ) {
        self.durationPredictor = durationPredictor
        self.textEncoder = textEncoder
        self.samplerStep = samplerStep
        self.vocoder = vocoder
        self.styles = styles
        self.unicodeTable = unicodeTable
        self.accentor = accentor
    }

    /// Loads the 4 core TTS models in parallel, opens `ruaccent.sqlite` (lazy-loading
    /// `nn_omograph_int8` and `nn_accent` on demand), and optionally warms accentor models
    /// and/or runs a short warm-up synthesis pass.
    public static func load(
        from directory: URL = defaultModelDirectory,
        warmAccentor: Bool = false,
        warmSynth: Bool = false
    ) async throws -> (engine: TeraCoreEngine, timings: TeraLoadTimings) {
        guard isInstalled(at: directory) else {
            throw NSError(domain: "TeraSpeech", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "TeraTTSv2 Core ML assets are not installed at \(directory.path)"
            ])
        }

        let totalStart = CFAbsoluteTimeGetCurrent()
        let compiledDir = directory.appendingPathComponent("compiled", isDirectory: true)
        try FileManager.default.createDirectory(at: compiledDir, withIntermediateDirectories: true)

        let ttsStart = CFAbsoluteTimeGetCurrent()
        let models = try await loadCoreModelsInParallel(modelDir: directory, compiledDir: compiledDir)
        let ttsElapsed = CFAbsoluteTimeGetCurrent() - ttsStart

        var styles: [String: VoiceStyle] = [:]
        for voice in supportedVoices {
            let dpStyle = try TeraCoreMLSupport.loadFloat32Array(
                url: directory.appendingPathComponent("\(voice)_style_dp.bin"),
                shape: [1, 8, 16]
            )
            let ttlStyle = try TeraCoreMLSupport.loadFloat32Array(
                url: directory.appendingPathComponent("\(voice)_style_ttl.bin"),
                shape: [1, 50, 256]
            )
            styles[voice] = VoiceStyle(dp: dpStyle, ttl: ttlStyle)
        }
        let unicodeTable = try TeraCoreMLSupport.loadInt32Table(
            url: directory.appendingPathComponent("unicode_indexer.bin"),
            expectedCount: 65_536
        )

        let accentStart = CFAbsoluteTimeGetCurrent()
        let accentor = try RussianAccentor(bundleDirectory: directory, compiledDirectory: compiledDir)
        if warmAccentor {
            try accentor.warmModels()
        }
        let accentElapsed = CFAbsoluteTimeGetCurrent() - accentStart

        let engine = TeraCoreEngine(
            durationPredictor: models.dp,
            textEncoder: models.te,
            samplerStep: models.step,
            vocoder: models.voc,
            styles: styles,
            unicodeTable: unicodeTable,
            accentor: accentor
        )

        var warmElapsed = 0.0
        if warmSynth {
            let warmStart = CFAbsoluteTimeGetCurrent()
            _ = try engine.synthesize("Да, хорошо.", voice: "ru_f2", speed: defaultSpeed, seed: 1234)
            warmElapsed = CFAbsoluteTimeGetCurrent() - warmStart
        }

        let totalElapsed = CFAbsoluteTimeGetCurrent() - totalStart
        let timings = TeraLoadTimings(
            totalSeconds: totalElapsed,
            ttsModelsSeconds: ttsElapsed,
            accentorSeconds: accentElapsed,
            warmUpSeconds: warmElapsed
        )
        return (engine, timings)
    }

    private struct CoreModels: @unchecked Sendable {
        let dp: MLModel
        let te: MLModel
        let step: MLModel
        let voc: MLModel
    }

    private struct LoadedModelBox: @unchecked Sendable {
        let index: Int
        let model: MLModel
    }

    private static func loadCoreModelsInParallel(modelDir: URL, compiledDir: URL) async throws -> CoreModels {
        let names = [
            "duration_predictor.mlpackage",
            "text_encoder.mlpackage",
            "sampler_step_int8.mlpackage",
            "vocoder.mlpackage",
        ]
        let loaded = try await withThrowingTaskGroup(of: LoadedModelBox.self) { group in
            for (index, name) in names.enumerated() {
                let packageURL = modelDir.appendingPathComponent(name)
                group.addTask {
                    let model = try TeraCoreMLSupport.loadModel(
                        packageURL: packageURL,
                        compiledCacheDirectory: compiledDir,
                        computeUnits: .cpuAndNeuralEngine
                    )
                    return LoadedModelBox(index: index, model: model)
                }
            }
            var slots = [MLModel?](repeating: nil, count: names.count)
            for try await item in group {
                slots[item.index] = item.model
            }
            return slots
        }
        guard let dp = loaded[0], let te = loaded[1], let step = loaded[2], let voc = loaded[3] else {
            throw NSError(domain: "TeraSpeech", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "Failed to load one or more TeraTTSv2 Core ML models"
            ])
        }
        return CoreModels(dp: dp, te: te, step: step, voc: voc)
    }

    /// Eagerly warms the lazy homograph & OOV accentor models.
    public func warmAccentor() throws {
        try accentor.warmModels()
    }

    /// Synthesizes Russian (or mixed) `text` to 44.1 kHz mono Float32 samples.
    public func synthesize(
        _ text: String,
        voice: String = "ru_f2",
        speed: Float = TeraCoreEngine.defaultSpeed,
        seed: UInt64 = 1234
    ) throws -> [Float] {
        let normalizedVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let style = styles[normalizedVoice] else {
            throw NSError(domain: "TeraSpeech", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "TeraSpeech voice \(voice) is not loaded"
            ])
        }
        let chunks = Self.chunkText(text)
        guard !chunks.isEmpty else { return [] }

        synthLock.lock()
        defer { synthLock.unlock() }

        var allSamples: [Float] = []
        let sentencePauseSamples = Int(Self.sampleRate * 0.12)
        for (idx, chunk) in chunks.enumerated() {
            let chunkSamples = try synthesizeChunk(chunk, style: style, speed: speed, seed: seed)
            allSamples.append(contentsOf: chunkSamples)
            if idx + 1 < chunks.count && !chunkSamples.isEmpty {
                allSamples.append(contentsOf: repeatElement(Float(0), count: sentencePauseSamples))
            }
        }
        return allSamples
    }

    private func synthesizeChunk(
        _ rawText: String,
        style: VoiceStyle,
        speed: Float,
        seed: UInt64
    ) throws -> [Float] {
        let clampedSpeed = max(0.65, min(2.0, speed))
        let expanded = RussianNumberExpander.expand(in: rawText)
        let spaced = Self.normalizeSpacing(expanded)
        let stressed = accentor.accent(spaced)
        let tagged = "<ru>\(stressed)</ru>"
        let nfkdModel = tagged.decomposedStringWithCompatibilityMapping
        let nfkdDuration = nfkdModel.replacingOccurrences(of: "+", with: "")

        let (textIDs, textMask) = encodePadded(nfkdModel, table: unicodeTable)
        let (durIDs, durMask) = encodePadded(nfkdDuration, table: unicodeTable)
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
        let teOut = try textEncoder.prediction(from: teIn)
        guard let textEmb = teOut.featureValue(for: "text_emb")?.multiArrayValue else {
            throw NSError(domain: "TeraSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing text_emb output"])
        }

        // 2. Duration predictor
        let dpIn = try MLDictionaryFeatureProvider(dictionary: [
            "text_ids": MLFeatureValue(multiArray: durIDArr),
            "style_dp": MLFeatureValue(multiArray: style.dp),
            "text_mask": MLFeatureValue(multiArray: durMaskArr),
        ])
        let dpOut = try durationPredictor.prediction(from: dpIn)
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
            let stepOut = try samplerStep.prediction(from: stepIn)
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
            let vocOut = try vocoder.prediction(from: vocIn)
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

// MARK: - Core ML, WAV & Deterministic RNG Helpers

public enum TeraCoreMLSupport {
    public static func loadModel(
        packageURL: URL,
        compiledCacheDirectory: URL,
        computeUnits: MLComputeUnits = .all
    ) throws -> MLModel {
        let baseName = packageURL.deletingPathExtension().lastPathComponent
        let cachedCompiledURL = compiledCacheDirectory.appendingPathComponent("\(baseName).mlmodelc", isDirectory: true)
        let fm = FileManager.default

        let config = MLModelConfiguration()
        config.computeUnits = computeUnits

        if fm.fileExists(atPath: cachedCompiledURL.path) {
            if let model = try? MLModel(contentsOf: cachedCompiledURL, configuration: config) {
                return model
            }
            try? fm.removeItem(at: cachedCompiledURL)
        }

        let tempCompiled = try MLModel.compileModel(at: packageURL)
        defer { try? fm.removeItem(at: tempCompiled) }
        let staged = compiledCacheDirectory.appendingPathComponent(
            ".\(baseName).mlmodelc.staging-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: tempCompiled, to: staged)
        try? fm.removeItem(at: cachedCompiledURL)
        do {
            try fm.moveItem(at: staged, to: cachedCompiledURL)
        } catch {
            // Another concurrent loader may have moved it in place first; reuse if present.
            if !fm.fileExists(atPath: cachedCompiledURL.path) {
                throw error
            }
        }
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

public enum TeraWAVWriter {
    public static func writeMonoPCM16(samples: [Float], sampleRate: Int, to url: URL) throws {
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm[i] = Int16(clamped * Float(Int16.max))
        }

        let dataSize = UInt32(pcm.count * 2)
        let chunkSize = 36 + dataSize
        let byteRate = UInt32(sampleRate * 2)
        let blockAlign: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let channels: UInt16 = 1
        let audioFormat: UInt16 = 1 // PCM
        let subchunk1Size: UInt32 = 16
        let sr = UInt32(sampleRate)

        var header = Data(capacity: 44 + Int(dataSize))
        header.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: chunkSize.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: subchunk1Size.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: audioFormat.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: channels.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: sr.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { header.append(contentsOf: $0) }

        pcm.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                header.append(UnsafeBufferPointer(
                    start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self),
                    count: Int(dataSize)
                ))
            }
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try header.write(to: url, options: .atomic)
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
