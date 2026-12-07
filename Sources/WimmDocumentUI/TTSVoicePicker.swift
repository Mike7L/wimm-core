import AVFoundation
import SwiftUI
import WimmInfrastructure

/// Unified representation of any on-device TTS voice choice across Studio and iOS:
/// TeraTTSv2 Core ML (`ru_f2`, `ru_f1`, `ru_m1`, `ru_m5`), Apple system voices, or
/// automatic best local voice.
///
/// Parses all legacy stored preference values (`"tera:ru_f2"`,
/// `"wimm.neural.teratts2.ru_f2"`, `"system:auto"`, raw
/// `AVSpeechSynthesisVoice.identifier`, `""`) without migrating UserDefaults. A stored
/// voice of the removed Supertonic-3 engine (`"F4"`, `"supertonic:M5"`,
/// `"wimm.neural.supertonic3.F4"`) reads as the TeraTTSv2 voice of the same sex.
public enum TTSVoiceChoice: Equatable, Hashable, Sendable {
    case auto
    case tera(TeraSpeech.Voice)
    case system(identifier: String?)

    /// Voice names of the removed Supertonic-3 engine, still found in stored settings.
    static let legacySupertonicVoices = ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"]

    public static let autoID = ""
    public static let teraPrefix = "tera:"
    static let legacySupertonicShortPrefix = "supertonic:"
    public static let systemAutoID = "system:auto"
    public static let systemPrefix = "system:"

    public static let legacyTeraPrefix = "wimm.neural.teratts2."
    static let legacySupertonicPrefix = "wimm.neural.supertonic3."

    /// Shared defaults key for iOS document reading voice.
    public static let iOSDocumentVoiceKey = "Wimm.documentReaderVoiceID"

    public static func parse(_ raw: String?, default fallback: TTSVoiceChoice = .auto) -> TTSVoiceChoice {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }

        if trimmed.hasPrefix(teraPrefix) {
            let name = String(trimmed.dropFirst(teraPrefix.count)).lowercased()
            if let voice = TeraSpeech.Voice(rawValue: name) { return .tera(voice) }
            return .tera(.defaultVoice)
        }
        if trimmed.hasPrefix(legacyTeraPrefix) {
            let name = String(trimmed.dropFirst(legacyTeraPrefix.count)).lowercased()
            if let voice = TeraSpeech.Voice(rawValue: name) { return .tera(voice) }
            return .tera(.defaultVoice)
        }

        for prefix in [legacySupertonicShortPrefix, legacySupertonicPrefix, ""] where trimmed.hasPrefix(prefix) {
            let name = String(trimmed.dropFirst(prefix.count)).uppercased()
            if legacySupertonicVoices.contains(name) {
                return .tera(name.hasPrefix("M") ? .ruM5 : .ruF2)
            }
            if !prefix.isEmpty { return fallback }
        }

        if trimmed == systemAutoID {
            return .system(identifier: nil)
        }
        if trimmed.hasPrefix(systemPrefix) {
            let id = String(trimmed.dropFirst(systemPrefix.count))
            return .system(identifier: id.isEmpty ? nil : id)
        }

        // Legacy raw AVSpeechSynthesisVoice identifier (e.g. com.apple.voice.compact.ru-RU.Milena).
        if trimmed.contains(".") {
            return .system(identifier: trimmed)
        }
        return fallback
    }

    public var rawID: String {
        switch self {
        case .auto:
            return Self.autoID
        case .tera(let voice):
            return Self.teraPrefix + voice.rawValue
        case .system(let identifier):
            return identifier.map { Self.systemPrefix + $0 } ?? Self.systemAutoID
        }
    }

    public var isCustomNeural: Bool {
        switch self {
        case .tera: return true
        case .auto, .system: return false
        }
    }

    public static func displayName(for choice: TTSVoiceChoice) -> String {
        switch choice {
        case .auto:
            return "Авто (лучший локальный)"
        case .tera(let voice):
            return TeraSpeech.isInstalled ? voice.displayName : "\(voice.displayName) · загрузится"
        case .system(let identifier):
            guard let identifier else { return "Системный (лучший)" }
            if let voice = AVSpeechSynthesisVoice(identifier: identifier) {
                return "\(voice.name) · \(qualityTitle(voice.quality.rawValue))"
            }
            return "Системный голос"
        }
    }

    public static func systemVoiceLabel(_ voice: DocumentSpeechVoiceChoice) -> String {
        "\(voice.name) · \(qualityTitle(voice.quality))"
    }

    public static func qualityTitle(_ rawQuality: Int) -> String {
        switch rawQuality {
        case AVSpeechSynthesisVoiceQuality.premium.rawValue: return "премиум"
        case AVSpeechSynthesisVoiceQuality.enhanced.rawValue: return "улучшенный"
        default: return "стандартный"
        }
    }

    /// True when the active selection will sound like a compact Apple voice for Russian text.
    public static func isCompactSystemVoice(
        rawSelection: String?,
        defaultChoice: TTSVoiceChoice = .auto,
        isRussian: Bool,
        systemChoices: [DocumentSpeechVoiceChoice]
    ) -> Bool {
        let choice = parse(rawSelection, default: defaultChoice)
        switch choice {
        case .auto:
            if isRussian && TeraSpeech.canPrepare { return false }
            return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
        case .tera:
            if isRussian && TeraSpeech.canPrepare { return false }
            return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
        case .system(let id):
            guard let id else {
                return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
            }
            return systemChoices.first { $0.id == id }?.isCompact ?? true
        }
    }
}

/// The installed Apple voices of a language, asked from the system once and kept.
/// `AVSpeechSynthesisVoice.speechVoices()` loads the system's speech-voice machinery on
/// the calling thread, and every evaluation of a picker's body used to call it again:
/// three pickers in Studio's menu did so at launch and whenever the menu re-evaluated.
@MainActor
@Observable
public final class SystemVoiceCatalog {
    public static let shared = SystemVoiceCatalog()

    /// Language prefix (lowercased) → its voices.
    @ObservationIgnored private var lists: [String: [DocumentSpeechVoiceChoice]] = [:]
    /// What a deferring picker observes: it changes after `lists` did, never inside the
    /// view update that asked for a list.
    private var revision = 0
    @ObservationIgnored private let enumerate: @MainActor (String) -> [DocumentSpeechVoiceChoice]
    @ObservationIgnored private var voicesChanged: NSObjectProtocol?

    init(enumerate: @escaping @MainActor (String) -> [DocumentSpeechVoiceChoice] = {
        AVPersonalDocumentSpeechSynthesizer.voiceChoices(languagePrefix: $0)
    }) {
        self.enumerate = enumerate
        // A voice downloaded or removed in System Settings: the lists are asked again.
        voicesChanged = NotificationCenter.default.addObserver(
            forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.forget() }
        }
    }

    /// The voices, asked from the system at the first call for this language.
    @discardableResult
    public func voices(languagePrefix: String) -> [DocumentSpeechVoiceChoice] {
        let key = languagePrefix.lowercased()
        if let known = lists[key] { return known }
        let list = enumerate(key)
        lists[key] = list
        Task { @MainActor in self.revision += 1 }
        return list
    }

    /// The voices if some caller already asked for them, else nil: never asks the system.
    public func knownVoices(languagePrefix: String) -> [DocumentSpeechVoiceChoice]? {
        _ = revision
        return lists[languagePrefix.lowercased()]
    }

    func forget() {
        lists = [:]
        revision += 1
    }
}

/// Shared TTS voice picker used identically across macOS Studio (Settings, Menu bar,
/// Document Reader) and iOS Settings. Shows the local neural engine (TeraTTSv2) plus
/// all installed Apple system voices.
public struct TTSVoicePicker: View {
    public let title: String
    @Binding public var selection: String
    public var defaultChoice: TTSVoiceChoice
    public var includeAuto: Bool
    public var languagePrefix: String
    public var hideLabel: Bool
    /// A picker that is built long before anyone opens it (the menu bar, built at launch)
    /// lists the Apple voices only once `SystemVoiceCatalog` has them; its host asks for
    /// them when the menu opens. Until then the system section holds «Системный (лучший)»
    /// and the selected voice.
    public var defersSystemVoices: Bool

    public init(
        _ title: String = "Голос",
        selection: Binding<String>,
        defaultChoice: TTSVoiceChoice = .auto,
        includeAuto: Bool = false,
        languagePrefix: String = "ru",
        hideLabel: Bool = false,
        defersSystemVoices: Bool = false
    ) {
        self.title = title
        self._selection = selection
        self.defaultChoice = defaultChoice
        self.includeAuto = includeAuto
        self.languagePrefix = languagePrefix
        self.hideLabel = hideLabel
        self.defersSystemVoices = defersSystemVoices
    }

    private var canonicalSelection: Binding<String> {
        Binding(
            get: { TTSVoiceChoice.parse(selection, default: defaultChoice).rawID },
            set: { selection = TTSVoiceChoice.parse($0, default: defaultChoice).rawID }
        )
    }

    private var currentChoice: TTSVoiceChoice {
        TTSVoiceChoice.parse(selection, default: defaultChoice)
    }

    private var selectedSystemVoiceID: String? {
        if case .system(let identifier) = currentChoice { return identifier }
        return nil
    }

    /// Nil: not asked from the system yet (a deferring picker).
    private var systemVoices: [DocumentSpeechVoiceChoice]? {
        defersSystemVoices
            ? SystemVoiceCatalog.shared.knownVoices(languagePrefix: languagePrefix)
            : SystemVoiceCatalog.shared.voices(languagePrefix: languagePrefix)
    }

    private var showTeraSection: Bool {
        if case .tera = currentChoice { return true }
        return TeraSpeech.isInstalled || TeraSpeech.canPrepare
    }

    public var body: some View {
        let picker = Picker(title, selection: canonicalSelection) {
            if includeAuto {
                Text(TTSVoiceChoice.displayName(for: .auto)).tag(TTSVoiceChoice.autoID)
                Divider()
            }

            if showTeraSection {
                Section("TeraTTSv2 (нейросеть)") {
                    ForEach(TeraSpeech.Voice.allCases, id: \.self) { voice in
                        let choice = TTSVoiceChoice.tera(voice)
                        Text(TTSVoiceChoice.displayName(for: choice)).tag(choice.rawID)
                    }
                }
            }

            Section("Системные голоса") {
                Text(TTSVoiceChoice.displayName(for: .system(identifier: nil)))
                    .tag(TTSVoiceChoice.systemAutoID)
                if let systemVoices {
                    ForEach(systemVoices) { voice in
                        Text(TTSVoiceChoice.systemVoiceLabel(voice))
                            .tag(TTSVoiceChoice.systemPrefix + voice.id)
                    }
                } else if let selected = selectedSystemVoiceID {
                    // The selection keeps its row; its name comes with the list.
                    Text("Системный голос").tag(TTSVoiceChoice.systemPrefix + selected)
                }
            }
        }

        if hideLabel {
            picker.labelsHidden()
        } else {
            picker
        }
    }
}
