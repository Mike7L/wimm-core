@preconcurrency import AVFoundation
import Foundation
import Observation
import os
import WimmDomain
import WimmInfrastructure

/// A place in the document the owner pointed at while speaking. Speech from
/// this click to the next one (or to Stop) becomes a comment on it.
public struct VoiceAnchor: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable { case listening, transcribing, posted(String), empty, failed(String) }
    public let id = UUID()
    public let target: CommentTarget
    public let startSample: Int
    public var endSample: Int?
    public var state: State = .listening
}

protocol CaptureLiveTranscribing: Actor {
    func prepare() async throws
    func append(_ samples: [Float]) async
    func refresh() async throws -> String?
    func finish() async throws -> String
}

extension ParakeetLiveTranscriber: CaptureLiveTranscribing {}

public enum CaptureMicrophoneMode: String, Equatable, Sendable {
    case standard
    case voiceIsolation
    case wideSpectrum
    case unknown

    public var displayName: String {
        switch self {
        case .standard: "Стандартный"
        case .voiceIsolation: "Изоляция голоса"
        case .wideSpectrum: "Широкий спектр"
        case .unknown: "Неизвестно"
        }
    }

    #if os(macOS)
    init(_ mode: AVCaptureDevice.MicrophoneMode) {
        switch mode {
        case .standard: self = .standard
        case .voiceIsolation: self = .voiceIsolation
        case .wideSpectrum: self = .wideSpectrum
        @unknown default: self = .unknown
        }
    }
    #endif
}

/// One recording: microphone → AAC/ADTS in the library + live Parakeet text,
/// plus spoken comments cut at the document clicks made while it runs.
///
/// The note it writes is an ordinary library note: `RecordingIdentity`
/// sidecar before the audio file, and the live text stored the way the iPhone
/// recorder's is promoted (`transcript` == `localTranscript`), so a later
/// file run in Wimm archives it correctly as the realtime copy.
@MainActor @Observable
public final class CaptureSession {
    public convenience init() {
        let isTest = StoragePaths.isTestProcess
        self.init(
            deviceSourceFactory: { MicrophoneAudioSource(preferredDeviceUID: $0) },
            liveFactory: { ParakeetLiveTranscriber() },
            speechFactory: { SpeechDetector() },
            lidIsClosed: Self.systemLidIsClosed,
            preferences: isTest ? nil : .standard,
            observeHardwareChanges: !isTest
        )
    }

    convenience init(
        sourceFactory: @escaping () -> any LiveAudioSource,
        liveFactory: @escaping () -> any CaptureLiveTranscribing,
        speechFactory: @escaping () -> (any SpeechDetecting)? = { nil },
        ownerScorerFactory: @escaping () -> any OwnerVoiceScoring = { LiveOwnerVoiceScorer() },
        ownerAvailabilityProvider: @escaping () -> OwnerVoiceAvailability = { OwnerVoiceVerifier.availability() },
        ownerGatePolicy: OwnerVoiceGatePolicy = OwnerVoiceGatePolicy(),
        silencePolicy: SilenceSplitPolicy? = nil,
        wakeGatePolicy: OwnerVoiceGatePolicy = CaptureSession.defaultWakeGatePolicy,
        wakeReader: (@Sendable ([Float]) async throws -> String)? = nil
    ) {
        self.init(
            deviceSourceFactory: { _ in sourceFactory() },
            liveFactory: liveFactory,
            speechFactory: speechFactory,
            ownerScorerFactory: ownerScorerFactory,
            ownerAvailabilityProvider: ownerAvailabilityProvider,
            ownerGatePolicy: ownerGatePolicy,
            silencePolicy: silencePolicy,
            wakeGatePolicy: wakeGatePolicy,
            wakeReader: wakeReader,
            availableInputsProvider: { [] },
            systemDefaultUIDProvider: { nil },
            preferences: nil,
            observeHardwareChanges: false
        )
    }

    init(
        deviceSourceFactory: @escaping (String?) -> any LiveAudioSource,
        liveFactory: @escaping () -> any CaptureLiveTranscribing,
        speechFactory: @escaping () -> (any SpeechDetecting)? = { nil },
        ownerScorerFactory: @escaping () -> any OwnerVoiceScoring = { LiveOwnerVoiceScorer() },
        ownerAvailabilityProvider: @escaping () -> OwnerVoiceAvailability = { OwnerVoiceVerifier.availability() },
        ownerGatePolicy: OwnerVoiceGatePolicy = OwnerVoiceGatePolicy(),
        silencePolicy: SilenceSplitPolicy? = nil,
        wakeGatePolicy: OwnerVoiceGatePolicy = CaptureSession.defaultWakeGatePolicy,
        wakeReader: (@Sendable ([Float]) async throws -> String)? = nil,
        availableInputsProvider: @escaping () -> [AudioInputOption] = { RecordingInputDeviceInspector.availableInputDevices() },
        systemDefaultUIDProvider: @escaping () -> String? = { RecordingInputDeviceInspector.systemDefaultInputUID() },
        lidIsClosed: @escaping () -> Bool = { false },
        preferences: UserDefaults? = nil,
        observeHardwareChanges: Bool = false
    ) {
        self.deviceSourceFactory = deviceSourceFactory
        self.liveFactory = liveFactory
        self.speechFactory = speechFactory
        self.ownerScorerFactory = ownerScorerFactory
        self.ownerAvailabilityProvider = ownerAvailabilityProvider
        self.ownerGatePolicy = ownerGatePolicy
        self.silencePolicyOverride = silencePolicy
        self.wakeGatePolicy = wakeGatePolicy
        self.wakeReader = wakeReader
        self.availableInputsProvider = availableInputsProvider
        self.systemDefaultUIDProvider = systemDefaultUIDProvider
        self.lidIsClosed = lidIsClosed
        self.preferences = preferences
        self.inputPreference = preferences.map { AudioInputPreference.load(from: $0) } ?? .systemDefault
        self.recordsSystemAudio = preferences?.bool(forKey: Self.systemAudioDefaultsKey) ?? false
        self.ownerVoiceOnly = preferences.map { OwnerVoiceGatePolicy.storedEnabled($0) } ?? false
        refreshAvailableInputs()
        refreshMicrophoneModes()
        #if os(macOS)
        if observeHardwareChanges {
            deviceMonitor = AudioInputDeviceMonitor { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshAvailableInputs()
                }
            }
        }
        #endif
    }

    @ObservationIgnored private let speechFactory: () -> (any SpeechDetecting)?
    @ObservationIgnored private var speech: (any SpeechDetecting)?
    @ObservationIgnored private let ownerScorerFactory: () -> any OwnerVoiceScoring
    @ObservationIgnored private let ownerAvailabilityProvider: () -> OwnerVoiceAvailability
    @ObservationIgnored private let ownerGatePolicy: OwnerVoiceGatePolicy
    @ObservationIgnored private let silencePolicyOverride: SilenceSplitPolicy?
    @ObservationIgnored private var ownerScorer: (any OwnerVoiceScoring)?

    @ObservationIgnored private let deviceSourceFactory: (String?) -> any LiveAudioSource
    @ObservationIgnored private let liveFactory: () -> any CaptureLiveTranscribing
    @ObservationIgnored private let availableInputsProvider: () -> [AudioInputOption]
    @ObservationIgnored private let systemDefaultUIDProvider: () -> String?
    @ObservationIgnored private let lidIsClosed: () -> Bool
    @ObservationIgnored private let preferences: UserDefaults?
    #if os(macOS)
    @ObservationIgnored private var deviceMonitor: AudioInputDeviceMonitor?
    #endif
    @ObservationIgnored private var inputChanges: [InputChange] = []

    public enum Phase: Equatable { case idle, starting, recording, finishing }

    public private(set) var phase: Phase = .idle
    public private(set) var startedAt: Date?
    public private(set) var liveText = ""
    public private(set) var level: Float = 0
    /// The microphone hears speech, not just sound. Indicator only.
    public private(set) var isSpeech = false
    /// Quiet after speech that is about to send the note; nil while none is pending.
    public private(set) var pendingSend: PendingSend?
    /// Recording is on but the input delivers nothing (digital silence or a stopped source).
    public private(set) var inputTrouble = false
    /// Grows by one each time a note is sent and the next one starts.
    public private(set) var sendCount: UInt64 = 0
    public private(set) var availableInputDevices: [AudioInputOption] = []
    public private(set) var systemDefaultInputUID: String?
    public private(set) var inputPreference: AudioInputPreference
    public private(set) var activeInputDevice: RecordingInputDevice?
    public private(set) var activeInputOption: AudioInputOption?
    public private(set) var activeMicrophoneMode: CaptureMicrophoneMode = .standard
    public private(set) var preferredMicrophoneMode: CaptureMicrophoneMode = .standard
    public private(set) var isSwitchingInput = false
    /// The sound the Mac is playing is mixed into the note's audio (macOS only).
    public private(set) var recordsSystemAudio: Bool
    static let systemAudioDefaultsKey = "captureSystemAudio"
    /// When enabled, capture waits in memory until the owner's local voice profile matches;
    /// surrounding speakers are never saved to `Recordings/` and never trigger live ASR/Vik.
    public private(set) var ownerVoiceOnly: Bool
    public private(set) var ownerVoiceStatus: OwnerVoiceStatus = .off
    /// Only an actual speaker match, never a manual opening or a mode change.
    public private(set) var ownerMatchedFile: URL?
    /// True while recording in owner-only standby before the owner's voice opens a note.
    public var isWaitingForOwner: Bool {
        phase == .recording && recordingURL == nil &&
            (ownerVoiceStatus == .waitingForOwner || ownerVoiceStatus == .ignoringOtherVoice)
    }
    public var ownerVoiceAvailability: OwnerVoiceAvailability { ownerAvailabilityProvider() }

    /// Nothing is recording, but the microphone is open in memory and waits for the
    /// host's wake phrase (`setWakeStandby`). Nothing reaches `Recordings/` or live ASR.
    public private(set) var isAwaitingWake = false
    /// The current (or last) note was opened by the wake phrase, not by a capture
    /// command: it is one note, and closing it turns recording off again.
    public private(set) var openedByWake = false
    /// A wake-opened note is about to close by silence, Send or its time limit
    /// (not by Stop): the host's last moment to claim its final live text.
    @ObservationIgnored public var onWakeNoteClosing: (@MainActor () -> Void)?
    /// A wake-opened note nobody closes (a TV said the name) ends after this long.
    @ObservationIgnored var wakeNoteLimit: Duration = .seconds(120)
    /// After a failed standby start the next try waits this long.
    @ObservationIgnored var wakeRetryDelay: Duration = .seconds(30)
    /// Short phrases count: the name alone is under a second.
    public static var defaultWakeGatePolicy: OwnerVoiceGatePolicy {
        var policy = OwnerVoiceGatePolicy()
        policy.minWindowSeconds = 1.0
        policy.shortUtteranceMinSeconds = 0.4
        policy.maxWindowSeconds = 3.0
        return policy
    }

    public var displayedInputDevice: AudioInputOption? {
        if phase == .recording || phase == .finishing {
            if let activeInputOption { return activeInputOption }
            if let activeInputDevice {
                return AudioInputOption(uid: "", name: activeInputDevice.name, transport: activeInputDevice.transport)
            }
        }
        return AudioInputRouting.resolve(
            preference: inputPreference,
            available: availableInputDevices,
            systemDefaultUID: systemDefaultInputUID
        )
    }

    public var toggleInputTarget: AudioInputOption? {
        AudioInputRouting.toggleTarget(current: displayedInputDevice, available: availableInputDevices)
    }

    public var canToggleInputDevice: Bool {
        toggleInputTarget != nil && !isBusy && !isSwitchingInput
    }
    public struct PendingSend: Equatable, Sendable {
        public var quietSeconds: Double
        public var totalSeconds: Double
    }
    public private(set) var anchors: [VoiceAnchor] = []
    public private(set) var recordingURL: URL?
    /// Every explicit capture command invalidates an older automation's lease,
    /// even when that command cannot run in the current phase.
    public private(set) var actionRevision: UInt64 = 0
    public enum UserAction { case start, stop, send }
    @ObservationIgnored public var onUserAction: (@MainActor (UserAction) -> Void)?
    /// Actual microphone lifecycle, excluding note rollovers and failed starts.
    @ObservationIgnored public var onRecordingChanged: (@MainActor (Bool) -> Void)?
    /// A start began and the microphone is still opening: a cue played here
    /// finishes mostly before the first buffer reaches the note.
    @ObservationIgnored public var onRecordingStarting: (@MainActor () -> Void)?
    /// Returning true consumes this existing silence event (the host closes
    /// the note instead of rolling it over). No second silence detector.
    @ObservationIgnored public var onSilenceDetected: (@MainActor (UInt64) -> Bool)?
    @ObservationIgnored public var onSendRequested: (@MainActor () -> Bool)?
    @ObservationIgnored public var onLiveFinalized: (@MainActor (URL, UInt64, Result<String, Error>) -> Void)?
    public var errorMessage: String?

    /// Called after a spoken comment was appended to a threads file.
    @ObservationIgnored public var onCommentPosted: (@MainActor (URL) -> Void)?
    /// Called after a recording became a note.
    @ObservationIgnored public var onNoteSaved: (@MainActor (URL) -> Void)?
    /// Called for every finished recording: the app owes it an on-device file
    /// run (the "local" text), whether or not live text came.
    @ObservationIgnored public var onTranscriptMissing: (@MainActor (URL) -> Void)?
    /// Called once a finished recording has its final live text (empty when nothing was heard).
    @ObservationIgnored public var onNoteTranscribed: (@MainActor (URL, String) -> Void)?

    @ObservationIgnored private var input: CaptureAudioInput?
    @ObservationIgnored private var gate: SilenceGate?
    @ObservationIgnored private var gateLoop: Task<Void, Never>?
    @ObservationIgnored private var ownerVoiceLoop: Task<Void, Never>?
    @ObservationIgnored private let wakeGatePolicy: OwnerVoiceGatePolicy
    @ObservationIgnored private let wakeReader: (@Sendable ([Float]) async throws -> String)?
    @ObservationIgnored private var wakeMatcher: (@MainActor (String) -> Bool)?
    @ObservationIgnored private var wake: WakeStandby?
    @ObservationIgnored private var wakeOpening: Task<Void, Never>?
    @ObservationIgnored private var wakeLoop: Task<Void, Never>?
    @ObservationIgnored private var wakeLimit: Task<Void, Never>?
    @ObservationIgnored private var wakeGeneration: UInt64 = 0
    @ObservationIgnored private var wakeRetryAfter: ContinuousClock.Instant?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var live: (any CaptureLiveTranscribing)?
    @ObservationIgnored private var store = SampleStore()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var levelLoop: Task<Void, Never>?
    @ObservationIgnored private let reader = ParakeetTranscriptionAdapter()
    @ObservationIgnored private let levelMeter = LevelMeter()
    @ObservationIgnored private let systemMixer = SystemAudioMixer()
    #if os(macOS)
    @ObservationIgnored private var systemAudio: SystemAudioCapture?
    #endif

    public var isRecording: Bool { phase == .recording }
    /// Quiet in the current note since its last speech (nil before any speech).
    public var quietAfterSpeech: (seconds: Double, revision: UInt64)? { gate?.quietAfterSpeech() }
    public var isBusy: Bool { phase == .starting || phase == .finishing }

    @ObservationIgnored private var queuedStart: UInt64?
    @ObservationIgnored private var exitingForUpdate = false

    /// Reserve the idle session synchronously, including the gap between a hotkey and its task.
    public func prepareForUpdate() -> Bool {
        guard !exitingForUpdate, phase == .idle, !isSending, queuedStart != actionRevision else { return false }
        exitingForUpdate = true
        return true
    }

    public func toggle() {
        guard !exitingForUpdate else { return }
        guard phase == .idle || phase == .recording else { return }
        let commanded = ContinuousClock.now
        let starting = phase == .idle
        actionRevision &+= 1
        if starting { queuedStart = actionRevision }
        onUserAction?(starting ? .start : .stop)
        let revision = actionRevision
        // Revoke automation at the click, before the scheduled task can race
        // with an already queued automatic resume.
        Task {
            guard actionRevision == revision else { return }
            queuedStart = nil
            if starting { await startRecording(commandedAt: commanded) }
            else { await stopRecording() }
        }
    }

    public func start() async {
        let commanded = ContinuousClock.now
        actionRevision &+= 1
        onUserAction?(.start)
        await startRecording(commandedAt: commanded)
    }

    /// A commanded start of one note that ends like a wake-opened one (`openedByWake`):
    /// silence, Send or the time limit close it and recording is off again. For a
    /// question asked by an outside trigger while nothing was recording.
    public func startSingleNote() async {
        let commanded = ContinuousClock.now
        actionRevision &+= 1
        onUserAction?(.start)
        await startRecording(commandedAt: commanded)
        guard phase == .recording, let url = recordingURL else { return }
        openedByWake = true
        startWakeLimit(url)
    }

    public func start(ifUnchangedSince revision: UInt64) async {
        guard actionRevision == revision, phase == .idle else { return }
        let commanded = ContinuousClock.now
        actionRevision &+= 1
        await startRecording(commandedAt: commanded)
    }

    /// The last successful start, as written to the event log (`CaptureStartTiming.logLine`).
    @ObservationIgnored private(set) var lastStartTiming: CaptureStartTiming?

    /// The library whose folders this process has already made: a start makes them once,
    /// not at every key press. A failed start forgets it, so the next one looks again.
    private static var ensuredLibrary: String?

    private static func ensureLibraryDirectories() throws {
        let recordings = FileStore.recordingsDirectory().path
        guard ensuredLibrary != recordings else { return }
        try FileStore.ensureDirectoryExists()
        ensuredLibrary = recordings
    }

    /// `commandedAt`: when the capture command reached this session; the start's timing line counts from it.
    private func startRecording(commandedAt: ContinuousClock.Instant) async {
        guard !exitingForUpdate, phase == .idle else { return }
        let revision = actionRevision
        let waitForOwner = ownerVoiceOnly
        if waitForOwner {
            let availability = ownerAvailabilityProvider()
            guard availability.isReady else {
                errorMessage = availability.unavailableMessage
                return
            }
        }
        phase = .starting
        openedByWake = false
        onRecordingStarting?()
        errorMessage = nil
        liveText = ""
        anchors = []
        store = SampleStore()
        var pendingURL: URL?
        var persisting: Task<ContinuousClock.Instant, Never>?
        var startsBeforeVoiceModel = false
        var timing = CaptureStartTiming()
        do {
            // A commanded recording starts clean: the standby's microphone and pre-roll are dropped.
            await closeWake()
            guard actionRevision == revision else { throw CaptureSessionError.superseded }
            try Self.ensureLibraryDirectories()
            if waitForOwner {
                let scorer = ownerScorerFactory()
                // The voice model shares the local-inference queue with Parakeet's launch
                // warm-up (35–140 s, 2026-12-01). A pressed button never waits for it: the
                // note starts at once and the voice check applies from the next note.
                if let prepared = try await Self.prepare(scorer, within: ownerPrepareWait) {
                    guard prepared.isReady else {
                        throw CaptureSessionError.ownerVoiceUnavailable(prepared)
                    }
                } else {
                    startsBeforeVoiceModel = true
                    log("[Capture] owner voice model still loading: the commanded note starts without waiting")
                }
                guard actionRevision == revision else {
                    throw CaptureSessionError.superseded
                }
                ownerScorer = scorer
            } else {
                let identity = RecordingIdentity()
                let url = FileStore.newRecordingURL(identity: identity, extension: AudioFileSink.fileExtension)
                pendingURL = url
                // Written beside the microphone start, not before it: a wait for the sidecar
                // lock never holds the microphone back. It is on disk before the audio file
                // is made (awaited below), and a failed start waits for it before removing it.
                persisting = Task.detached(priority: .userInitiated) {
                    identity.persist(for: url)
                    return ContinuousClock.now
                }
            }
            let first = makeSource()
            timing.micRequestMs = Self.milliseconds(ContinuousClock.now - commandedAt)
            try await first.source.requestAccess()
            guard actionRevision == revision else {
                throw CaptureSessionError.superseded
            }
            speech = speechFactory()
            let splitPolicy = silencePolicyOverride ?? SilenceSplitPolicy.stored()
            let gate = SilenceGate(
                policy: splitPolicy,
                store: store,
                speech: speech,
                ownerGatePolicy: ownerGatePolicy
            )
            // Armed BEFORE the microphone opens, so even the first buffer is kept in memory:
            // until the owner speaks, or, for a commanded note, until its file is attached
            // below. The note starts when the engine starts, not when the file is ready.
            gate.startWaitingForOwner()
            self.gate = gate
            let (opened, format) = try await startAudioRetrying(first, revision: revision)
            timing.engineMs = Self.milliseconds(ContinuousClock.now - commandedAt)
            input = opened
            self.format = format
            inputChanges = []
            if waitForOwner {
                recordingURL = nil
                startedAt = nil
                ownerVoiceStatus = .waitingForOwner
                phase = .recording
                updateActiveInputFromSource()
                refreshMicrophoneModes()
                startLevel()
                startGateLoop(gate)
                ensureOwnerVoiceLoop(gate)
                startSystemAudio()
                if startsBeforeVoiceModel, activateOwnerRecording(reason: "commandWhileVoiceModelLoads") {
                    timing.fileMs = Self.milliseconds(ContinuousClock.now - commandedAt)
                }
            } else if let url = pendingURL {
                // The sidecar before the audio file: no other code may give the note another id.
                if let persisting {
                    timing.sidecarMs = Self.milliseconds(await persisting.value - commandedAt)
                }
                guard actionRevision == revision else { throw CaptureSessionError.superseded }
                let preRollSeconds = gate.activateFromPreRoll(
                    with: try AudioFileSink(url: url, format: format), countsAsSpeech: false)
                timing.fileMs = Self.milliseconds(ContinuousClock.now - commandedAt)
                timing.preRollMs = Int((preRollSeconds * 1000).rounded())
                recordingURL = url
                startedAt = Date().addingTimeInterval(-preRollSeconds)
                ownerVoiceStatus = .off
                phase = .recording
                updateActiveInputFromSource()
                stampInputDevice()
                stampLocation()
                refreshMicrophoneModes()
                startLive(origin: .command, since: commandedAt)
                startLevel()
                startGateLoop(gate)
                startSystemAudio()
            }
            onRecordingChanged?(true)
            // Written after the fact and off the main actor: measuring adds nothing to the start.
            timing.transport = activeInputDevice?.transport ?? "unknown"
            lastStartTiming = timing
            let line = timing.logLine
            Task.detached(priority: .utility) { log(line) }
        } catch {
            input?.close()
            input = nil
            activeInputDevice = nil
            activeInputOption = nil
            inputChanges = []
            gate?.finish()
            gate = nil
            gateLoop?.cancel()
            gateLoop = nil
            ownerVoiceLoop?.cancel()
            ownerVoiceLoop = nil
            ownerScorer = nil
            ownerVoiceStatus = .off
            speech = nil
            Self.ensuredLibrary = nil
            // No audio was opened: drop the identity sidecar so no empty note remains.
            // Its write may still be under way, and removing it first would leave it behind.
            _ = await persisting?.value
            if let pendingURL, recordingURL != pendingURL,
               !FileManager.default.fileExists(atPath: pendingURL.path) {
                try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: pendingURL))
            }
            phase = .idle
            refreshMicrophoneModes()
            if case CaptureSessionError.superseded? = error as? CaptureSessionError { return }
            if case CaptureSessionError.ownerVoiceUnavailable(let availability)? = error as? CaptureSessionError {
                errorMessage = availability.unavailableMessage
                return
            }
            errorMessage = Self.microphoneMessage(for: error, device: inputDeviceName)
        }
    }

    /// How long a commanded start waits for the owner voice model before it starts the note anyway.
    @ObservationIgnored var ownerPrepareWait: Duration = .milliseconds(500)

    /// The scorer's `prepare()` result, or nil when it is not done within `limit`;
    /// the preparation then goes on in the background and the caller does not wait for it.
    nonisolated static func prepare(_ scorer: any OwnerVoiceScoring,
                                    within limit: Duration) async throws -> OwnerVoiceAvailability? {
        let once = ResumeOnce<OwnerVoiceAvailability?>()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            Task.detached(priority: .userInitiated) {
                do { once.resume(.success(try await scorer.prepare())) }
                catch { once.resume(.failure(error)) }
            }
            Task.detached {
                try? await Task.sleep(for: limit)
                once.resume(.success(nil))
            }
        }
    }

    /// A Bluetooth headset switching profile rejects the input format for a
    /// moment ('!dat', or a sample-rate mismatch), so a failed microphone start
    /// is retried this long before it is reported.
    @ObservationIgnored var microphoneRetryWindow: Duration = .seconds(3)
    static let microphoneRetryInterval: Duration = .milliseconds(250)
    /// One microphone start may take this long; a longer one is stuck in
    /// CoreAudio and is given up (it is stopped when it returns).
    @ObservationIgnored var microphoneStartTimeout: Duration = .seconds(5)

    /// Starts `first`, or a fresh source after each failure, until one runs or
    /// the retry window ends. Stops early when another capture command came in.
    /// The caller owns the returned input.
    private func startAudioRetrying(_ first: CaptureAudioInput, revision: UInt64) async throws -> (CaptureAudioInput, AVAudioFormat) {
        let clock = ContinuousClock()
        let deadline = clock.now + microphoneRetryWindow
        var candidate = first
        var attempt = 1
        while true {
            do {
                let format = try await startAudio(candidate)
                guard actionRevision == revision else {
                    candidate.close()
                    throw CaptureSessionError.superseded
                }
                if attempt > 1 { log("[Capture] \(candidate.microphone?.inputDevice?.name ?? inputDeviceName ?? "input") started on attempt \(attempt)") }
                return (candidate, format)
            } catch CaptureSessionError.superseded {
                throw CaptureSessionError.superseded
            } catch {
                candidate.close()
                log("[Capture] \(displayedInputDevice?.name ?? "unknown input") failed to start (attempt \(attempt)): \(Self.describe(error))")
                guard clock.now < deadline else { throw error }
                try? await Task.sleep(for: Self.microphoneRetryInterval)
                guard actionRevision == revision else { throw CaptureSessionError.superseded }
                candidate = makeSource()
                attempt += 1
            }
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)\(fourCC(ns.code).map { " '\($0)'" } ?? ""): \(ns.localizedDescription)"
    }

    static func fourCC(_ code: Int) -> String? {
        guard code > 0x2020_2020, code <= 0x7E7E_7E7E else { return nil }
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The input refused its format ('!dat' from CoreAudio, or our own
    /// sample-rate check): what a Bluetooth profile switch looks like.
    static func isFormatRefusal(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.code == 0x2164_6174 || (ns.domain == "MicrophoneAudioSource" && ns.code == 2003)
    }

    static func microphoneMessage(for error: Error, device: String?) -> String {
        let name = device.map { "«\($0)»" } ?? ""
        if error is CaptureAudioInput.Failure {
            return "Микрофон \(name) не отвечает — система звука занята (наушники, вероятно, переключают режим). Попробуйте ещё раз или выберите другой вход."
                .replacingOccurrences(of: "  ", with: " ")
        }
        guard isFormatRefusal(error) else { return error.localizedDescription }
        return "Микрофон \(name) не принял формат записи — наушники, вероятно, переключали режим. Нажмите запись ещё раз или выберите другой вход."
            .replacingOccurrences(of: "  ", with: " ")
    }

    private func clearSignals() {
        speech = nil
        isSpeech = false
        pendingSend = nil
        inputTrouble = false
        ownerVoiceStatus = .off
    }

    private func refreshSignals() {
        let speaking = speech?.isSpeech ?? false
        if isSpeech != speaking { isSpeech = speaking }
        let pending = gate?.pendingSend().map { PendingSend(quietSeconds: $0.quiet, totalSeconds: $0.total) }
        if pendingSend != pending { pendingSend = pending }
        if inputTrouble, levelMeter.hasSignal { inputTrouble = false }
        if ownerVoiceStatus == .ignoringOtherVoice, (gate?.quietSecondsWhileWaiting ?? 0) >= 2.0 {
            ownerVoiceStatus = .waitingForOwner
        }
    }

    public func stop() async {
        actionRevision &+= 1
        onUserAction?(.stop)
        await stopRecording()
    }

    @discardableResult
    public func stop(ifUnchangedSince revision: UInt64, recordingURL url: URL,
                     silenceRevision: UInt64? = nil) async -> Bool {
        guard actionRevision == revision, recordingURL == url, phase == .recording, !isSending else { return false }
        if let silenceRevision, gate?.isCurrentSilence(silenceRevision) != true { return false }
        await stopRecording()
        return true
    }

    private func stopRecording() async {
        guard phase == .recording else { return }
        let revision = actionRevision
        phase = .finishing
        wakeLimit?.cancel()
        wakeLimit = nil
        input?.close()
        input = nil
        stopSystemAudio()
        activeInputDevice = nil
        activeInputOption = nil
        inputChanges = []
        // A silence send may already be on the main actor. Let it swap files, then close whatever note is current.
        ownerVoiceLoop?.cancel()
        gate?.endEvents()
        await gateLoop?.value
        gateLoop = nil
        await ownerVoiceLoop?.value
        ownerVoiceLoop = nil
        ownerScorer = nil
        let finishedSink = gate?.finish()
        gate = nil
        format = nil
        await Self.finishSink(finishedSink)
        onRecordingChanged?(false)
        let oldLoop = loop
        oldLoop?.cancel()
        loop = nil
        levelLoop?.cancel()
        levelLoop = nil
        clearSignals()
        guard let url = recordingURL else {
            level = 0
            startedAt = nil
            phase = .idle
            refreshMicrophoneModes()
            return
        }
        closeOpenAnchor()
        let oldLive = live
        live = nil
        let tail = store.takeForLive()
        finalizeNoteInBackground(url: url, live: oldLive, loop: oldLoop,
                                 tail: tail, fallbackText: liveText, revision: revision)
        // Only closing the audio file belongs to the capture lifecycle. ASR
        // keeps its own snapshot and cannot hold the microphone busy.
        level = 0
        startedAt = nil
        phase = .idle
        refreshMicrophoneModes()
        onNoteSaved?(url)
    }

    /// Close the audio synchronously. The next launch can transcribe the full file.
    public func finishForTermination() {
        actionRevision &+= 1
        onUserAction?(.stop)
        wakeMatcher = nil
        closeWakeNow()
        guard phase == .recording else { return }
        phase = .finishing
        closeAudio()
        stopSystemAudio()
        activeInputDevice = nil
        activeInputOption = nil
        inputChanges = []
        onRecordingChanged?(false)
        loop?.cancel()
        levelLoop?.cancel()
    }

    /// Never blocks the main actor: the engine starts on the input's own queue.
    private func startAudio(_ input: CaptureAudioInput) async throws -> AVAudioFormat {
        guard let gate else { throw CaptureSessionError.missingGate }
        return try await openAudio(input, gate: gate)
    }

    private func openAudio(_ input: CaptureAudioInput, gate: SilenceGate) async throws -> AVAudioFormat {
        let meter = levelMeter
        let mixer = systemMixer
        return try await input.open(timeout: microphoneStartTimeout) { buffer in
            // The meter stays on the microphone alone: it decides whether the input is dead.
            meter.update(buffer)
            mixer.mix(into: buffer)
            gate.process(buffer)
        }
    }

    private func closeAudio() {
        input?.close()
        input = nil
        gate?.finish()?.finish()
        gate = nil
        gateLoop?.cancel()
        gateLoop = nil
        ownerVoiceLoop?.cancel()
        ownerVoiceLoop = nil
        ownerScorer = nil
        format = nil
    }

    /// True while `send()` is handing the microphone over to the next note.
    public private(set) var isSending = false

    /// Finishes the current note and keeps recording into a new one: the
    /// microphone never stops, only the file and the live text roll over.
    public func send() async {
        if onSendRequested?() == true { return }
        actionRevision &+= 1
        onUserAction?(.send)
        await sendRecording()
    }

    private func sendRecording() async {
        if openedByWake, phase == .recording, !isSending, recordingURL != nil {
            // Recording was off before the name: the note ends and it is off again.
            onWakeNoteClosing?()
            await stopRecording()
            return
        }
        guard phase == .recording, !isSending, let gate, let oldURL = recordingURL, let format else { return }
        isSending = true
        defer { isSending = false }
        closeOpenAnchor()

        if ownerVoiceOnly {
            let oldLoop = loop
            oldLoop?.cancel()
            loop = nil
            let tail = store.takeForLive()
            let oldLive = live
            live = nil
            let previousText = liveText
            liveText = ""

            let availability = ownerAvailabilityProvider()
            guard availability.isReady else {
                // Close the completed owner note cleanly, then stop rather than recording others.
                let finishedSink = gate.finish()
                sendCount &+= 1
                recordingURL = nil
                startedAt = nil
                ownerVoiceStatus = .off
                errorMessage = availability.unavailableMessage
                await Self.finishSink(finishedSink)
                finalizeNoteInBackground(url: oldURL, live: oldLive, loop: oldLoop,
                                         tail: tail, fallbackText: previousText, revision: actionRevision)
                onNoteSaved?(oldURL)
                await stopRecording()
                return
            }
            // Return to in-memory standby: no new file in Recordings/ until the owner speaks again.
            let finishedSink = gate.enterWaitingForOwner()
            sendCount &+= 1
            recordingURL = nil
            startedAt = nil
            inputChanges = []
            ownerVoiceStatus = .waitingForOwner
            ensureOwnerVoiceLoop(gate)
            await Self.finishSink(finishedSink)
            finalizeNoteInBackground(url: oldURL, live: oldLive, loop: oldLoop,
                                     tail: tail, fallbackText: previousText, revision: actionRevision)
            onNoteSaved?(oldURL)
            return
        }

        let identity = RecordingIdentity()
        let newURL = FileStore.newRecordingURL(identity: identity, extension: AudioFileSink.fileExtension)
        let newSink: AudioFileSink
        do {
            newSink = try await Task.detached(priority: .userInitiated) {
                identity.persist(for: newURL)
                return try AudioFileSink(url: newURL, format: format)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: newURL))
            errorMessage = error.localizedDescription
            return
        }
        guard phase == .recording, self.gate === gate else {
            await Self.finishSink(newSink)
            try? FileManager.default.removeItem(at: newURL)
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: newURL))
            return
        }
        // Swap first, then drain: speech after this point belongs to the new note.
        let finishedSink = gate.swap(to: newSink)
        sendCount &+= 1
        recordingURL = newURL
        inputChanges = []
        updateActiveInputFromSource()
        stampInputDevice()
        stampLocation()
        refreshMicrophoneModes()
        let oldLoop = loop
        oldLoop?.cancel()
        loop = nil
        let tail = store.takeForLive()
        let oldLive = live
        live = nil
        let previousText = liveText
        liveText = ""
        startedAt = Date()
        startLive(origin: .rollover)
        await Self.finishSink(finishedSink)
        finalizeNoteInBackground(url: oldURL, live: oldLive, loop: oldLoop,
                                 tail: tail, fallbackText: previousText, revision: actionRevision)
        onNoteSaved?(oldURL)
    }

    /// Quiet after speech sends the note the same way the Send button does.
    private func startGateLoop(_ gate: SilenceGate) {
        gateLoop = Task { [weak self] in
            for await revision in gate.events {
                guard let self else { return }
                guard gate.isCurrentSilence(revision) else { continue }
                if self.onSilenceDetected?(revision) != true { await self.sendRecording() }
            }
        }
    }

    /// Evaluates voiced windows from `SilenceGate` while waiting for the owner's voice.
    private func ensureOwnerVoiceLoop(_ gate: SilenceGate) {
        guard ownerVoiceLoop == nil else { return }
        if ownerScorer == nil { ownerScorer = ownerScorerFactory() }
        guard let scorer = ownerScorer else { return }
        ownerVoiceLoop = Task { [weak self] in
            _ = try? await scorer.prepare()
            for await request in gate.ownerChecks {
                guard !Task.isCancelled else { return }
                do {
                    guard let result = try await scorer.score(samples16k: request.samples16k) else {
                        continue
                    }
                    guard !Task.isCancelled, let self else { return }
                    guard self.phase == .recording, gate.isWaitingForOwner(generation: request.generation) else {
                        continue
                    }
                    if result.isOwner {
                        log(String(format: "[Capture] owner voice matched (score=%.2f >= %.2f)", result.score, result.threshold))
                        if self.activateOwnerRecording(reason: "ownerVoice") {
                            self.ownerMatchedFile = self.recordingURL
                        }
                    } else {
                        log(String(format: "[Capture] non-owner voice ignored (score=%.2f < %.2f)", result.score, result.threshold))
                        self.ownerVoiceStatus = .ignoringOtherVoice
                    }
                } catch is CancellationError {
                    return
                } catch {
                    log("[Capture] owner voice check failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Materializes a real library note from the pre-roll buffer once the owner is confirmed
    /// (or when owner-only mode is turned off / an explicit voice comment anchor is placed).
    @discardableResult
    private func activateOwnerRecording(reason: String, status: OwnerVoiceStatus = .ownerConfirmed) -> Bool {
        guard phase == .recording, recordingURL == nil, let gate, gate.isWaitingForOwner, let format else {
            return false
        }
        let identity = RecordingIdentity()
        let url = FileStore.newRecordingURL(identity: identity, extension: AudioFileSink.fileExtension)
        identity.persist(for: url)
        let sink: AudioFileSink
        do {
            sink = try AudioFileSink(url: url, format: format)
        } catch {
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: url))
            errorMessage = error.localizedDescription
            return false
        }
        let preRollSeconds = gate.activateFromPreRoll(with: sink)
        recordingURL = url
        startedAt = Date().addingTimeInterval(-preRollSeconds)
        inputChanges = []
        ownerVoiceStatus = status
        errorMessage = nil
        updateActiveInputFromSource()
        stampInputDevice()
        stampLocation()
        refreshMicrophoneModes()
        startLive(origin: .preroll)
        log(String(format: "[Capture] opened note %@ from pre-roll (reason=%@, preRoll=%.1fs)",
                   url.lastPathComponent, reason, preRollSeconds))
        return true
    }

    // MARK: - Wake standby

    private struct WakeStandby {
        let input: CaptureAudioInput
        let gate: SilenceGate
        let format: AVAudioFormat
        let store: SampleStore
        let speech: (any SpeechDetecting)?
        let route: String
    }

    /// What the standby microphone was opened for; a change means it listens to the wrong input.
    /// The standby listens through the Mac's built-in microphone only, whatever input
    /// recording uses: a headset held open all day would stay in its call profile.
    /// Nil (no built-in microphone) means no standby.
    private var wakeRoute: String? { availableInputDevices.first(where: \.isBuiltIn)?.uid }

    /// The host's wish, safe to repeat on a timer: with a matcher the microphone stays open
    /// in memory whenever nothing is recording, and a heard phrase the matcher accepts opens
    /// an ordinary note from the pre-roll. Nil closes the microphone. The audio heard in
    /// standby is read on this Mac only and is kept nowhere unless the phrase opens a note.
    public func setWakeStandby(_ matcher: (@MainActor (String) -> Bool)?) {
        wakeMatcher = matcher
        guard matcher != nil else { closeWakeNow(); return }
        guard phase == .idle, wake == nil, wakeOpening == nil, wakeRoute != nil else { return }
        if let wakeRetryAfter, ContinuousClock.now < wakeRetryAfter { return }
        let generation = wakeGeneration
        wakeOpening = Task { [weak self] in await self?.openWake(generation) }
    }

    private func openWake(_ generation: UInt64) async {
        guard let route = wakeRoute else {
            if wakeGeneration == generation { wakeOpening = nil }
            return
        }
        let candidate = CaptureAudioInput(deviceSourceFactory(route))
        let store = SampleStore()
        let speech = speechFactory()
        let gate = SilenceGate(policy: silencePolicyOverride ?? SilenceSplitPolicy.stored(), store: store,
                               speech: speech, ownerGatePolicy: wakeGatePolicy)
        gate.startWaitingForOwner()
        var opened: AVAudioFormat?
        var failure: Error?
        do {
            try await candidate.source.requestAccess()
            if wakeGeneration == generation { opened = try await openAudio(candidate, gate: gate) }
        } catch { failure = error }
        guard wakeGeneration == generation else {
            // Closed or superseded while the microphone was opening.
            candidate.close(); _ = gate.finish()
            return
        }
        wakeOpening = nil
        guard let opened, wakeMatcher != nil, phase == .idle else {
            candidate.close(); _ = gate.finish()
            if let failure {
                log("[Capture] wake standby did not start: \(Self.describe(failure))")
                wakeRetryAfter = ContinuousClock.now + wakeRetryDelay
            }
            return
        }
        wakeRetryAfter = nil
        let standby = WakeStandby(input: candidate, gate: gate, format: opened, store: store, speech: speech, route: route)
        wake = standby
        isAwaitingWake = true
        log("[Capture] wake standby on")
        startWakeLoop(standby)
    }

    /// Reads each voiced window on this Mac and asks the host's matcher. The text is not kept or logged.
    private func startWakeLoop(_ standby: WakeStandby) {
        let gate = standby.gate
        let reader = self.reader
        let read = wakeReader ?? { try await CaptureSession.read($0, with: reader) }
        wakeLoop = Task { [weak self] in
            var reportedFailure = false
            for await request in gate.ownerChecks {
                guard !Task.isCancelled else { return }
                let text: String
                do {
                    text = try await read(request.samples16k)
                } catch is CancellationError {
                    return
                } catch {
                    if !reportedFailure { log("[Capture] wake standby read failed: \(error.localizedDescription)") }
                    reportedFailure = true
                    continue
                }
                guard !Task.isCancelled, let self else { return }
                guard self.wake?.gate === gate, gate.isWaitingForOwner(generation: request.generation),
                      !text.isEmpty, self.wakeMatcher?(text) == true else { continue }
                self.openNoteFromWake()
                return
            }
        }
    }

    /// The wake phrase was heard: the standby microphone and its pre-roll become an
    /// ordinary note without reopening the input, so the question is whole.
    private func openNoteFromWake() {
        guard !exitingForUpdate, phase == .idle, let standby = wake, standby.gate.isWaitingForOwner else { return }
        let identity = RecordingIdentity()
        let url = FileStore.newRecordingURL(identity: identity, extension: AudioFileSink.fileExtension)
        let sink: AudioFileSink
        do {
            try Self.ensureLibraryDirectories()
            identity.persist(for: url)
            sink = try AudioFileSink(url: url, format: standby.format)
        } catch {
            Self.ensuredLibrary = nil
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: url))
            log("[Capture] wake note did not open: \(error.localizedDescription)")
            closeWakeNow()
            wakeRetryAfter = ContinuousClock.now + wakeRetryDelay
            return
        }
        wake = nil
        wakeLoop = nil
        isAwaitingWake = false
        // Not a user command, but a new recording: older automation loses its lease.
        actionRevision &+= 1
        onRecordingStarting?()
        errorMessage = nil
        liveText = ""
        anchors = []
        inputChanges = []
        store = standby.store
        speech = standby.speech
        gate = standby.gate
        input = standby.input
        format = standby.format
        let preRollSeconds = standby.gate.activateFromPreRoll(with: sink)
        recordingURL = url
        startedAt = Date().addingTimeInterval(-preRollSeconds)
        openedByWake = true
        ownerVoiceStatus = .off
        phase = .recording
        updateActiveInputFromSource()
        stampInputDevice()
        stampLocation()
        refreshMicrophoneModes()
        startLive(origin: .preroll)
        startLevel()
        startGateLoop(standby.gate)
        startSystemAudio()
        onRecordingChanged?(true)
        log(String(format: "[Capture] opened note %@ from wake standby (preRoll=%.1fs)", url.lastPathComponent, preRollSeconds))
        startWakeLimit(url)
    }

    private func startWakeLimit(_ url: URL) {
        let limit = wakeNoteLimit
        wakeLimit?.cancel()
        wakeLimit = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, self.openedByWake, self.recordingURL == url, self.phase == .recording else { return }
            log("[Capture] wake note reached its time limit")
            await self.sendRecording()
        }
    }

    /// Closes the standby microphone at once; an opening still under way discards itself.
    private func closeWakeNow() {
        wakeGeneration &+= 1
        wakeOpening = nil
        wakeLoop?.cancel()
        wakeLoop = nil
        if let wake {
            wake.input.close()
            _ = wake.gate.finish()
            self.wake = nil
            log("[Capture] wake standby off")
        }
        if isAwaitingWake { isAwaitingWake = false }
    }

    /// Also waits for an opening under way, so the engine is free for the next start.
    private func closeWake() async {
        let opening = wakeOpening
        closeWakeNow()
        await opening?.value
    }

    private func finalizeNoteInBackground(
        url: URL, live: (any CaptureLiveTranscribing)?, loop: Task<Void, Never>?,
        tail: [Float], fallbackText: String, revision: UInt64
    ) {
        Task { [weak self] in
            // Preserve the text already heard even if the final read fails or the
            // app quits before it completes. Audio is already durable at this point.
            // Written off the main actor so a sidecar lock wait never stalls capture UI.
            await Self.storeLiveTextOffMain(fallbackText, for: url)
            // An in-flight refresh must finish before the final read of this
            // transcriber's tail. Neither task can consume the next note's store.
            await loop?.value
            var text = fallbackText
            var finalResult: Result<String, Error> = .failure(CaptureSessionError.liveUnavailable)
            if let live {
                await live.append(tail)
                do {
                    text = try await live.finish()
                    finalResult = .success(text)
                } catch {
                    finalResult = .failure(error)
                    log("[Capture] Parakeet final read failed for \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            await Self.storeLiveTextOffMain(text, for: url)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                log("[Capture] \(url.lastPathComponent) has no live text")
            }
            // Live text is the realtime source; the on-device file run is the local one.
            // Both are wanted for every note, so the host is told even when live text exists.
            self?.onTranscriptMissing?(url)
            // A late result may update the stopped note, never a new recording.
            if let self, self.phase == .idle, self.recordingURL == url {
                self.liveText = text
            }
            self?.onNoteSaved?(url)
            self?.onLiveFinalized?(url, revision, finalResult)
            self?.onNoteTranscribed?(url, text)
        }
    }

    private nonisolated static func finishSink(_ sink: AudioFileSink?) async {
        guard let sink else { return }
        await Task.detached(priority: .userInitiated) { sink.finish() }.value
    }

    private nonisolated static func storeLiveTextOffMain(_ text: String, for url: URL) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await Task.detached(priority: .userInitiated) {
            FileStore.storeLiveText(trimmed, for: url)
        }.value
    }

    // MARK: - Spoken comments

    /// The owner pointed at `target` while recording: the previous anchor's
    /// speech ends here and a new one starts.
    public func point(at target: CommentTarget) {
        guard phase == .recording else { return }
        if let last = anchors.last, last.state == .listening, last.target == target { return }
        closeOpenAnchor()
        if recordingURL == nil, gate?.isWaitingForOwner == true {
            _ = activateOwnerRecording(reason: "anchor")
        }
        anchors.append(VoiceAnchor(target: target, startSample: store.total))
    }

    /// The anchor still collecting speech, if any.
    public var listeningAnchor: VoiceAnchor? { anchors.last.flatMap { $0.state == .listening ? $0 : nil } }

    private func closeOpenAnchor() {
        guard let index = anchors.indices.last, anchors[index].state == .listening else { return }
        let end = store.total
        anchors[index].endSample = end
        anchors[index].state = .transcribing
        let anchor = anchors[index]
        let samples = store.slice(from: anchor.startSample, to: end)
        store.release(before: end)
        let reader = self.reader, note = recordingURL
        Task {
            let state: VoiceAnchor.State
            do {
                let text = samples.count < 8_000 ? "" : try await Self.read(samples, with: reader)
                if text.isEmpty {
                    state = .empty
                } else {
                    try await Self.post(text, anchor: anchor, note: note)
                    state = .posted(text)
                }
            } catch { state = .failed(error.localizedDescription) }
            if let i = anchors.firstIndex(where: { $0.id == anchor.id }) { anchors[i].state = state }
            if case .posted = state { onCommentPosted?(anchor.target.documentURL) }
        }
    }

    private nonisolated static func read(_ samples: [Float], with reader: ParakeetTranscriptionAdapter) async throws -> String {
        let result = try await reader.transcribe(samples: samples)
        return result.looksLikeSilence ? "" : result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func post(_ text: String, anchor: VoiceAnchor, note: URL?) async throws {
        var via: String?
        if let note {
            let sidecar = StoragePaths.relativePath(for: FileStore.metadataURL(forRecordingURL: note))
            let from = SampleStore.seconds(anchor.startSample), to = SampleStore.seconds(anchor.endSample ?? anchor.startSample)
            via = String(format: "voice:%@#t=%.1f-%.1f", sidecar, from, to)
        }
        try await DocumentCommentStore(document: anchor.target.documentURL).add(on: anchor.target, text: text, reaction: nil, via: via)
    }

    // MARK: - Live text

    /// How a note came to be open; names the first-live-text line of the event log.
    private enum LiveOrigin: String {
        /// A capture command: its live text is timed from the command.
        case command
        /// A send (manual or by silence) rolled the recording over into it.
        case rollover
        /// Opened from the in-memory pre-roll (owner's voice, wake phrase).
        case preroll
    }

    /// The live text is re-read this often.
    nonisolated static let liveRefreshInterval: Duration = .seconds(1)
    /// Before a note's first words the reader looks this often, for `firstTextWindow`
    /// at most: a note that begins in silence or noise goes on at the ordinary pace.
    nonisolated static let firstTextInterval: Duration = .milliseconds(250)
    nonisolated static let firstTextWindow: Duration = .seconds(3)

    /// `since`: what the note's first live text is timed from (the capture command, else now).
    private func startLive(origin: LiveOrigin, since: ContinuousClock.Instant = .now) {
        let live = liveFactory()
        self.live = live
        let store = self.store
        loop = Task { [weak self] in
            let requested = ContinuousClock.now
            do {
                try await live.prepare()
                let waited = Self.seconds(ContinuousClock.now - requested)
                if waited >= 2 { log(String(format: "[Capture] Parakeet live transcriber ready after %.1fs", waited)) }
            } catch {
                let waited = Self.seconds(ContinuousClock.now - requested)
                // The note was sent or stopped before the model was ready: not a Parakeet fault,
                // and no error for the user. The file run after the note still transcribes it.
                if error is CancellationError || Task.isCancelled {
                    log(String(format: "[Capture] note closed before the Parakeet live transcriber was ready (waited %.1fs); no live text for it", waited))
                    return
                }
                log(String(format: "[Capture] Parakeet live transcriber unavailable after %.1fs: %@", waited, error.localizedDescription))
                let current = await MainActor.run { () -> Bool in
                    guard let self, self.live === live else { return false }
                    self.errorMessage = "Parakeet: \(error.localizedDescription)"
                    // Nothing reads this note's live text now: the note's end must not
                    // hand the whole recording to the dead transcriber.
                    self.live = nil
                    return true
                }
                guard current else { return }
                // Until the note ends, keep the samples bounded as the live loop would:
                // only an open voice anchor holds any.
                while !Task.isCancelled {
                    store.discardForLive()
                    await MainActor.run {
                        guard let self else { return }
                        if self.listeningAnchor == nil { store.release(before: store.total) }
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
                return
            }
            let readyMs = Self.milliseconds(ContinuousClock.now - requested)
            // One read needs half a second of sound, so an earlier one returns nothing: wait
            // for the missing part once. A source that delivered nothing gives no clock to wait by.
            let unread = store.unreadForLive
            if unread > 0, unread < ParakeetLiveTranscriber.minimumSamples {
                let missing = Double(ParakeetLiveTranscriber.minimumSamples - unread) / SampleStore.sampleRate
                try? await Task.sleep(for: .seconds(missing))
            }
            let quickUntil = ContinuousClock.now + Self.firstTextWindow
            var hasText = false
            while !Task.isCancelled {
                await live.append(store.takeForLive())
                let text = try? await live.refresh()
                await MainActor.run {
                    // After a Send the old transcriber may still finish a refresh.
                    guard let self, self.live === live else { return }
                    if let text { self.liveText = text }
                    if self.listeningAnchor == nil { store.release(before: store.total) }
                }
                if !hasText, let text, !text.isEmpty {
                    hasText = true
                    let line = Self.firstLiveTextLine(
                        ms: Self.milliseconds(ContinuousClock.now - since), readyMs: readyMs, origin: origin.rawValue)
                    Task.detached(priority: .utility) { log(line) }
                }
                let quick = !hasText && ContinuousClock.now < quickUntil
                try? await Task.sleep(for: quick ? Self.firstTextInterval : Self.liveRefreshInterval)
            }
        }
    }

    /// `ms`: from the capture command (`origin=command`), else from the moment the note was
    /// opened; `ready_ms`: how long the live transcriber took to get ready, within that.
    nonisolated static func firstLiveTextLine(ms: Int, readyMs: Int, origin: String) -> String {
        "[Capture] first live text ms=\(ms) ready_ms=\(readyMs) origin=\(origin)"
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    private nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(milliseconds(duration)) / 1000
    }

    /// Exact digital zero this long means the input stopped delivering sound
    /// (a Bluetooth headset switching profile or device), not a quiet room:
    /// a real microphone always has a noise floor.
    static let digitalSilenceLimit: Double = 2
    /// After this many restarts that brought no sound back, say so and retry less often.
    static let silentRestartsBeforeWarning = 3
    static let digitalSilenceRetryLimit: Double = 10

    /// Sound arriving this many times faster than real time is not a microphone
    /// any more: the engine and the device disagree about the sample rate.
    static let overrunPace: Double = 1.5
    /// Restarts that did not bring the pace back before the user is told.
    static let overrunRestartsBeforeWarning = 3

    static let closedLidWarning = "Крышка закрыта — микрофон MacBook отключён. Откройте её или подключите наушники либо внешний микрофон."

    private nonisolated static func systemLidIsClosed() -> Bool {
        #if os(macOS)
        return MacLid.isClosed()
        #else
        return false
        #endif
    }

    /// What to tell the user about an input that still gives silence after `restarts`.
    /// A closed lid is certain at once; anything else may pass after a restart or two.
    private func silentInputWarning(afterRestarts restarts: Int, device: String) -> String? {
        if displayedInputDevice?.isCutOffByLid == true, lidIsClosed() { return Self.closedLidWarning }
        guard restarts >= Self.silentRestartsBeforeWarning else { return nil }
        return "Микрофон «\(device)» передаёт тишину. Проверьте устройство ввода."
    }

    /// The error worth showing now. During a recording that is only an input without
    /// sound: anything else would hide the live text of a note that is going well.
    public var visibleError: String? {
        phase == .recording && !inputTrouble ? nil : errorMessage
    }

    static func silenceLimit(afterSilentRestarts restarts: Int) -> Double {
        restarts < silentRestartsBeforeWarning ? digitalSilenceLimit : digitalSilenceRetryLimit
    }

    private func startLevel() {
        // The meter needs more than the 1 s text refresh to look alive.
        levelMeter.resetSilence()
        levelLoop = Task { [weak self] in
            var ticks = 0
            var failingSince: ContinuousClock.Instant?
            var silentRestarts = 0
            var silenceWarning: String?
            var overrunRestarts = 0
            var overrunWarning: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                // The mode changes only when the user changes it: once a second, not ten times.
                ticks += 1
                if ticks % 10 == 0 { self.refreshMicrophoneModes() }
                if self.isSwitchingInput { continue }
                let microphone = self.microphone
                let stopped = microphone.map { !$0.isRunning } ?? false
                let limit = Self.silenceLimit(afterSilentRestarts: silentRestarts)
                let silence = self.levelMeter.digitalSilenceSeconds
                let silent = !stopped && silence >= limit
                // A running engine whose tap gets nothing writes an empty note.
                let starvedFor = self.levelMeter.secondsWithoutBuffers
                let starved = !stopped && !silent && microphone != nil && starvedFor >= limit
                let pace = microphone == nil ? nil : self.levelMeter.deliveryPace
                if let pace, pace < Self.overrunPace, overrunRestarts > 0 {
                    log("[Capture] \(self.inputDeviceName ?? "input") delivers sound at real time again after \(overrunRestarts) restart(s)")
                    overrunRestarts = 0
                    if let warning = overrunWarning, self.errorMessage == warning { self.errorMessage = nil }
                    overrunWarning = nil
                }
                let overrun = !stopped && !silent && !starved && (pace ?? 0) >= Self.overrunPace
                if overrun, overrunRestarts >= Self.overrunRestartsBeforeWarning {
                    // Restarting did not help; keep the note going and say so once.
                    if overrunWarning == nil {
                        let warning = "Микрофон «\(self.inputDeviceName ?? "unknown input")» отдаёт звук с неверной скоростью — запись искажена. Выберите другой вход."
                        overrunWarning = warning
                        self.errorMessage = warning
                    }
                } else if stopped || silent || starved || overrun {
                    self.level = 0
                    if !self.inputTrouble { self.inputTrouble = true }
                    if self.isSpeech { self.isSpeech = false }
                    if self.pendingSend != nil { self.pendingSend = nil }
                    let device = self.inputDeviceName ?? "unknown input"
                    if silent {
                        log(String(format: "[Capture] %@ gave %.1f s of digital silence, restarting microphone (attempt %d)",
                                   device, silence, silentRestarts + 1))
                    } else if starved {
                        log(String(format: "[Capture] %@ delivered no audio for %.1f s, restarting microphone (attempt %d)",
                                   device, starvedFor, silentRestarts + 1))
                    } else if overrun {
                        log(String(format: "[Capture] %@ delivered %.2f s of audio per second, restarting microphone (attempt %d)",
                                   device, pace ?? 0, overrunRestarts + 1))
                    }
                    self.input?.close()
                    self.levelMeter.resetSilence()
                    var replacement: CaptureAudioInput?
                    do {
                        // A start still stuck in CoreAudio: don't queue another behind it.
                        guard !CaptureAudioInput.isEngineBusy else { throw CaptureAudioInput.Failure.engineBusy }
                        let opening = self.makeSource()
                        replacement = opening
                        let restartedFormat = try await self.startAudio(opening)
                        // Stop or an input switch may have come in while it started.
                        guard !Task.isCancelled, self.phase == .recording else {
                            opening.close()
                            return
                        }
                        if self.isSwitchingInput {
                            opening.close()
                            continue
                        }
                        self.input = opening
                        self.format = restartedFormat
                        self.recordInputChangeIfNeeded(reason: "deviceChanged")
                        if failingSince != nil {
                            log("[Capture] \(self.inputDeviceName ?? device) restarted after a failed restart")
                            failingSince = nil
                        }
                        if overrun { overrunRestarts += 1 }
                        if silent || starved {
                            silentRestarts += 1
                            if let warning = self.silentInputWarning(afterRestarts: silentRestarts,
                                                                     device: self.inputDeviceName ?? device),
                               warning != silenceWarning {
                                silenceWarning = warning
                                self.errorMessage = warning
                            }
                        }
                    } catch {
                        replacement?.close()
                        guard !Task.isCancelled, self.phase == .recording else { return }
                        let now = ContinuousClock.now
                        if failingSince == nil {
                            failingSince = now
                            log("[Capture] \(device) failed to restart: \(Self.describe(error))")
                        }
                        if let since = failingSince, now - since >= self.microphoneRetryWindow {
                            log("[Capture] \(device) still failing after \(self.microphoneRetryWindow), stopping: \(Self.describe(error))")
                            self.errorMessage = Self.microphoneMessage(for: error, device: self.inputDeviceName ?? device)
                            await self.stop()
                            return
                        }
                    }
                    continue
                }
                if silence == 0, silentRestarts > 0, self.levelMeter.hasSignal {
                    log("[Capture] \(self.inputDeviceName ?? "input") delivers sound again after \(silentRestarts) restart(s)")
                    silentRestarts = 0
                    if let warning = silenceWarning, self.errorMessage == warning { self.errorMessage = nil }
                    silenceWarning = nil
                }
                self.level = self.levelMeter.value
                self.refreshSignals()
            }
        }
    }

    // MARK: - Input selection & Mic Mode

    public func toggleInputDevice() {
        guard let next = AudioInputRouting.toggledPreference(
            current: displayedInputDevice,
            available: availableInputDevices
        ) else { return }
        selectInputPreference(next)
    }

    public func selectInputPreference(_ preference: AudioInputPreference) {
        inputPreference = preference
        if let preferences { preference.save(to: preferences) }
        refreshAvailableInputs()
        if phase == .recording && !isSwitchingInput {
            Task { await self.switchActiveInput() }
        }
    }

    /// Takes effect at once, also in the middle of a recording.
    public func setRecordsSystemAudio(_ on: Bool) {
        guard recordsSystemAudio != on else { return }
        recordsSystemAudio = on
        preferences?.set(on, forKey: Self.systemAudioDefaultsKey)
        if on { startSystemAudio() } else { stopSystemAudio() }
    }

    /// Toggles owner-voice-only capture. Never cuts or deletes an already-open recording:
    /// turning it on mid-note takes effect as soon as the current note closes; turning it off
    /// while waiting opens a normal note immediately.
    @discardableResult
    public func setOwnerVoiceOnly(_ on: Bool) -> Bool {
        guard ownerVoiceOnly != on else { return true }
        if on {
            let availability = ownerAvailabilityProvider()
            guard availability.isReady else {
                errorMessage = availability.unavailableMessage
                return false
            }
            ownerVoiceOnly = true
            if let preferences { OwnerVoiceGatePolicy.saveEnabled(true, to: preferences) }
            errorMessage = nil
            warmOwnerVoice()
            if phase == .recording, recordingURL != nil {
                ownerVoiceStatus = .ownerConfirmed
            }
            return true
        } else {
            ownerVoiceOnly = false
            ownerVoiceWarmup = nil
            if let preferences { OwnerVoiceGatePolicy.saveEnabled(false, to: preferences) }
            if phase == .recording, recordingURL == nil, gate?.isWaitingForOwner == true {
                _ = activateOwnerRecording(reason: "modeOff", status: .off)
            } else {
                ownerVoiceStatus = .off
            }
            return true
        }
    }

    @ObservationIgnored private var ownerVoiceWarmup: Task<Void, Never>?

    /// Loads the owner voice model ahead of the first note when owner-only mode is on, so a
    /// pressed button finds it ready. Safe to repeat; the model stays loaded afterwards.
    /// Whether it is installed is checked by `prepare`: that hashes the weights, for which the
    /// launch waited on the main thread.
    @discardableResult
    public func warmOwnerVoice() -> Task<Void, Never>? {
        guard ownerVoiceOnly else { return nil }
        if let ownerVoiceWarmup { return ownerVoiceWarmup }
        let scorer = ownerScorerFactory()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let started = ContinuousClock.now
            do {
                guard try await scorer.prepare().isReady else {
                    // The next call looks again.
                    await self?.forgetOwnerVoiceWarmup()
                    return
                }
                log("[Capture] owner voice model warmed in \(ContinuousClock.now - started)")
            } catch {
                log("[Capture] owner voice warm-up failed: \(error.localizedDescription)")
            }
        }
        ownerVoiceWarmup = task
        return task
    }

    private func forgetOwnerVoiceWarmup() { ownerVoiceWarmup = nil }

    /// Never holds the microphone back: the system sound joins when its stream
    /// is up, and a refusal leaves an ordinary microphone note.
    private func startSystemAudio() {
        #if os(macOS)
        guard recordsSystemAudio, phase == .recording, systemAudio == nil else { return }
        let capture = SystemAudioCapture(mixer: systemMixer)
        systemAudio = capture
        Task { [weak self] in
            do {
                try await capture.start()
                // Stopped or replaced while the stream was starting.
                if self?.systemAudio !== capture { capture.stop() }
            } catch {
                log("[Capture] system audio did not start: \(Self.describe(error))")
                guard let self, self.systemAudio === capture else { return }
                self.systemAudio = nil
                self.errorMessage = "Звук компьютера не записывается: нужно разрешение «Запись экрана и системного звука»."
            }
        }
        #endif
    }

    private func stopSystemAudio() {
        #if os(macOS)
        systemAudio?.stop()
        systemAudio = nil
        #endif
        systemMixer.reset()
    }

    public func showSystemMicrophoneModes() {
        #if os(macOS)
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
        refreshMicrophoneModes()
        #endif
    }

    public func refreshAvailableInputs() {
        let nextDevices = availableInputsProvider()
        if availableInputDevices != nextDevices { availableInputDevices = nextDevices }
        let nextDefault = systemDefaultUIDProvider()
        if systemDefaultInputUID != nextDefault { systemDefaultInputUID = nextDefault }
        // The standby microphone follows the input: the host's next `setWakeStandby` reopens it.
        if let wake, wake.route != wakeRoute { closeWakeNow() }
    }

    private func refreshMicrophoneModes() {
        #if os(macOS)
        let active = CaptureMicrophoneMode(AVCaptureDevice.activeMicrophoneMode)
        let preferred = CaptureMicrophoneMode(AVCaptureDevice.preferredMicrophoneMode)
        if activeMicrophoneMode != active { activeMicrophoneMode = active }
        if preferredMicrophoneMode != preferred { preferredMicrophoneMode = preferred }
        #endif
    }

    private func makeSource() -> CaptureAudioInput {
        let chosen = AudioInputRouting.resolve(
            preference: inputPreference,
            available: availableInputDevices,
            systemDefaultUID: systemDefaultInputUID
        )
        if let replacement = AudioInputRouting.closedLidReplacement(for: chosen, available: availableInputDevices),
           lidIsClosed() {
            log("[Capture] lid is closed, recording from \(replacement.name)")
            return CaptureAudioInput(deviceSourceFactory(replacement.uid))
        }
        let uid = AudioInputRouting.boundDeviceUID(
            preference: inputPreference,
            available: availableInputDevices,
            systemDefaultUID: systemDefaultInputUID
        )
        return CaptureAudioInput(deviceSourceFactory(uid))
    }

    private var microphone: MicrophoneAudioSource? { input?.microphone }

    private func switchActiveInput() async {
        guard phase == .recording, !isSwitchingInput else { return }
        let revision = actionRevision
        isSwitchingInput = true
        defer { isSwitchingInput = false }

        input?.close()
        input = nil
        levelMeter.resetSilence()

        let replacement = makeSource()
        do {
            let (opened, newFormat) = try await startAudioRetrying(replacement, revision: revision)
            guard phase == .recording, actionRevision == revision else {
                opened.close()
                return
            }
            input = opened
            format = newFormat
            errorMessage = nil
            recordInputChangeIfNeeded(reason: "userSwitch")
            refreshMicrophoneModes()
        } catch {
            if case CaptureSessionError.superseded? = error as? CaptureSessionError { return }
            guard phase == .recording, actionRevision == revision else { return }
            errorMessage = Self.microphoneMessage(for: error, device: displayedInputDevice?.name)
            let fallback = CaptureAudioInput(deviceSourceFactory(nil))
            do {
                let fallbackFormat = try await startAudio(fallback)
                guard phase == .recording, actionRevision == revision else {
                    fallback.close()
                    return
                }
                input = fallback
                format = fallbackFormat
                recordInputChangeIfNeeded(reason: "fallback")
                refreshMicrophoneModes()
            } catch {
                fallback.close()
                guard phase == .recording, actionRevision == revision else { return }
                await stopRecording()
            }
        }
    }

    private func updateActiveInputFromSource() {
        let mic = microphone
        activeInputDevice = mic?.inputDevice
        activeInputOption = mic?.inputOption
    }

    private func recordInputChangeIfNeeded(reason: String) {
        let mic = microphone
        let nextDevice = mic?.inputDevice
        let nextOption = mic?.inputOption
        activeInputOption = nextOption
        guard let nextDevice else { return }
        if activeInputDevice == nil {
            activeInputDevice = nextDevice
            stampInputDevice()
            return
        }
        guard nextDevice != activeInputDevice else { return }
        let oldName = activeInputDevice?.name
        activeInputDevice = nextDevice
        if let url = recordingURL, let startedAt {
            inputChanges.append(InputChange(
                offset: Date().timeIntervalSince(startedAt),
                name: nextDevice.name,
                transport: nextDevice.transport,
                reason: reason
            ))
            let snapshot = inputChanges
            Task.detached(priority: .utility) {
                NoteChange.fields([InputChange.metadataKey: snapshot.map(\.sidecarValue)], of: url)
            }
        }
        log("[Capture] input changed from \(oldName ?? "none") to \(nextDevice.name) (\(reason))")
    }

    private var inputDeviceName: String? {
        microphone?.inputDevice?.name ?? displayedInputDevice?.name
    }

    /// Studio notes record which microphone they came from, as Wimm's recorder does.
    private func stampInputDevice() {
        guard let url = recordingURL,
              let device = activeInputDevice ?? microphone?.inputDevice else { return }
        Task.detached(priority: .utility) {
            device.stamp(url)
        }
    }

    private func stampLocation() {
        guard let url = recordingURL else { return }
        DeviceLocation.stampCurrent(for: url)
    }

    private struct InputChange: Equatable, Sendable {
        static let metadataKey = "audioInputChanges"
        let offset: TimeInterval
        let name: String
        let transport: String
        let reason: String

        var sidecarValue: [String: Any] {
            ["offsetSeconds": (offset * 10).rounded() / 10,
             "name": name, "transport": transport, "reason": reason]
        }
    }
}

/// One capture start in milliseconds after the capture command reached `CaptureSession`
/// (monotonic clock). Written to the event log once the start is over; durations and the
/// input's transport only. -1: that step did not happen in this start.
struct CaptureStartTiming: Equatable, Sendable {
    /// The microphone was asked for (permission, then the engine).
    var micRequestMs = -1
    /// The engine runs and the main actor knows it.
    var engineMs = -1
    /// The note's file is attached and sound is being written. -1 for a start that waits
    /// in memory for the owner's voice.
    var fileMs = -1
    /// The identity sidecar was on disk; it is written beside the microphone start.
    var sidecarMs = -1
    /// Sound heard between engine start and file attach, written into the file first:
    /// the note begins this much before `fileMs`.
    var preRollMs = 0
    var transport = "unknown"

    var logLine: String {
        "[Capture] start timing mic_request_ms=\(micRequestMs) engine_ms=\(engineMs) file_ms=\(fileMs)"
            + " sidecar_ms=\(sidecarMs) preroll_ms=\(preRollMs) transport=\(transport)"
    }
}

private enum CaptureSessionError: LocalizedError {
    case missingGate
    case liveUnavailable
    case superseded
    case ownerVoiceUnavailable(OwnerVoiceAvailability)
    var errorDescription: String? {
        switch self {
        case .missingGate: return "Recording gate was not ready."
        case .superseded: return "Another capture command came in."
        case .liveUnavailable: return "Live transcription is unavailable."
        case .ownerVoiceUnavailable(let availability):
            return availability.unavailableMessage ?? "Проверка голоса владельца недоступна."
        }
    }
}

/// ADTS frames carry their own headers and remain readable after a crash.
public final class AudioFileSink: @unchecked Sendable {
    public static let fileExtension = "aac"

    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private let lock = NSLock()

    /// The AAC encoder refuses 96 kbps below 44.1 kHz (a Bluetooth headset mic
    /// runs at 8/16/24 kHz) and leaves an empty file, so such input is written
    /// at 48 kHz through the converter below.
    public static func fileSampleRate(forInput rate: Double) -> Double {
        rate >= 44_100 ? rate : 48_000
    }

    public init(url: URL, format: AVAudioFormat) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.fileSampleRate(forInput: format.sampleRate),
            AVNumberOfChannelsKey: min(format.channelCount, 2),
            AVEncoderBitRateKey: 96_000,
        ]
        do {
            file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        } catch {
            Self.removeIfEmpty(url)
            throw error
        }
    }

    /// A refused writer leaves a 0-byte file behind; it holds no audio.
    static func removeIfEmpty(_ url: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        if size == 0 { try? FileManager.default.removeItem(at: url) }
    }

    public func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let file, buffer.frameLength > 0 else { return }
        let target = file.processingFormat
        if buffer.format == target {
            converter = nil
            try? file.write(from: buffer)
            return
        }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let capacity = ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else { return }
        // The route can change while the file is open. Keep a single AAC format
        // and feed each input buffer once into the streaming converter.
        let supplied = OSAllocatedUnfairLock(initialState: false)
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            let alreadySupplied = supplied.withLock { supplied in
                defer { supplied = true }
                return supplied
            }
            inputStatus.pointee = alreadySupplied ? .noDataNow : .haveData
            return alreadySupplied ? nil : buffer
        }
        if status != .error, output.frameLength > 0 {
            try? file.write(from: output)
        }
    }

    public func finish() {
        lock.lock(); defer { lock.unlock() }
        file = nil // Release the writer so it flushes the encoder.
    }
}

/// Perceptually scaled RMS of the loudest input channel, 0…1.
public final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Float = 0
    private var zeroSeconds: Double = 0
    private var signal = false
    public init() {}

    private var lastBuffer = ContinuousClock.now
    private var windowStart: ContinuousClock.Instant?
    private var windowAudio: Double = 0
    private var measuredPace: Double?

    /// One pace reading covers this much wall time.
    public static let paceWindowSeconds: Double = 3

    /// Seconds of audio delivered per second of wall time over the last full
    /// window (nil before the first one, and after `resetSilence()`). A live
    /// microphone gives 1; about 2 means the engine pulls sound faster than
    /// the device makes it (a headset that changed its rate), so every piece
    /// is delivered twice and the note is unintelligible.
    public var deliveryPace: Double? { lock.lock(); defer { lock.unlock() }; return measuredPace }

    public var value: Float { lock.lock(); defer { lock.unlock() }; return current }
    /// Seconds since the input last delivered any buffer (or since `resetSilence()`):
    /// an engine can report running while its tap receives nothing.
    public var secondsWithoutBuffers: Double {
        lock.lock(); let since = ContinuousClock.now - lastBuffer; lock.unlock()
        let parts = since.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
    /// How long the input has delivered nothing but exact zeros, in seconds.
    public var digitalSilenceSeconds: Double { lock.lock(); defer { lock.unlock() }; return zeroSeconds }

    /// A non-zero buffer has arrived since the last `resetSilence()`.
    public var hasSignal: Bool { lock.lock(); defer { lock.unlock() }; return signal }

    public func resetSilence() {
        lock.lock(); zeroSeconds = 0; signal = false; lastBuffer = .now
        windowStart = nil; windowAudio = 0; measuredPace = nil
        lock.unlock()
    }

    public func update(_ buffer: AVAudioPCMBuffer) {
        update(buffer, at: .now)
    }

    func update(_ buffer: AVAudioPCMBuffer, at now: ContinuousClock.Instant) {
        lock.lock()
        lastBuffer = now
        if let start = windowStart {
            let parts = (now - start).components
            let wall = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            if wall >= Self.paceWindowSeconds {
                measuredPace = windowAudio / wall
                windowStart = now
                windowAudio = 0
            }
        } else {
            windowStart = now
        }
        // Counted after the reading: a window holds the buffers that arrived inside it.
        windowAudio += Double(buffer.frameLength) / max(buffer.format.sampleRate, 1)
        lock.unlock()
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.format.isInterleaved ? channelCount : 1
        var loudest: Float = 0
        var allZero = true
        for channel in 0..<channelCount {
            let data = buffer.format.isInterleaved ? channels[0] + channel : channels[channel]
            var sum: Float = 0
            for i in 0..<count {
                let sample = data[i * stride]
                if sample != 0 { allZero = false }
                sum += sample * sample
            }
            loudest = max(loudest, (sum / Float(count)).squareRoot())
        }
        let seconds = Double(count) / max(buffer.format.sampleRate, 1)
        lock.lock()
        current = min(1, (loudest * 4).squareRoot())
        zeroSeconds = allZero ? zeroSeconds + seconds : 0
        if !allZero { signal = true }
        lock.unlock()
    }
}

/// Resumes a continuation with whichever result comes first; later ones are dropped.
private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    func set(_ continuation: CheckedContinuation<Value, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(_ result: Result<Value, Error>) {
        let pending: CheckedContinuation<Value, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}
