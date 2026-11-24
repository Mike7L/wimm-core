@preconcurrency import AVFoundation
import Foundation
import WimmDocumentUI
import WimmInfrastructure

@MainActor
protocol VikVoicePlaying: AnyObject {
    var onIdle: (() -> Void)? { get set }
    var onStarted: (() -> Void)? { get set }
    var onFailure: (() -> Void)? { get set }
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
    case supertonic(String)
    case system(identifier: String?)

    static let teraID = TTSVoiceChoice.tera(.defaultVoice).rawID
    static let systemAutoID = TTSVoiceChoice.systemAutoID
    static let systemPrefix = TTSVoiceChoice.systemPrefix

    static func parse(_ raw: String) -> VikVoiceKind {
        switch TTSVoiceChoice.parse(raw, default: .supertonic("F4")) {
        case .auto: return .tera(.defaultVoice)
        case .tera(let voice): return .tera(voice)
        case .supertonic(let name): return .supertonic(name)
        case .system(let id): return .system(identifier: id)
        }
    }

    var choice: TTSVoiceChoice {
        switch self {
        case .tera(let voice): return .tera(voice)
        case .supertonic(let name): return .supertonic(name)
        case .system(let id): return .system(identifier: id)
        }
    }

    var rawID: String { choice.rawID }
}

/// Speaks Alyona's replies using TeraSpeech (`ru_f1`/`ru_f2`/`ru_m1`/`ru_m5`),
/// local Supertonic-3 (`F1`…`M5`), or a built-in macOS voice. A cold neural turn
/// stays on the installed Russian system voice; subsequent turns use the selected
/// warmed neural voice.
@MainActor
final class VikVoice: NSObject, VikVoicePlaying, AVSpeechSynthesizerDelegate {
    static let voiceKey = "WimmStudio.vikVoice"
    static let speedKey = "WimmStudio.vikVoiceSpeed"
    static let defaultSpeed: Double = 1.16
    static let speedRange: ClosedRange<Double> = 0.8...1.6
    nonisolated static let supertonicVoices = TTSVoiceChoice.supertonicVoices
    nonisolated static let voices = supertonicVoices

    static var selectedVoice: String {
        get {
            let raw = UserDefaults.standard.string(forKey: voiceKey) ?? "F4"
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
        case supertonic(String)
        case system(String?)
    }

    var onIdle: (() -> Void)?
    var onStarted: (() -> Void)?
    var onFailure: (() -> Void)?
    private let neural = ShoulderVoicePlayer()
    private let system = AVSpeechSynthesizer()
    private var utterances: Set<ObjectIdentifier> = []
    private var index = 0
    private var activeMode: ActiveMode?

    override init() {
        super.init()
        system.delegate = self
        neural.onIdle = { [weak self] in self?.onIdle?() }
        neural.onLineStarted = { [weak self] _ in self?.onStarted?() }
        neural.onFailure = { [weak self] in self?.onFailure?() }
    }

    func prepare() {
        switch Self.selectedKind {
        case .tera: neural.prepareTera()
        case .supertonic: neural.prepare()
        case .system: break
        }
    }

    func warmUp() {
        switch Self.selectedKind {
        case .tera: neural.warmUpTera()
        case .supertonic: neural.warmUp()
        case .system: break
        }
    }

    func enqueue(_ text: String) {
        if activeMode == nil {
            switch Self.selectedKind {
            case .tera(let voice):
                if neural.isTeraReady {
                    activeMode = .tera(voice)
                } else {
                    neural.prepareTera()
                    activeMode = .system(nil)
                }
            case .supertonic(let name):
                if neural.isReady {
                    activeMode = .supertonic(name)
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
        switch activeMode ?? .system(nil) {
        case .tera(let voice):
            neural.enqueueTera(spoken, voice: voice, index: index, speed: Float(Self.speed))
            index += 1
        case .supertonic(let name):
            neural.enqueue(spoken, speaker: .demon, index: index,
                           voice: .init(name), speed: Float(Self.speed))
            index += 1
        case .system(let identifier):
            let utterance = AVSpeechUtterance(string: spoken)
            utterance.voice = identifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
                ?? AVPersonalDocumentSpeechSynthesizer.bestVoice(for: spoken)
                ?? AVSpeechSynthesisVoice(language: "ru-RU")
            utterance.rate = PersonalDocumentSpeech.utteranceRate(forMultiplier: Self.speed)
            utterances.insert(ObjectIdentifier(utterance))
            system.speak(utterance)
        }
    }

    func stop() {
        utterances = []
        system.stopSpeaking(at: .immediate)
        neural.stop()
        activeMode = nil
        index = 0
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances.contains(id) else { return }
            self.onStarted?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances.remove(id) != nil, self.utterances.isEmpty else { return }
            self.onIdle?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utterances.remove(id) != nil else { return }
            self.onFailure?()
        }
    }
}
