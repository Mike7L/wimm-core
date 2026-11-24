import AVFoundation
import SwiftUI
import WimmInfrastructure

/// Unified representation of any on-device TTS voice choice across Studio and iOS:
/// TeraTTSv2 Core ML (`ru_f2`, `ru_f1`, `ru_m1`, `ru_m5`), Supertonic-3 Core ML
/// (`F1`…`F5`, `M1`…`M5`), Apple system voices, or automatic best local voice.
///
/// Parses all legacy stored preference values (`"F4"`, `"M5"`, `"tera:ru_f2"`,
/// `"wimm.neural.teratts2.ru_f2"`, `"wimm.neural.supertonic3.F4"`, `"system:auto"`,
/// raw `AVSpeechSynthesisVoice.identifier`, `""`) without migrating UserDefaults.
public enum TTSVoiceChoice: Equatable, Hashable, Sendable {
    case auto
    case tera(TeraSpeech.Voice)
    case supertonic(String)
    case system(identifier: String?)

    public static let supertonicFemaleVoices = ["F1", "F2", "F3", "F4", "F5"]
    public static let supertonicMaleVoices = ["M1", "M2", "M3", "M4", "M5"]
    public static let supertonicVoices = supertonicFemaleVoices + supertonicMaleVoices

    public static let autoID = ""
    public static let teraPrefix = "tera:"
    public static let supertonicPrefix = "supertonic:"
    public static let systemAutoID = "system:auto"
    public static let systemPrefix = "system:"

    public static let legacyTeraPrefix = "wimm.neural.teratts2."
    public static let legacySupertonicPrefix = "wimm.neural.supertonic3."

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

        if trimmed.hasPrefix(supertonicPrefix) {
            let name = String(trimmed.dropFirst(supertonicPrefix.count)).uppercased()
            if supertonicVoices.contains(name) { return .supertonic(name) }
            return fallback
        }
        if trimmed.hasPrefix(legacySupertonicPrefix) {
            let name = String(trimmed.dropFirst(legacySupertonicPrefix.count)).uppercased()
            if supertonicVoices.contains(name) { return .supertonic(name) }
            return fallback
        }
        let upper = trimmed.uppercased()
        if supertonicVoices.contains(upper) {
            return .supertonic(upper)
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
        case .supertonic(let name):
            return Self.supertonicPrefix + name
        case .system(let identifier):
            return identifier.map { Self.systemPrefix + $0 } ?? Self.systemAutoID
        }
    }

    public var isCustomNeural: Bool {
        switch self {
        case .tera, .supertonic: return true
        case .auto, .system: return false
        }
    }

    public static func displayName(for choice: TTSVoiceChoice) -> String {
        switch choice {
        case .auto:
            return "Авто (лучший локальный)"
        case .tera(let voice):
            return TeraSpeech.isInstalled ? voice.displayName : "\(voice.displayName) · загрузится"
        case .supertonic(let name):
            if supertonicFemaleVoices.contains(name) { return "Supertonic \(name) · женский" }
            if supertonicMaleVoices.contains(name) { return "Supertonic \(name) · мужской" }
            return "Supertonic \(name)"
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
            if isRussian && (TeraSpeech.canPrepare || NeuralSpeech.isSupportedOnCurrentOS) {
                return false
            }
            return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
        case .tera:
            if isRussian && TeraSpeech.canPrepare { return false }
            return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
        case .supertonic:
            if isRussian && NeuralSpeech.isSupportedOnCurrentOS { return false }
            return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
        case .system(let id):
            guard let id else {
                return !systemChoices.isEmpty && systemChoices.allSatisfy(\.isCompact)
            }
            return systemChoices.first { $0.id == id }?.isCompact ?? true
        }
    }
}

/// Shared TTS voice picker used identically across macOS Studio (Settings, Menu bar,
/// Document Reader) and iOS Settings. Shows all local neural engines (TeraTTSv2 and
/// Supertonic-3) plus all installed Apple system voices.
public struct TTSVoicePicker: View {
    public let title: String
    @Binding public var selection: String
    public var defaultChoice: TTSVoiceChoice
    public var includeAuto: Bool
    public var languagePrefix: String
    public var hideLabel: Bool

    public init(
        _ title: String = "Голос",
        selection: Binding<String>,
        defaultChoice: TTSVoiceChoice = .auto,
        includeAuto: Bool = false,
        languagePrefix: String = "ru",
        hideLabel: Bool = false
    ) {
        self.title = title
        self._selection = selection
        self.defaultChoice = defaultChoice
        self.includeAuto = includeAuto
        self.languagePrefix = languagePrefix
        self.hideLabel = hideLabel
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

    private var systemVoices: [DocumentSpeechVoiceChoice] {
        AVPersonalDocumentSpeechSynthesizer.voiceChoices(languagePrefix: languagePrefix)
    }

    private var showTeraSection: Bool {
        if case .tera = currentChoice { return true }
        return TeraSpeech.isInstalled || TeraSpeech.canPrepare
    }

    private var showSupertonicSection: Bool {
        if case .supertonic = currentChoice { return true }
        return NeuralSpeech.isSupportedOnCurrentOS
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

            if showSupertonicSection {
                Section("Supertonic-3 (нейросеть)") {
                    ForEach(TTSVoiceChoice.supertonicVoices, id: \.self) { name in
                        let choice = TTSVoiceChoice.supertonic(name)
                        Text(TTSVoiceChoice.displayName(for: choice)).tag(choice.rawID)
                    }
                }
            }

            Section("Системные голоса") {
                Text(TTSVoiceChoice.displayName(for: .system(identifier: nil)))
                    .tag(TTSVoiceChoice.systemAutoID)
                ForEach(systemVoices) { voice in
                    Text(TTSVoiceChoice.systemVoiceLabel(voice))
                        .tag(TTSVoiceChoice.systemPrefix + voice.id)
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
