@preconcurrency import AVFoundation
import Foundation
import WimmDocumentUI
import WimmInfrastructure

@MainActor
protocol VikVoicePlaying: AnyObject {
    var onIdle: (() -> Void)? { get set }
    var onStarted: (() -> Void)? { get set }
    var onFailure: (() -> Void)? { get set }
    /// The word being said now, with its neighbours; fires when it changes.
    var onWords: ((VikSpokenWords.Window) -> Void)? { get set }
    func prepare()
    func enqueue(_ text: String)
    func stop()
    /// Wakes a model the system may have unloaded after a long quiet; no-op when warm.
    func warmUp()
}

extension VikVoicePlaying {
    func warmUp() {}
}

/// Which backend and voice Alyona uses. Backed by the shared `TTSVoiceChoice`
/// representation stored in `WimmStudio.vikVoice`.
enum VikVoiceKind: Equatable {
    case tera(TeraSpeech.Voice)
    case system(identifier: String?)

    static let teraID = TTSVoiceChoice.tera(.defaultVoice).rawID
    static let systemAutoID = TTSVoiceChoice.systemAutoID
    static let systemPrefix = TTSVoiceChoice.systemPrefix

    static func parse(_ raw: String) -> VikVoiceKind {
        switch TTSVoiceChoice.parse(raw, default: .tera(.defaultVoice)) {
        case .auto: return .tera(.defaultVoice)
        case .tera(let voice): return .tera(voice)
        case .system(let id): return .system(identifier: id)
        }
    }

    var choice: TTSVoiceChoice {
        switch self {
        case .tera(let voice): return .tera(voice)
        case .system(let id): return .system(identifier: id)
        }
    }

    var rawID: String { choice.rawID }
}

/// Speaks Alyona's replies using TeraSpeech (`ru_f1`/`ru_f2`/`ru_m1`/`ru_m5`)
/// or a built-in macOS voice. A cold neural turn
/// stays on the installed Russian system voice; subsequent turns use the selected
/// warmed neural voice.
@MainActor
final class VikVoice: NSObject, VikVoicePlaying, AVSpeechSynthesizerDelegate {
    static let voiceKey = "WimmStudio.vikVoice"
    static let speedKey = "WimmStudio.vikVoiceSpeed"
    static let defaultSpeed: Double = 1.16
    static let speedRange: ClosedRange<Double> = 0.8...1.6

    static var selectedVoice: String {
        get {
            let raw = UserDefaults.standard.string(forKey: voiceKey) ?? VikVoiceKind.teraID
            return VikVoiceKind.parse(raw).rawID
        }
        set { UserDefaults.standard.set(VikVoiceKind.parse(newValue).rawID, forKey: voiceKey) }
    }

    static var selectedKind: VikVoiceKind {
        VikVoiceKind.parse(selectedVoice)
    }

    static var speed: Double {
        get {
            let raw = UserDefaults.standard.object(forKey: speedKey) as? Double ?? defaultSpeed
            return min(max(raw, speedRange.lowerBound), speedRange.upperBound)
        }
        set {
            let clamped = min(max(newValue, speedRange.lowerBound), speedRange.upperBound)
            UserDefaults.standard.set(clamped, forKey: speedKey)
        }
    }

    static func displayName(for id: String) -> String {
        TTSVoiceChoice.displayName(for: VikVoiceKind.parse(id).choice)
    }

    static func systemVoiceChoices() -> [DocumentSpeechVoiceChoice] {
        AVPersonalDocumentSpeechSynthesizer.voiceChoices(languagePrefix: "ru")
    }

    static func systemVoiceLabel(_ voice: DocumentSpeechVoiceChoice) -> String {
        TTSVoiceChoice.systemVoiceLabel(voice)
    }

    private enum ActiveMode {
        case tera(TeraSpeech.Voice)
        case system(String?)
    }

    var onIdle: (() -> Void)?
    var onStarted: (() -> Void)?
    var onFailure: (() -> Void)?
    var onWords: ((VikSpokenWords.Window) -> Void)?
    private let neural = ShoulderVoicePlayer()
    private let system = AVSpeechSynthesizer()
    /// A system-voice utterance and its line in `words`.
    private var utterances: [ObjectIdentifier: Int] = [:]
    /// Every line queued since the last `stop()`; a line's index here is its index in the player.
    private var words = VikSpokenWords()
    private var shownWords: VikSpokenWords.Window?
    private var activeMode: ActiveMode?

    override init() {
        super.init()
        system.delegate = self
        neural.onIdle = { [weak self] in self?.onIdle?() }
        neural.onLineStarted = { [weak self] _ in self?.onStarted?() }
        neural.onFailure = { [weak self] in self?.onFailure?() }
        neural.onLineProgress = { [weak self] line, fraction in
            guard let self else { return }
            self.show(self.words.window(line: line, fraction: fraction))
        }
    }

    private func show(_ window: VikSpokenWords.Window?) {
        guard let window, window != shownWords else { return }
        shownWords = window
        onWords?(window)
    }

    func prepare() {
        switch Self.selectedKind {
        case .tera: neural.prepare()
        case .system: break
        }
    }

    func warmUp() {
        switch Self.selectedKind {
        case .tera: neural.warmUp()
        case .system: break
        }
    }

    func enqueue(_ text: String) {
        if activeMode == nil {
            switch Self.selectedKind {
            case .tera(let voice):
                if neural.isReady {
                    activeMode = .tera(voice)
                } else {
                    neural.prepare()
                    activeMode = .system(nil)
                }
            case .system(let identifier):
                activeMode = .system(identifier)
            }
        }
        // Citations stay visible in the HUD and saved reply, but aren't read aloud.
        let spoken = VikAssistant.withoutCitations(text)
        let line = words.add(spoken)
        switch activeMode ?? .system(nil) {
        case .tera(let voice):
            neural.enqueue(spoken, speaker: .angel, index: line, voice: voice, speed: Float(Self.speed))
        case .system(let identifier):
            let utterance = AVSpeechUtterance(string: spoken)
            utterance.voice = identifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
                ?? AVPersonalDocumentSpeechSynthesizer.bestVoice(for: spoken)
                ?? AVSpeechSynthesisVoice(language: "ru-RU")
            utterance.rate = PersonalDocumentSpeech.utteranceRate(forMultiplier: Self.speed)
            utterances[ObjectIdentifier(utterance)] = line
            system.speak(utterance)
        }
    }

    func stop() {
        utterances = [:]
        system.stopSpeaking(at: .immediate)
        neural.stop()
        activeMode = nil
        words = VikSpokenWords()
        shownWords = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances[id] != nil else { return }
            self.onStarted?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance), offset = characterRange.location
        Task { @MainActor [weak self] in
            guard let self, let line = self.utterances[id] else { return }
            self.show(self.words.window(line: line, utf16Offset: offset))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances.removeValue(forKey: id) != nil, self.utterances.isEmpty else { return }
            self.onIdle?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances.removeValue(forKey: id) != nil else { return }
            self.onFailure?()
        }
    }
}
