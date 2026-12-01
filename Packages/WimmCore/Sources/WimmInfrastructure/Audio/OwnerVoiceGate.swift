import Foundation

/// Readiness of local on-device owner voice verification (`VoiceProfile/owner.json` + WeSpeaker CoreML).
public enum OwnerVoiceAvailability: Equatable, Sendable {
    case ready
    case missingProfile
    case missingModels
    case weightsMismatch
    case unsupported

    public var isReady: Bool { self == .ready }

    public var shortReason: String {
        switch self {
        case .ready: "готово"
        case .missingProfile: "нет профиля владельца"
        case .missingModels: "нет моделей WeSpeaker"
        case .weightsMismatch: "профиль не совпадает с моделью"
        case .unsupported: "недоступно в этой сборке"
        }
    }

    public var unavailableMessage: String? {
        switch self {
        case .ready: nil
        case .missingProfile:
            "Режим «только мой голос» недоступен: нет профиля владельца (VoiceProfile/owner.json)."
        case .missingModels:
            "Режим «только мой голос» недоступен: локальные модели проверки голоса (WeSpeaker) не найдены."
        case .weightsMismatch:
            "Режим «только мой голос» недоступен: установленные модели проверки голоса не совпадают с VoiceProfile/owner.json."
        case .unsupported:
            "Режим «только мой голос» недоступен в этой сборке."
        }
    }
}

/// One live comparison of a voiced audio window against the local owner voice profile.
public struct OwnerVoiceCheckResult: Sendable, Equatable {
    public let isOwner: Bool
    public let score: Double
    public let threshold: Double
    public let profileID: String

    public init(isOwner: Bool, score: Double, threshold: Double, profileID: String = "") {
        self.isOwner = isOwner
        self.score = score
        self.threshold = threshold
        self.profileID = profileID
    }
}

/// Evaluates 16 kHz mono speech windows against the owner's local voice profile.
public protocol OwnerVoiceScoring: Sendable {
    func prepare() async throws -> OwnerVoiceAvailability
    func score(samples16k: [Float]) async throws -> OwnerVoiceCheckResult?
}

/// Production on-device scorer backed by `OwnerVoiceVerifier` (WeSpeaker CoreML + `VoiceProfile/owner.json`).
public struct LiveOwnerVoiceScorer: OwnerVoiceScoring {
    public init() {}

    public func prepare() async throws -> OwnerVoiceAvailability {
        try await OwnerVoiceVerifier.prepareLive()
    }

    public func score(samples16k: [Float]) async throws -> OwnerVoiceCheckResult? {
        try await OwnerVoiceVerifier.scoreLive(samples16k: samples16k)
    }
}

/// Live state of the owner-only capture gate shown by the HUD.
public enum OwnerVoiceStatus: Equatable, Sendable {
    /// Owner-only mode is disabled or capture is idle.
    case off
    /// Microphone is open in standby; nothing is written to `Recordings/` until the owner speaks.
    case waitingForOwner
    /// Speech was heard but did not match the owner profile; still nothing written to `Recordings/`.
    case ignoringOtherVoice
    /// Owner's voice matched; recording into an ordinary library note.
    case ownerConfirmed
}

/// Tuning and persistence for the live owner-only capture gate.
public struct OwnerVoiceGatePolicy: Sendable, Equatable {
    /// First check fires once this much active audio has accumulated in the utterance.
    public var minWindowSeconds: Double = 1.2
    /// Short utterance (e.g. «Алёна, да») is still checked when a pause ends it.
    public var shortUtteranceMinSeconds: Double = 0.75
    /// Sliding window cap so prior non-owner speech rolls off quickly when the owner starts talking.
    public var maxWindowSeconds: Double = 2.4
    /// How often to re-evaluate while speech continues without matching yet.
    public var recheckStrideSeconds: Double = 0.8
    /// Quiet pause that ends an utterance and flushes a pending short-phrase check.
    public var pauseResetSeconds: Double = 0.45
    /// Matches `SilenceSplitPolicy.quietRMS` (≈ −54 dBFS).
    public var quietRMS: Float = SilenceSplitPolicy().quietRMS
    /// Rolling pre-roll buffer kept in memory so the owner's first words are never clipped.
    public var preRollSeconds: Double = 4.5
    public var sampleRate: Double = 16_000

    public init() {}

    public static func storedEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.captureOwnerVoiceOnly)
    }

    public static func saveEnabled(_ on: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: DefaultsKey.captureOwnerVoiceOnly)
    }
}

/// Pure, synchronous state machine that selects voiced 16 kHz windows for live owner verification
/// while the capture gate is closed (before any library note is created).
///
/// - Silent rooms produce zero windows.
/// - When Silero VAD is active (`vadSpeech != nil`), non-speech noise (typing, fan) produces zero windows.
/// - Continuous speech is evaluated at `minWindowSeconds`, then re-evaluated over the sliding
///   `maxWindowSeconds` tail every `recheckStrideSeconds` so the owner can break in right after
///   another speaker without waiting for a long pause.
/// - Short utterances between `shortUtteranceMinSeconds` and `minWindowSeconds` are evaluated on pause.
public struct OwnerVoiceWindowTracker: Sendable {
    public let policy: OwnerVoiceGatePolicy
    public private(set) var generation: UInt64 = 0

    private var activeSamples: [Float] = []
    private var samplesSinceLastCheck = 0
    private var hasCheckedCurrentUtterance = false
    private var sawSpeechSignal = false
    private var quietFor = 0.0

    public init(policy: OwnerVoiceGatePolicy = OwnerVoiceGatePolicy()) {
        self.policy = policy
    }

    private var minWindowSamples: Int { max(1, Int((policy.minWindowSeconds * policy.sampleRate).rounded())) }
    private var shortUtteranceMinSamples: Int { max(1, Int((policy.shortUtteranceMinSeconds * policy.sampleRate).rounded())) }
    private var maxWindowSamples: Int { max(minWindowSamples, Int((policy.maxWindowSeconds * policy.sampleRate).rounded())) }
    private var recheckStrideSamples: Int { max(1, Int((policy.recheckStrideSeconds * policy.sampleRate).rounded())) }

    /// Resets accumulated audio and bumps `generation` so in-flight checks from an older turn are ignored.
    public mutating func reset() {
        generation &+= 1
        clearUtterance()
        quietFor = 0
    }

    /// Feeds one audio buffer's 16 kHz mono samples, RMS, duration, and optional VAD speech signal
    /// (`nil` when VAD is unavailable, falling back to `rms >= quietRMS`).
    /// Returns a 16 kHz window when the gate should run an owner-voice check now.
    public mutating func feed(
        samples16k: [Float],
        rms: Float,
        seconds: Double,
        vadSpeech: Bool?
    ) -> [Float]? {
        if rms >= policy.quietRMS {
            quietFor = 0
            if vadSpeech == true { sawSpeechSignal = true }
            if !samples16k.isEmpty {
                activeSamples.append(contentsOf: samples16k)
                samplesSinceLastCheck += samples16k.count
                if activeSamples.count > maxWindowSamples {
                    activeSamples.removeFirst(activeSamples.count - maxWindowSamples)
                }
            }
            let speechConfirmed = (vadSpeech == nil) || sawSpeechSignal
            guard speechConfirmed, activeSamples.count >= minWindowSamples else { return nil }
            if !hasCheckedCurrentUtterance {
                hasCheckedCurrentUtterance = true
                samplesSinceLastCheck = 0
                return activeSamples
            }
            if samplesSinceLastCheck >= recheckStrideSamples {
                samplesSinceLastCheck = 0
                return activeSamples
            }
            return nil
        }

        quietFor += max(0, seconds)
        guard quietFor >= policy.pauseResetSeconds else { return nil }

        let speechConfirmed = (vadSpeech == nil) || sawSpeechSignal
        var pendingWindow: [Float]?
        if speechConfirmed, samplesSinceLastCheck > 0, activeSamples.count >= shortUtteranceMinSamples {
            pendingWindow = activeSamples
        }
        clearUtterance()
        return pendingWindow
    }

    private mutating func clearUtterance() {
        activeSamples.removeAll(keepingCapacity: true)
        samplesSinceLastCheck = 0
        hasCheckedCurrentUtterance = false
        sawSpeechSignal = false
    }
}
