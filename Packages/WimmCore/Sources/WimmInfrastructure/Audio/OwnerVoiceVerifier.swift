import CryptoKit
import Darwin
import Foundation
import os
import WimmDomain
#if canImport(FluidAudio)
@preconcurrency import FluidAudio
import AVFoundation
import CoreML
#endif

/// Personal biometric data, kept outside sidecars and never bundled or synced.
/// Automatic matches and label corrections never train this profile.
public struct OwnerVoiceProfile: Codable, Sendable {
    public static let model = "wespeaker-offline-256-v1"
    public let schema: Int
    public let model: String
    public let embedding: [Double]
    public let threshold: Double
    public let source: String
    public let embeddingWeightsSHA256: String
    public let fbankWeightsSHA256: String

    public var id: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? encoder.encode(self)) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }

    public var isValid: Bool {
        schema == 1 && model == Self.model && embedding.count == 256 &&
        embedding.allSatisfy(\.isFinite) && threshold.isFinite && (0.3...0.95).contains(threshold) &&
        embeddingWeightsSHA256.count == 64 && fbankWeightsSHA256.count == 64 &&
        abs(embedding.reduce(0) { $0 + $1 * $1 } - 1) < 0.01
    }

    public static var url: URL {
        StoragePaths.baseDirectory().appendingPathComponent("VoiceProfile/owner.json")
    }

    public static func load() -> Self? {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return nil }
        return value
    }

    public static var isInstalled: Bool { load() != nil }

    public static func install(from file: URL) throws {
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard value.isValid else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum OwnerVoiceVerifier {
    public struct Match: Sendable {
        public let isOwner: Bool
        public let score: Double
        public let profileID: String
    }

    /// Conservative recording-level vote. Scores are cosine similarities, not probabilities.
    public static func accepted(scores: [Double], threshold: Double) -> Bool {
        guard scores.count >= 2, scores.allSatisfy(\.isFinite) else { return false }
        return scores.filter { $0 >= threshold }.count * 5 >= scores.count * 4
    }

    /// Cosine similarity between two equal-length unit vectors.
    public static func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .nan }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// Checks whether the local owner profile and matching WeSpeaker CoreML weights are installed.
    public static func availability(profile: OwnerVoiceProfile? = OwnerVoiceProfile.load()) -> OwnerVoiceAvailability {
        guard let profile, profile.isValid else { return .missingProfile }
        #if canImport(FluidAudio)
        guard let modelDirectory = locateModelDirectory() else { return .missingModels }
        guard let digests = try? weightDigests(in: modelDirectory) else { return .missingModels }
        guard digests.embedding == profile.embeddingWeightsSHA256,
              digests.fbank == profile.fbankWeightsSHA256 else { return .weightsMismatch }
        return .ready
        #else
        return .unsupported
        #endif
    }

    /// Loads and caches the local WeSpeaker models for low-latency live owner voice gating.
    public static func prepareLive() async throws -> OwnerVoiceAvailability {
        guard let profile = OwnerVoiceProfile.load() else { return .missingProfile }
        #if canImport(FluidAudio)
        return try await OwnerVoiceModelCache.shared.prepare(expecting: profile)
        #else
        return .unsupported
        #endif
    }

    /// Scores one 16 kHz mono speech window against `VoiceProfile/owner.json` using the cached models.
    /// Runs under `LocalInferenceScheduler` at `.live` priority; never mutates the profile.
    public static func scoreLive(samples16k: [Float]) async throws -> OwnerVoiceCheckResult? {
        guard !samples16k.isEmpty, let profile = OwnerVoiceProfile.load() else { return nil }
        #if canImport(FluidAudio)
        return try await OwnerVoiceModelCache.shared.score(samples16k: samples16k, profile: profile)
        #else
        return nil
        #endif
    }

    public static func match(file: URL, spans: [SpeakerTurns.Span]) async throws -> Match? {
        guard let profile = OwnerVoiceProfile.load() else { return nil }
        #if canImport(FluidAudio)
        return try await LocalInferenceScheduler.shared.withPermit(priority: .background) {
            try Task.checkCancellation()
            return try infer(file: file, spans: spans, profile: profile)
        }
        #else
        return nil
        #endif
    }

    /// Raw voice vectors for the given spans, for local experiments (trial profiles of other
    /// voices, threshold calibration). Biometric data: callers keep it local and never sync it.
    public struct VoiceEmbeddings: Sendable {
        public struct Window: Sendable {
            public let start: Double
            public let end: Double
            public let embedding: [Double]
        }
        public let windows: [Window]
        public let embeddingWeightsSHA256: String
        public let fbankWeightsSHA256: String
    }

    public static func embeddings(file: URL, spans: [SpeakerTurns.Span], limit: Int) async throws -> VoiceEmbeddings? {
        #if canImport(FluidAudio)
        return try await LocalInferenceScheduler.shared.withPermit(priority: .background) {
            try Task.checkCancellation()
            return try embed(file: file, windows: windows(for: spans, limit: limit))
        }
        #else
        return nil
        #endif
    }

    #if canImport(FluidAudio)
    /// Non-overlapping 2–6 s windows inside the spans, thinned evenly to `limit`.
    private static func windows(for spans: [SpeakerTurns.Span], limit: Int) -> [(Double, Double)] {
        var windows: [(Double, Double)] = []
        for span in spans.sorted(by: { $0.start < $1.start }) {
            var start = span.start + 0.15
            let end = span.end - 0.15
            while end - start >= 2 {
                let stop = min(start + 6, end)
                windows.append((start, stop))
                start = stop
            }
        }
        // Spread evidence across the recording; the first 30 seconds must not
        // decide the identity of an entire long recording.
        if limit > 1, windows.count > limit {
            let all = windows
            windows = (0..<limit).map { all[$0 * (all.count - 1) / (limit - 1)] }
        }
        return windows
    }

    private static func infer(file: URL, spans: [SpeakerTurns.Span], profile: OwnerVoiceProfile) throws -> Match? {
        let windows = windows(for: spans, limit: 5)
        guard windows.count >= 2, windows.reduce(0, { $0 + $1.1 - $1.0 }) >= 6 else { return nil }
        guard let result = try embed(file: file, windows: windows, expecting: profile) else { return nil }
        let scores = result.windows.map { zip($0.embedding, profile.embedding).reduce(0) { $0 + $1.0 * $1.1 } }
        return Match(isOwner: accepted(scores: scores, threshold: profile.threshold),
                     score: scores.sorted()[scores.count / 2], profileID: profile.id)
    }

    /// One unit-length vector per window. With `expecting`, returns nil before loading any model
    /// when the installed weights are not the ones the profile was made with.
    private static func embed(file: URL, windows: [(Double, Double)],
                              expecting profile: OwnerVoiceProfile? = nil) throws -> VoiceEmbeddings? {
        guard !windows.isEmpty else { return nil }
        guard let models = try loadModels(expecting: profile) else { return nil }
        let source = try AVAudioFile(forReading: file)
        let format = source.processingFormat
        let converter = AudioConverter()
        var result: [VoiceEmbeddings.Window] = []
        for (start, end) in windows {
            try Task.checkCancellation()
            let vector: [Double] = try autoreleasepool {
                source.framePosition = AVAudioFramePosition(start * format.sampleRate)
                let capacity = AVAudioFrameCount((end-start) * format.sampleRate)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                    throw CocoaError(.fileReadUnknown)
                }
                try source.read(into: buffer, frameCount: capacity)
                let samples = try converter.resampleBuffer(buffer)
                return try embed(samples16k: samples, using: models)
            }
            result.append(.init(start: start, end: end, embedding: vector))
        }
        return VoiceEmbeddings(
            windows: result,
            embeddingWeightsSHA256: models.embeddingWeightsSHA256,
            fbankWeightsSHA256: models.fbankWeightsSHA256
        )
    }

    fileprivate struct LoadedModels: @unchecked Sendable {
        let fbank: MLModel
        let encoder: MLModel
        let audioShape: [NSNumber]
        let weightShape: [NSNumber]
        let embeddingWeightsSHA256: String
        let fbankWeightsSHA256: String
    }

    fileprivate static func locateModelDirectory() -> URL? {
        let directory = OfflineDiarizerModels.defaultModelsDirectory()
        let candidates = ["speaker-diarization", "speaker-diarization-coreml/offline", "speaker-diarization-coreml"]
        return candidates.map { directory.appendingPathComponent($0) }.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("FBank.mlmodelc").path) &&
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("Embedding.mlmodelc").path)
        }
    }

    private struct WeightStamp: Equatable, Sendable {
        let seconds: Int
        let nanos: Int
        let size: Int64
        let inode: UInt64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            size = info.st_size
            inode = UInt64(info.st_ino)
        }
    }

    private struct CachedWeightDigests: Sendable {
        let directoryPath: String
        let embeddingStamp: WeightStamp
        let fbankStamp: WeightStamp
        let embedding: String
        let fbank: String
    }

    private static let digestCache = OSAllocatedUnfairLock<CachedWeightDigests?>(initialState: nil)

    fileprivate static func weightDigests(in modelDirectory: URL) throws -> (embedding: String, fbank: String) {
        let embeddingURL = modelDirectory.appendingPathComponent("Embedding.mlmodelc/weights/weight.bin")
        let fbankURL = modelDirectory.appendingPathComponent("FBank.mlmodelc/weights/weight.bin")
        let embeddingStamp = WeightStamp(embeddingURL)
        let fbankStamp = WeightStamp(fbankURL)
        let dirPath = modelDirectory.standardizedFileURL.path
        if let embeddingStamp, let fbankStamp,
           let cached = digestCache.withLock({ $0 }),
           cached.directoryPath == dirPath,
           cached.embeddingStamp == embeddingStamp,
           cached.fbankStamp == fbankStamp {
            return (cached.embedding, cached.fbank)
        }
        func digest(_ url: URL) throws -> String {
            SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
                .map { String(format: "%02x", $0) }
                .joined()
        }
        let embedding = try digest(embeddingURL)
        let fbank = try digest(fbankURL)
        if let embeddingStamp, let fbankStamp {
            let entry = CachedWeightDigests(
                directoryPath: dirPath,
                embeddingStamp: embeddingStamp,
                fbankStamp: fbankStamp,
                embedding: embedding,
                fbank: fbank
            )
            digestCache.withLock { $0 = entry }
        }
        return (embedding, fbank)
    }

    fileprivate static func loadModels(expecting profile: OwnerVoiceProfile? = nil) throws -> LoadedModels? {
        guard let modelDirectory = locateModelDirectory() else { return nil }
        let digests = try weightDigests(in: modelDirectory)
        if let profile {
            guard digests.embedding == profile.embeddingWeightsSHA256,
                  digests.fbank == profile.fbankWeightsSHA256 else { return nil }
        }
        let cpu = MLModelConfiguration(); cpu.computeUnits = .cpuOnly
        let ane = MLModelConfiguration(); ane.computeUnits = .cpuAndNeuralEngine
        let fbank = try MLModel(contentsOf: modelDirectory.appendingPathComponent("FBank.mlmodelc"), configuration: cpu)
        let encoder = try MLModel(contentsOf: modelDirectory.appendingPathComponent("Embedding.mlmodelc"), configuration: ane)
        guard let audioShape = fbank.modelDescription.inputDescriptionsByName["audio"]?.multiArrayConstraint?.shape,
              let weightShape = encoder.modelDescription.inputDescriptionsByName["weights"]?.multiArrayConstraint?.shape,
              audioShape.reduce(1, { $0 * $1.intValue }) == 160000 else { return nil }
        return LoadedModels(
            fbank: fbank,
            encoder: encoder,
            audioShape: audioShape,
            weightShape: weightShape,
            embeddingWeightsSHA256: digests.embedding,
            fbankWeightsSHA256: digests.fbank
        )
    }

    fileprivate static func embed(samples16k samples: [Float], using models: LoadedModels) throws -> [Double] {
        guard !samples.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return try autoreleasepool {
            let audio = try MLMultiArray(shape: models.audioShape, dataType: .float32)
            let pointer = audio.dataPointer.assumingMemoryBound(to: Float.self)
            for index in 0..<audio.count { pointer[index] = samples[index % samples.count] }
            let prediction = try models.fbank.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio]))
            guard let features = prediction.featureValue(for: "fbank_features")?.multiArrayValue,
                  features.shape.count == 4, features.dataType == .float32 else { throw CocoaError(.fileReadCorruptFile) }
            recenter(features, audio: pointer, count: audio.count)
            let weights = try MLMultiArray(shape: models.weightShape, dataType: .float32)
            let weightPointer = weights.dataPointer.assumingMemoryBound(to: Float.self)
            for index in 0..<weights.count { weightPointer[index] = 1 }
            let output = try models.encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "fbank_features": features, "weights": weights]))
            guard let vector = output.featureValue(for: "embedding")?.multiArrayValue, vector.count == 256 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let values = (0..<vector.count).map { vector[$0].doubleValue }
            let norm = sqrt(values.reduce(0) { $0 + $1*$1 })
            guard norm > 0, norm.isFinite else { throw CocoaError(.fileReadCorruptFile) }
            return values.map { $0 / norm }
        }
    }

    /// Same digital-silence correction as FluidAudio's offline embedSpan path.
    private static func recenter(_ features: MLMultiArray, audio: UnsafePointer<Float>, count: Int) {
        var prefix = [Int](repeating: 0, count: count+1)
        for index in 0..<count { prefix[index+1] = prefix[index] + (audio[index] != 0 ? 1 : 0) }
        let frames = features.shape[3].intValue
        let voiced = (0..<frames).filter { frame in
            let start = min(frame*160, count), end = min(frame*160+400, count)
            return prefix[end] > prefix[start]
        }
        guard !voiced.isEmpty, voiced.count < frames else { return }
        let pointer = features.dataPointer.assumingMemoryBound(to: Float.self)
        let bandStride = features.strides[2].intValue, frameStride = features.strides[3].intValue
        for band in 0..<features.shape[2].intValue {
            let row = pointer + band*bandStride
            let mean = voiced.reduce(Float(0)) { $0 + row[$1*frameStride] } / Float(voiced.count)
            for frame in 0..<frames { row[frame*frameStride] -= mean }
        }
    }
    #endif
}

#if canImport(FluidAudio)
/// Keeps the WeSpeaker FBank + Embedding models warm for live owner voice verification and
/// serializes inference through `LocalInferenceScheduler` at `.live` priority.
private actor OwnerVoiceModelCache {
    static let shared = OwnerVoiceModelCache()

    private var models: OwnerVoiceVerifier.LoadedModels?

    func prepare(expecting profile: OwnerVoiceProfile) async throws -> OwnerVoiceAvailability {
        let availability = OwnerVoiceVerifier.availability(profile: profile)
        guard availability.isReady else { return availability }
        let loaded = try await LocalInferenceScheduler.shared.withPermit(priority: .live) {
            try Task.checkCancellation()
            return try await self.loadedModels(expecting: profile)
        }
        return loaded != nil ? .ready : OwnerVoiceVerifier.availability(profile: profile)
    }

    func score(samples16k: [Float], profile: OwnerVoiceProfile) async throws -> OwnerVoiceCheckResult? {
        try await LocalInferenceScheduler.shared.withPermit(priority: .live) {
            try Task.checkCancellation()
            guard let loaded = try await self.loadedModels(expecting: profile) else { return nil }
            do {
                let embedding = try OwnerVoiceVerifier.embed(samples16k: samples16k, using: loaded)
                await LocalModelResources.touch("owner-voice")
                let similarity = OwnerVoiceVerifier.cosineSimilarity(embedding, profile.embedding)
                guard similarity.isFinite else { return nil }
                return OwnerVoiceCheckResult(
                    isOwner: similarity >= profile.threshold,
                    score: similarity,
                    threshold: profile.threshold,
                    profileID: profile.id
                )
            } catch {
                await LocalModelResources.touch("owner-voice")
                throw error
            }
        }
    }

    private func unload() { models = nil }

    private func loadedModels(expecting profile: OwnerVoiceProfile) async throws -> OwnerVoiceVerifier.LoadedModels? {
        if let models,
           models.embeddingWeightsSHA256 == profile.embeddingWeightsSHA256,
           models.fbankWeightsSHA256 == profile.fbankWeightsSHA256 {
            await LocalModelResources.used("owner-voice") { await self.unload() }
            return models
        }
        guard let loaded = try OwnerVoiceVerifier.loadModels(expecting: profile) else { return nil }
        models = loaded
        await LocalModelResources.used("owner-voice") { await self.unload() }
        return loaded
    }
}
#endif
