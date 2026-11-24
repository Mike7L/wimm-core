@preconcurrency import AVFoundation
import Foundation
import NaturalLanguage
import Observation
import WimmDomain
import WimmInfrastructure

@MainActor
public protocol PersonalDocumentSpeechSynthesizing: AnyObject {
    var speechRate: Float { get set }
    var voiceIdentifier: String? { get set }
    func speak(_ text: String, onFinish: @escaping @MainActor () -> Void)
    func stop()
}

/// One block the paragraph reader can show or speak. `heading` is the nearest
/// title above the block; a heading's own title is `text`.
public struct SpokenParagraph: Equatable, Sendable {
    public let id: Int
    public let text: String
    public let heading: String?
    public init(id: Int, text: String, heading: String?) {
        self.id = id
        self.text = text
        self.heading = heading
    }
}

public struct DocumentSpeechVoiceChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let language: String
    /// `AVSpeechSynthesisVoiceQuality.rawValue` (1 compact, 2 enhanced, 3 premium).
    public let quality: Int
    public var isCompact: Bool { quality <= AVSpeechSynthesisVoiceQuality.default.rawValue }
    public init(id: String, name: String, language: String, quality: Int) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
    }
}

/// Speaks a Personal document block by block from any paragraph, advancing
/// through subsequent paragraphs until stopped or the end of the document.
@Observable @MainActor
public final class PersonalDocumentSpeech {
    public private(set) var speakingBlockID: Int?
    public private(set) var paragraphs: [SpokenParagraph] = []
    public private(set) var index: Int = 0
    public private(set) var rateMultiplier: Double = 1
    public private(set) var voiceIdentifier: String?
    public var isSpeaking: Bool { speakingBlockID != nil }
    public var currentParagraph: SpokenParagraph? {
        paragraphs.indices.contains(index) ? paragraphs[index] : nil
    }

    @ObservationIgnored private let synthesizer: PersonalDocumentSpeechSynthesizing
    @ObservationIgnored private var generation = 0

    public init(synthesizer: PersonalDocumentSpeechSynthesizing = AVPersonalDocumentSpeechSynthesizer()) {
        self.synthesizer = synthesizer
        synthesizer.speechRate = Self.utteranceRate(forMultiplier: 1)
    }

    public func toggle(blockID: Int, in document: PersonalDocument) {
        if speakingBlockID == blockID {
            stop()
        } else {
            start(from: blockID, in: document)
        }
    }

    public func startFromBeginning(in document: PersonalDocument) {
        let candidate = document.blocks.first { block in
            !Self.isEditorialPreamble(block) && Self.spokenText(for: block, in: document) != nil
        } ?? document.blocks.first { Self.spokenText(for: $0, in: document) != nil }
        guard let candidate else { stop(); return }
        start(from: candidate.id, in: document)
    }

    public func start(from blockID: Int, in document: PersonalDocument) {
        if let block = document.blocks.first(where: { $0.id == blockID }),
           Self.isEditorialPreamble(block),
           let text = Self.spokenText(for: block, in: document) {
            let rest = Self.spokenParagraphs(in: document).filter { $0.id > blockID }
            paragraphs = [SpokenParagraph(id: block.id, text: text, heading: nil)] + rest
            index = 0
            beginSpeaking()
            return
        }
        loadParagraphs(in: document)
        guard let start = paragraphs.firstIndex(where: { $0.id == blockID })
            ?? paragraphs.firstIndex(where: { $0.id > blockID }) else {
            stop()
            return
        }
        index = start
        beginSpeaking()
    }

    /// Rebuilds the paragraph list from the document and keeps the current block
    /// when it is still there. Restarts speech only when that block's text changed.
    public func align(to document: PersonalDocument) {
        let previousText = currentParagraph?.text
        let currentID = currentParagraph?.id
        loadParagraphs(in: document)
        guard !paragraphs.isEmpty else {
            index = 0
            if isSpeaking { stop() }
            return
        }
        if let currentID, let newIndex = paragraphs.firstIndex(where: { $0.id == currentID }) {
            index = newIndex
        } else {
            index = min(index, paragraphs.count - 1)
        }
        if isSpeaking, currentParagraph?.text != previousText {
            beginSpeaking()
        }
    }

    public func playCurrent() {
        guard currentParagraph != nil else { return }
        beginSpeaking()
    }

    public func advanceParagraph() {
        guard !paragraphs.isEmpty else { return }
        guard index + 1 < paragraphs.count else {
            if isSpeaking { stop() }
            return
        }
        index += 1
        if isSpeaking { beginSpeaking() }
    }

    public func retreatParagraph() {
        guard !paragraphs.isEmpty else { return }
        if index > 0 { index -= 1 }
        if isSpeaking { beginSpeaking() }
    }

    /// `multiplier` is relative to the system default. The speech API tops out at 2×.
    public func setRateMultiplier(_ multiplier: Double, restartIfSpeaking: Bool = true) {
        rateMultiplier = min(2, max(0.75, multiplier))
        synthesizer.speechRate = Self.utteranceRate(forMultiplier: rateMultiplier)
        if restartIfSpeaking, isSpeaking { beginSpeaking() }
    }

    public func setVoiceIdentifier(_ identifier: String?, restartIfSpeaking: Bool = true) {
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceIdentifier = (trimmed?.isEmpty == false) ? trimmed : nil
        synthesizer.voiceIdentifier = voiceIdentifier
        if restartIfSpeaking, isSpeaking { beginSpeaking() }
    }

    public static func utteranceRate(forMultiplier multiplier: Double) -> Float {
        let clamped = min(2, max(0.75, multiplier))
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(clamped)
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, rate))
    }

    /// How long a silent reader should hold a paragraph. 170 words/minute at 1×.
    public static func visualDwellSeconds(wordCount: Int, rateMultiplier: Double) -> Double {
        let multiplier = min(2, max(0.75, rateMultiplier))
        let words = max(wordCount, 1)
        return max(0.7, Double(words) / (170 * multiplier) * 60)
    }

    public static func wordCount(_ text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    public func stop() {
        generation += 1
        speakingBlockID = nil
        synthesizer.stop()
    }

    private func loadParagraphs(in document: PersonalDocument) {
        paragraphs = Self.spokenParagraphs(in: document)
    }

    private func beginSpeaking() {
        guard paragraphs.indices.contains(index) else {
            stop()
            return
        }
        generation += 1
        speak(paragraphs[index], generation: generation)
    }

    private func speak(_ item: SpokenParagraph, generation: Int) {
        speakingBlockID = item.id
        synthesizer.speechRate = Self.utteranceRate(forMultiplier: rateMultiplier)
        synthesizer.voiceIdentifier = voiceIdentifier
        synthesizer.speak(item.text) { [weak self] in
            guard let self, self.generation == generation else { return }
            if self.index + 1 < self.paragraphs.count {
                self.index += 1
                self.beginSpeaking()
            } else {
                self.speakingBlockID = nil
            }
        }
    }

    // MARK: - Block text extraction

    public static func spokenParagraphs(in document: PersonalDocument) -> [SpokenParagraph] {
        var stack: [(level: Int, title: String)] = []
        var result: [SpokenParagraph] = []
        for block in document.blocks {
            if isEditorialPreamble(block) { continue }
            guard let text = spokenText(for: block, in: document) else { continue }
            if case .heading(let level) = block.kind {
                stack.removeAll { $0.level >= level }
                result.append(SpokenParagraph(id: block.id, text: text, heading: stack.last?.title))
                stack.append((level, text))
            } else {
                result.append(SpokenParagraph(id: block.id, text: text, heading: stack.last?.title))
            }
        }
        return result
    }

    public static func queue(from startID: Int, in document: PersonalDocument) -> [(id: Int, text: String)] {
        document.blocks.compactMap { block in
            guard block.id >= startID else { return nil }
            if block.id != startID, isEditorialPreamble(block) { return nil }
            guard let text = spokenText(for: block, in: document) else { return nil }
            return (block.id, text)
        }
    }

    public static func isEditorialPreamble(_ block: PersonalDocument.Block) -> Bool {
        block.markdown.hasPrefix("**Редакция:")
    }

    public static func spokenText(for block: PersonalDocument.Block, in document: PersonalDocument) -> String? {
        if case .hidden = block.kind { return nil }
        let markdown = document.displayMarkdown(for: block)
        guard !markdown.isEmpty,
              markdown.range(of: #"^!\[[^\]]*\]\([^)]+\)$"#, options: .regularExpression) == nil else {
            return nil
        }
        let parsed = MarkdownDocumentParser.parse(markdown)
        var parts: [String] = []
        for item in parsed {
            switch item {
            case .heading(_, let text), .paragraph(let text), .quote(let text):
                if let plain = inlinePlainText(text) { parts.append(plain) }
            case .list(let listItems):
                for entry in listItems {
                    if let plain = inlinePlainText(entry.content) { parts.append(plain) }
                }
            case .table(let header, let rows):
                for row in [header] + rows {
                    let line = row.compactMap(inlinePlainText).joined(separator: ", ")
                    if !line.isEmpty { parts.append(line) }
                }
            case .code(_, let content):
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            case .rule:
                break
            }
        }
        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    private static func inlinePlainText(_ markdown: String) -> String? {
        let withoutImages = markdown.replacingOccurrences(
            of: #"!\[([^\]]*)\]\([^)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        let raw: String
        if let parsed = try? AttributedString(markdown: withoutImages, options: options) {
            raw = String(parsed.characters)
        } else {
            raw = withoutImages
        }
        let cleaned = raw
            .replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

@MainActor
public final class AVPersonalDocumentSpeechSynthesizer: NSObject, PersonalDocumentSpeechSynthesizing, AVSpeechSynthesizerDelegate {
    public override init() { super.init() }
    public var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var voiceIdentifier: String?
    /// Reused across utterances: allocating a fresh `AVSpeechSynthesizer` per paragraph
    /// adds ~220–270 ms of daemon warm-up on every block (measured 2026-11-23 on Mac M1).
    private var synthesizer: AVSpeechSynthesizer?
    private var activeUtteranceID: ObjectIdentifier?
    private var onFinish: (@MainActor () -> Void)?

    public func speak(_ text: String, onFinish: @escaping @MainActor () -> Void) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, speechRate))
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.bestVoice(for: text)
        }
        activeUtteranceID = ObjectIdentifier(utterance)
        self.onFinish = onFinish
        let synth = sharedSynthesizer()
        synth.speak(utterance)
    }

    public func stop() {
        activeUtteranceID = nil
        onFinish = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func sharedSynthesizer() -> AVSpeechSynthesizer {
        if let synthesizer { return synthesizer }
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        synthesizer = synth
        return synth
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finishedID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.activeUtteranceID == finishedID else { return }
            self.activeUtteranceID = nil
            let callback = self.onFinish
            self.onFinish = nil
            callback?()
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let canceledID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.activeUtteranceID == canceledID else { return }
            self.activeUtteranceID = nil
            self.onFinish = nil
        }
    }

    public static func voiceChoices(languagePrefix: String) -> [DocumentSpeechVoiceChoice] {
        let prefix = languagePrefix.lowercased()
        return AVSpeechSynthesisVoice.speechVoices().compactMap { voice in
            guard voice.language.lowercased().hasPrefix(prefix) else { return nil }
            return DocumentSpeechVoiceChoice(
                id: voice.identifier, name: voice.name, language: voice.language, quality: voice.quality.rawValue)
        }
        .sorted { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public static func bestVoice(for text: String) -> AVSpeechSynthesisVoice? {
        let language = preferredLanguageTag(for: text)
        let prefix = String(language.prefix(2)).lowercased()
        let matching = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(prefix)
        }
        if let best = matching.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return best
        }
        return AVSpeechSynthesisVoice(language: language)
    }

    public static func preferredLanguageTag(for text: String) -> String {
        if let configured = UserDefaults.standard.string(forKey: DefaultsKey.ttsLanguage),
           !configured.isEmpty, configured != "system" {
            return configured
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage {
            switch dominant {
            case .russian: return "ru-RU"
            case .ukrainian: return "uk-UA"
            case .english: return "en-US"
            case .german: return "de-DE"
            case .french: return "fr-FR"
            case .spanish: return "es-ES"
            case .italian: return "it-IT"
            case .portuguese: return "pt-BR"
            case .simplifiedChinese: return "zh-CN"
            case .traditionalChinese: return "zh-TW"
            case .japanese: return "ja-JP"
            case .korean: return "ko-KR"
            default: break
            }
        }
        if text.range(of: #"[А-Яа-яЁё]"#, options: .regularExpression) != nil {
            return "ru-RU"
        }
        return AVSpeechSynthesisVoice.currentLanguageCode()
    }
}

/// Document reader synthesizer that uses on-device Core ML Russian speech:
/// 1. `TeraSpeech` (`TeraTTSv2 ru_f2` INT8 + SQLite/Core ML Russian stress, iOS 17+ / macOS 14+) when installed or auto-downloadable.
/// 2. `NeuralSpeech` (`Supertonic-3 F4`, 4 steps, iOS 18+ / macOS 15+) otherwise.
/// 3. Falls back immediately to a reused `AVPersonalDocumentSpeechSynthesizer` while models
///    download/warm up, on iOS 17 without TeraTTSv2, on non-Russian text, when an explicit system
///    voice is selected, or on any synthesis/playback error.
///
/// Plays synthesized PCM via `AVAudioPlayer(data:)` and never touches `AVAudioSession`
/// (iOS audio session configuration belongs solely to `RecordingAudioSession`).
@MainActor
public final class NeuralPersonalDocumentSpeechSynthesizer: NSObject, PersonalDocumentSpeechSynthesizing, AVAudioPlayerDelegate {
    public static let neuralVoiceIdentifier = "wimm.neural.supertonic3.F4"
    public static let teraVoiceIdentifierPrefix = "wimm.neural.teratts2."
    public static let teraVoiceIdentifier = teraVoiceIdentifier(for: .ruF2)
    public static let defaultVoice = NeuralSpeech.Voice("F4")
    public static var isNeuralSupported: Bool { NeuralSpeech.isSupportedOnCurrentOS }
    public static var isTeraInstalled: Bool { TeraSpeech.isInstalled }
    public static var canPrepareTera: Bool { TeraSpeech.canPrepare }

    public static func teraVoiceIdentifier(for voice: TeraSpeech.Voice) -> String {
        teraVoiceIdentifierPrefix + voice.rawValue
    }

    public static func teraVoice(forIdentifier id: String?) -> TeraSpeech.Voice? {
        guard let id, id.hasPrefix(teraVoiceIdentifierPrefix) else { return nil }
        return TeraSpeech.Voice(rawValue: String(id.dropFirst(teraVoiceIdentifierPrefix.count)))
    }

    public var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var voiceIdentifier: String?

    private let voice: NeuralSpeech.Voice
    private let fallback: PersonalDocumentSpeechSynthesizing
    private let isSupported: @Sendable () -> Bool
    private let isReady: @Sendable (NeuralSpeech.Voice) async -> Bool
    private let prepareNeural: @Sendable (NeuralSpeech.Voice) async throws -> Void
    private let synthesizeNeural: @Sendable (String, NeuralSpeech.Voice, Float) async throws -> [Float]
    private let isTeraAvailable: @Sendable () -> Bool
    private let isTeraReady: @Sendable () async -> Bool
    private let prepareTera: @Sendable () async throws -> Void
    private let synthesizeTera: @Sendable (String, TeraSpeech.Voice, Float) async throws -> [Float]
    private let playSamplesHook: (@MainActor ([Float], @escaping @MainActor () -> Void) throws -> Void)?
    private let stopSamplesHook: (@MainActor () -> Void)?

    private var generation = 0
    private var speakTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var attemptedPrepareVoices: Set<NeuralSpeech.Voice> = []
    private var teraPrepareTask: Task<Void, Never>?
    private var didAttemptTeraPrepare = false
    private var didFailTeraPrepare = false
    private var player: AVAudioPlayer?
    private var activePlayerID: ObjectIdentifier?
    private var onFinish: (@MainActor () -> Void)?

    public init(
        voice: NeuralSpeech.Voice = NeuralPersonalDocumentSpeechSynthesizer.defaultVoice,
        fallback: PersonalDocumentSpeechSynthesizing = AVPersonalDocumentSpeechSynthesizer(),
        isSupported: @escaping @Sendable () -> Bool = { NeuralSpeech.isSupportedOnCurrentOS },
        isReady: @escaping @Sendable (NeuralSpeech.Voice) async -> Bool = { await NeuralSpeech.shared.isReady(for: $0) },
        prepareNeural: @escaping @Sendable (NeuralSpeech.Voice) async throws -> Void = { try await NeuralSpeech.shared.prepare(voices: [$0]) },
        synthesizeNeural: @escaping @Sendable (String, NeuralSpeech.Voice, Float) async throws -> [Float] = { try await NeuralSpeech.shared.synthesize($0, voice: $1, speed: $2) },
        isTeraAvailable: @escaping @Sendable () -> Bool = { TeraSpeech.canPrepare },
        isTeraReady: @escaping @Sendable () async -> Bool = { await TeraSpeech.shared.isReady },
        prepareTera: @escaping @Sendable () async throws -> Void = { try await TeraSpeech.shared.prepare() },
        synthesizeTera: @escaping @Sendable (String, TeraSpeech.Voice, Float) async throws -> [Float] = { try await TeraSpeech.shared.synthesize($0, voice: $1, speed: $2) },
        playSamples: (@MainActor ([Float], @escaping @MainActor () -> Void) throws -> Void)? = nil,
        stopSamples: (@MainActor () -> Void)? = nil
    ) {
        self.voice = voice
        self.fallback = fallback
        self.isSupported = isSupported
        self.isReady = isReady
        self.prepareNeural = prepareNeural
        self.synthesizeNeural = synthesizeNeural
        self.isTeraAvailable = isTeraAvailable
        self.isTeraReady = isTeraReady
        self.prepareTera = prepareTera
        self.synthesizeTera = synthesizeTera
        self.playSamplesHook = playSamples
        self.stopSamplesHook = stopSamples
        super.init()
    }

    public func speak(_ text: String, onFinish: @escaping @MainActor () -> Void) {
        stop()
        let currentGeneration = generation
        let parsedChoice = TTSVoiceChoice.parse(voiceIdentifier, default: .auto)

        let isRussian = AVPersonalDocumentSpeechSynthesizer.preferredLanguageTag(for: text)
            .lowercased()
            .hasPrefix("ru")
        guard isRussian else {
            speakWithFallback(text, choice: parsedChoice, onFinish: onFinish)
            return
        }

        let explicitTeraVoice: TeraSpeech.Voice?
        let explicitSupertonicVoice: NeuralSpeech.Voice?
        let autoBest: Bool
        switch parsedChoice {
        case .auto:
            explicitTeraVoice = nil
            explicitSupertonicVoice = nil
            autoBest = true
        case .tera(let v):
            explicitTeraVoice = v
            explicitSupertonicVoice = nil
            autoBest = false
        case .supertonic(let name):
            explicitTeraVoice = nil
            explicitSupertonicVoice = NeuralSpeech.Voice(name)
            autoBest = false
        case .system:
            speakWithFallback(text, choice: parsedChoice, onFinish: onFinish)
            return
        }

        let explicitTera = explicitTeraVoice != nil
        let explicitSupertonic = explicitSupertonicVoice != nil
        let allowTera = (explicitTera || autoBest) && isTeraAvailable() && !didFailTeraPrepare
        let allowSupertonic = (explicitSupertonic || autoBest || explicitTera) && isSupported()
        guard allowTera || allowSupertonic else {
            speakWithFallback(text, choice: parsedChoice, onFinish: onFinish)
            return
        }

        let speed = Self.neuralSpeed(forUtteranceRate: speechRate)
        let targetSupertonicVoice = explicitSupertonicVoice ?? voice
        let targetTeraVoice = explicitTeraVoice ?? .defaultVoice
        let checkTera = isTeraReady
        let synthTera = synthesizeTera
        let checkSupertonic = isReady
        let synthSupertonic = synthesizeNeural

        speakTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if allowTera {
                let teraReady = await checkTera()
                guard !Task.isCancelled, self.generation == currentGeneration else { return }
                if teraReady {
                    do {
                        let samples = try await synthTera(text, targetTeraVoice, speed)
                        guard !Task.isCancelled, self.generation == currentGeneration else { return }
                        if !samples.isEmpty {
                            try self.play(samples: samples, generation: currentGeneration, onFinish: onFinish)
                            return
                        }
                    } catch {
                        guard !Task.isCancelled, self.generation == currentGeneration else { return }
                        self.stopLocalPlayback()
                        log("[DocumentSpeech] TeraSpeech failed, falling back: \(error.localizedDescription)")
                    }
                } else {
                    self.startBackgroundTeraPrepareIfNeeded()
                }
            }

            if allowSupertonic && !explicitTera {
                let ready = await checkSupertonic(targetSupertonicVoice)
                guard !Task.isCancelled, self.generation == currentGeneration else { return }
                if ready {
                    do {
                        let samples = try await synthSupertonic(text, targetSupertonicVoice, speed)
                        guard !Task.isCancelled, self.generation == currentGeneration else { return }
                        if !samples.isEmpty {
                            try self.play(samples: samples, generation: currentGeneration, onFinish: onFinish)
                            return
                        }
                    } catch {
                        guard !Task.isCancelled, self.generation == currentGeneration else { return }
                        self.stopLocalPlayback()
                    }
                } else if !allowTera {
                    // Only warm Supertonic when TeraTTSv2 is not active.
                    self.startBackgroundPrepareIfNeeded(for: targetSupertonicVoice)
                }
            } else if explicitTera && allowSupertonic {
                // If user explicitly picked Tera and it's warming up, use Supertonic ONLY if already ready.
                let ready = await checkSupertonic(targetSupertonicVoice)
                guard !Task.isCancelled, self.generation == currentGeneration else { return }
                if ready, let samples = try? await synthSupertonic(text, targetSupertonicVoice, speed), !samples.isEmpty {
                    guard !Task.isCancelled, self.generation == currentGeneration else { return }
                    if (try? self.play(samples: samples, generation: currentGeneration, onFinish: onFinish)) != nil {
                        return
                    }
                    self.stopLocalPlayback()
                }
            }

            guard !Task.isCancelled, self.generation == currentGeneration else { return }
            self.speakWithFallback(text, choice: parsedChoice, onFinish: onFinish)
        }
    }

    public func stop() {
        generation += 1
        speakTask?.cancel()
        speakTask = nil
        stopLocalPlayback()
        fallback.stop()
    }

    private func speakWithFallback(_ text: String, choice: TTSVoiceChoice, onFinish: @escaping @MainActor () -> Void) {
        fallback.speechRate = speechRate
        switch choice {
        case .system(let id):
            fallback.voiceIdentifier = id
        case .auto, .tera, .supertonic:
            fallback.voiceIdentifier = nil
        }
        fallback.speak(text, onFinish: onFinish)
    }

    private func startBackgroundTeraPrepareIfNeeded() {
        guard !didAttemptTeraPrepare, teraPrepareTask == nil else { return }
        didAttemptTeraPrepare = true
        let prepare = prepareTera
        teraPrepareTask = Task(priority: .utility) { [weak self] in
            var failed = false
            do {
                try await prepare()
            } catch {
                failed = true
                log("[DocumentSpeech] TeraSpeech prepare failed, keeping fallback voice: \(error.localizedDescription)")
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if failed { self.didFailTeraPrepare = true }
                self.teraPrepareTask = nil
            }
        }
    }

    private func startBackgroundPrepareIfNeeded(for targetVoice: NeuralSpeech.Voice? = nil) {
        let resolvedVoice = targetVoice ?? voice
        guard !attemptedPrepareVoices.contains(resolvedVoice), prepareTask == nil else { return }
        attemptedPrepareVoices.insert(resolvedVoice)
        let prepare = prepareNeural
        prepareTask = Task(priority: .utility) { [weak self] in
            do {
                try await prepare(resolvedVoice)
            } catch {
                log("[DocumentSpeech] neural prepare failed, keeping system voice: \(error.localizedDescription)")
            }
            await MainActor.run { [weak self] in
                self?.prepareTask = nil
            }
        }
    }

    private func play(samples: [Float], generation expectedGeneration: Int, onFinish: @escaping @MainActor () -> Void) throws {
        if let playSamplesHook {
            try playSamplesHook(samples) { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                onFinish()
            }
            return
        }
        let wavData = Self.pcm16WAVData(samples: samples)
        let audioPlayer = try AVAudioPlayer(data: wavData)
        audioPlayer.delegate = self
        activePlayerID = ObjectIdentifier(audioPlayer)
        player = audioPlayer
        self.onFinish = onFinish
        guard audioPlayer.play() else {
            activePlayerID = nil
            player = nil
            self.onFinish = nil
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func stopLocalPlayback() {
        activePlayerID = nil
        onFinish = nil
        player?.stop()
        player = nil
        stopSamplesHook?()
    }

    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == finishedID else { return }
            self.activePlayerID = nil
            self.player = nil
            let callback = self.onFinish
            self.onFinish = nil
            callback?()
        }
    }

    public nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let failedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == failedID else { return }
            self.activePlayerID = nil
            self.player = nil
            self.onFinish = nil
        }
    }

    public static func neuralSpeed(forUtteranceRate rate: Float) -> Float {
        let base = max(AVSpeechUtteranceDefaultSpeechRate, 0.01)
        let multiplier = Double(rate / base)
        return Float(min(2.0, max(0.75, multiplier * 1.05)))
    }

    public static func pcm16WAVData(samples: [Float], sampleRate: Int = Int(NeuralSpeech.sampleRate)) -> Data {
        let dataSize = samples.count * MemoryLayout<Int16>.size
        var data = Data(capacity: 44 + dataSize)

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + dataSize))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(UInt32(dataSize))

        for sample in samples {
            let clamped: Float
            if sample.isFinite {
                clamped = min(1, max(-1, sample))
            } else {
                clamped = 0
            }
            let intSample = Int16((clamped * Float(Int16.max)).rounded())
            appendLE(intSample)
        }
        return data
    }
}
