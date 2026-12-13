#if os(iOS)
import Foundation
import AVFoundation
import UIKit
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// iOS audio recorder using AVAudioRecorder (ADTS `.aac`, see `fileExtension`)
@MainActor
class IOSAudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published private(set) var recordingURL: URL?
    @Published var transcribedText: String = ""
    /// Name of the input the recording uses now (e.g. "AirPods Pro"), nil when idle.
    @Published private(set) var inputName: String?
    /// Microphone setting the running recording uses; switchable mid-recording.
    @Published private(set) var microphonePreference = RecordingMicrophonePreference.load()
    /// True while recording when the headset ↔ iPhone switch makes sense.
    @Published private(set) var canSwitchMicrophone = false
    /// The running recording goes through iOS voice processing (trial setting),
    /// so the system microphone modes apply to it.
    @Published private(set) var voiceProcessingActive = false
    /// Latest pulse of the running recording (trial setting), nil without one.
    @Published private(set) var heartRateBPM: Int?
    /// Latest input level on Studio's `LevelMeter` scale (0…1), for the recording toggle.
    @Published private(set) var level: Float = 0
    /// The speech detector hears speech now (only while the level meter runs).
    @Published private(set) var isSpeech = false
    /// The input delivers digital silence: "вход молчит".
    @Published private(set) var inputSilent = false
    private var silentInput = SilentInputTracker()
    /// Sends the note after `captureSilenceSplitSeconds` of quiet that follows
    /// speech, as Studio does (`SilenceSplitter`, same −54 dBFS floor).
    private var silenceSplitter = SilenceSplitter(policy: SilenceSplitPolicy())
    private var silenceTimer: Timer?
    /// The silence split's meter read. Unlike the level meter it runs all
    /// through a recording, in the background too: one cheap read per tick.
    nonisolated static let silencePollInterval: TimeInterval = 0.5
    /// Called on the main actor when the running note has been quiet long
    /// enough after speech; the owner sends it and records on.
    var onSilence: (@MainActor () -> Void)?
    
    private var audioRecorder: AVAudioRecorder?
    private var isStarting = false
    private var readyCueTask: Task<Void, Never>?
    private var readyCuePlayer: AVAudioPlayer?
    private var levelTimer: Timer?
    /// Made a moment after Wimm comes on screen, or by the first recording
    /// after its file has started: a background launch (CloudKit, refresh)
    /// never builds the speech recognizers.
    private var streamingTranscriber: IOSStreamingTranscriber?
    private var transcriberPreparation: Task<Void, Never>?
    nonisolated static let transcriberPreparationDelay: UInt64 = 1_000_000_000
    private var transcriptionMonitorTask: Task<Void, Never>?
    /// True only while this recording's own live text session was started;
    /// otherwise the transcriber still holds an earlier recording's text.
    private var liveTextStartedForRecording = false
    private var routeObserver: NSObjectProtocol?
    private var inputChanges: [RecordingInputChange] = []
    private var recordingStartedAt = Date()
    /// Battery-measurement switches, read once per recording (all off by default).
    private var diagnostics = BatteryDiagnosticsSettings()
    private lazy var heartRate: RecordingHeartRateCapturing? = {
        let capture = RecordingHeartRate.makeCapture()
        capture?.onReading = { [weak self] bpm in self?.heartRateBPM = bpm }
        return capture
    }()
    
    /// The app is in the background: the waveform and live text are not on screen.
    private var isInBackground = false
    /// The recording screen is open: the only place the level meter shows.
    private var captureScreenVisible = false
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// ADTS, as Studio writes (`AudioFileSink`): every frame carries its own
    /// header, so a note whose process died mid-recording is still readable.
    /// AVAudioRecorder picks the container by this extension; an `.m4a` gets
    /// its index only at stop and cannot be opened without it.
    nonisolated static let fileExtension = AudioFileSink.fileExtension

    nonisolated static var recordingSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
    }

    override init() {
        super.init()
        observeAppLifecycle()
        if !isInBackground { prepareTranscriberSoon() }
    }

    // MARK: - Background

    private func observeAppLifecycle() {
        isInBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setInBackground(true) }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setInBackground(false) }
            }
        ]
    }

    /// Stop the screen-only work in the background and bring it back on return.
    private func setInBackground(_ background: Bool) {
        guard background != isInBackground else { return }
        isInBackground = background
        if !background { prepareTranscriberSoon() }
        guard isRecording else { return }
        updateLevelMonitoring()
        if background {
            stopLiveTextPolling()
        } else if liveTextStartedForRecording {
            startLiveTextPolling()   // its first pass shows the text at once
        }
        log("[IOSRecording] background=\(background) levelMeter=\(levelTimer != nil) livePoll=\(transcriptionMonitorTask != nil)")
    }
    
    /// The recording screen opened or closed: the level meter (and the speech
    /// detector it feeds) runs only while it is open.
    func setCaptureScreenVisible(_ visible: Bool) {
        guard visible != captureScreenVisible else { return }
        captureScreenVisible = visible
        guard isRecording else { return }
        updateLevelMonitoring()
    }

    /// Run the level meter exactly while something shows it.
    private func updateLevelMonitoring() {
        let runs = isRecording && RecordingScreenWork.runsLevelMeter(
            inBackground: isInBackground,
            captureScreenVisible: captureScreenVisible,
            disabledForDiagnostics: diagnostics.disableLevelMeter)
        if runs {
            if levelTimer == nil { startLevelMonitoring() }
        } else if levelTimer != nil {
            stopLevelMonitoring()
        }
    }

    /// Build the transcriber a moment after Wimm comes on screen, so the
    /// first recording finds it ready. Never while a recording starts or
    /// runs: then `startStreamingTranscription` makes it after the file.
    private func prepareTranscriberSoon() {
        guard streamingTranscriber == nil, transcriberPreparation == nil else { return }
        transcriberPreparation = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.transcriberPreparationDelay)
            guard let self else { return }
            self.transcriberPreparation = nil
            guard !self.isInBackground, !self.isStarting, !self.isRecording else { return }
            self.makeTranscriberIfNeeded()
        }
    }

    @discardableResult
    private func makeTranscriberIfNeeded() -> IOSStreamingTranscriber {
        if let streamingTranscriber { return streamingTranscriber }
        let transcriber = IOSStreamingTranscriber()
        transcriber.feedsSpeechDetector = levelTimer != nil
        streamingTranscriber = transcriber
        return transcriber
    }
    
    /// Starts a new recording file. Returns false when no recording runs:
    /// the caller must not treat the note as started (an 18.11 iPhone build
    /// kept a "running" note whose file never got a single packet).
    @discardableResult
    func startRecording() async -> Bool {
        guard !isRecording, !isStarting else { return isRecording }
        isStarting = true
        defer { isStarting = false }
        
        // Request microphone permission
        let permissionGranted = await AVAudioApplication.requestRecordPermission()
        guard permissionGranted else {
            print("Microphone permission denied")
            return false
        }

        // Request speech recognition permission (the transcriber itself is
        // made only after the file has started)
        let speechPermission = await IOSStreamingTranscriber.requestPermission()
        if !speechPermission {
            print("Speech recognition permission denied - continuing without transcription")
        }
        
        // Allocate the durable identity before capture starts. macOS and iOS
        // intentionally use the same human-readable filename format.
        let identity = RecordingIdentity()
        do {
            try FileStore.ensureDirectoryExists()
        } catch {
            print("Failed to prepare recordings directory: \(error)")
            return false
        }
        let url = FileStore.newRecordingURL(
            identity: identity,
            extension: Self.fileExtension,
            in: DefaultFileStore.shared.audioDirectory()
        )
        guard !Task.isCancelled else { return false }
        let plan: RecordingAudioSession.Plan
        do {
            plan = try await RecordingAudioSession.shared.activate()
        } catch {
            log("[IOSRecording] start failed: audio session did not activate: \(error)")
            return false
        }
        recordingURL = url
        
        let settings = Self.recordingSettings

        do {
            try Task.checkCancellation()
            var started = try await startCapture(url: url, settings: settings)
            var startedOnBuiltInFallback = false
            if started == nil, !Task.isCancelled,
               RecordingAudioSession.shouldStartOnBuiltInMic(
                   preference: .load(), input: RecordingAudioSession.currentInputPort()) {
                log("[IOSRecording] headset refused every start; starting on the iPhone mic input=\(RecordingAudioSession.currentInputDescription())")
                try await RecordingAudioSession.shared.switchInput(to: .builtInOnly, save: false)
                started = try await startCapture(url: url, settings: settings, reapplyPreferredInput: false)
                startedOnBuiltInFallback = started != nil
            }
            guard let started else {
                throw NSError(
                    domain: "WimmiOS",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to start recording"]
                )
            }
            if started.attempts > 1 {
                log("[IOSRecording] record() started on attempt \(started.attempts) input=\(RecordingAudioSession.currentInputDescription())")
            }
            voiceProcessingActive = plan.mode == .videoChat
            beginNote(recorder: started.recorder, url: url, identity: identity)
            startObservingRouteChanges()

            isRecording = true
            isPaused = false

            scheduleReadyCue(for: url)
            diagnostics = BatteryDiagnosticsSettings.current

            // Start level monitoring (only while the recording screen shows it)
            if diagnostics.disableLevelMeter {
                log("[Battery] level meter disabled for this recording")
            }
            updateLevelMonitoring()
            startSilenceSplit()

            // Start streaming transcription
            if diagnostics.disableLiveText {
                log("[Battery] live text disabled for this recording")
            } else {
                startStreamingTranscription()
            }

            if startedOnBuiltInFallback { scheduleHeadsetReturn(for: url) }

            print("Started recording to: \(url)")
            return true
        } catch {
            log("[IOSRecording] start failed (\(url.lastPathComponent)): \(error.localizedDescription) input=\(RecordingAudioSession.currentInputDescription())")
            await abandonFailedStart()
            return false
        }
    }

    /// A complete frame in this note's ADTS file confirms microphone audio
    /// reached the recorder, including silence. Poll only during capture startup.
    private func scheduleReadyCue(for url: URL) {
        readyCueTask?.cancel()
        readyCueTask = Task { [weak self] in
            guard let file = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? file.close() }
            for _ in 0..<100 {
                guard !Task.isCancelled, let self,
                      self.isRecording, !self.isPaused, self.recordingURL == url else { return }
                if self.audioRecorder?.isRecording == true,
                   RecordingReadyCue.hasCompleteFrame(in: file) {
                    guard let tone = Bundle.main.url(forResource: "RecordingReady", withExtension: "wav") else { return }
                    self.readyCuePlayer = try? AVAudioPlayer(contentsOf: tone)
                    self.readyCuePlayer?.play()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// What every note's file gets once its recorder runs: identity, origin,
    /// input, place, its own input-change list and pulse, empty live text.
    private func beginNote(recorder: AVAudioRecorder, url: URL, identity: RecordingIdentity) {
        audioRecorder = recorder
        recordingURL = url
        identity.persist(for: url)
        NoteOrigin.stamp(url)
        RecordingInputDeviceInspector.current()?.stamp(url)
        DeviceLocation.stampCurrent(for: url)
        inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
        inputChanges = []
        recordingStartedAt = Date()
        refreshMicrophoneState()
        noteVoiceProcessing(url: url, atStop: false)
        if RecordingHeartRateSetting.isEnabled() {
            heartRate?.noteStarted(url: url, at: recordingStartedAt)
        }
        transcribedText = ""
        liveTextStartedForRecording = false
    }

    /// The note sent by `splitToNextFile`: its file and its final live text.
    struct SentNote {
        let url: URL
        let liveText: String
    }

    /// Send: the next note's file starts while this one still records, and
    /// only then this one stops. iOS lets an app in the background start
    /// audio input only while its own audio runs: stopping first and starting
    /// again ended the recording at every send in the background (10.12:
    /// `!int` at activation, or `record()` refused for 3 s). The session is
    /// already active and configured, so it is not touched.
    ///
    /// Nil when the next file did not start: then nothing changed and the
    /// running note simply goes on (the next quiet sends it again).
    func splitToNextFile() async -> SentNote? {
        guard isRecording, !isPaused, !isStarting,
              let sentURL = recordingURL, let sentRecorder = audioRecorder else { return nil }
        isStarting = true
        defer { isStarting = false }

        let identity = RecordingIdentity()
        let url = FileStore.newRecordingURL(
            identity: identity,
            extension: Self.fileExtension,
            in: DefaultFileStore.shared.audioDirectory()
        )
        let started: (recorder: AVAudioRecorder, attempts: Int)?
        do {
            // The running route stays: the saved setting is not re-applied.
            started = try await startCapture(url: url, settings: Self.recordingSettings,
                                             reapplyPreferredInput: false)
        } catch {
            log("[IOSRecording] next note did not start (\(error.localizedDescription)); this note goes on input=\(RecordingAudioSession.currentInputDescription())")
            return nil
        }
        guard let started else {
            log("[IOSRecording] next note did not start; this note goes on input=\(RecordingAudioSession.currentInputDescription())")
            return nil
        }
        // The note may have ended or moved on while the next file started.
        guard isRecording, recordingURL == sentURL, audioRecorder === sentRecorder else {
            started.recorder.delegate = nil
            started.recorder.stop()
            started.recorder.deleteRecording()
            return nil
        }
        if started.attempts > 1 {
            log("[IOSRecording] next note started on attempt \(started.attempts) input=\(RecordingAudioSession.currentInputDescription())")
        }

        // Close the sent note. Its live text is flushed by the stop.
        headsetTask?.cancel()
        headsetTask = nil
        stopStreamingTranscription()
        let liveText = transcribedText
        noteVoiceProcessing(url: sentURL, atStop: true)
        heartRate?.noteStopped()
        retire(sentRecorder)

        // The next note records already; it gets its own bookkeeping.
        beginNote(recorder: started.recorder, url: url, identity: identity)
        silenceSplitter.restart()
        silentInput.reset()
        if !diagnostics.disableLiveText { startStreamingTranscription() }
        return SentNote(url: sentURL, liveText: liveText)
    }

    private func startCapture(url: URL, settings: [String: Any],
                              reapplyPreferredInput: Bool = true) async throws -> (recorder: AVAudioRecorder, attempts: Int)? {
        try await Self.startCaptureRetrying(
            makeRecorder: {
                let recorder = try AVAudioRecorder(url: url, settings: settings)
                recorder.delegate = self
                recorder.isMeteringEnabled = true
                recorder.prepareToRecord()
                return recorder
            },
            start: { $0.record() },
            isRunning: { $0.isRecording || $0.currentTime > 0 },
            cleanup: { self.retire($0, deletingIfEmpty: true) },
            onRetry: { attempt in
                if attempt == 1 {
                    log("[IOSRecording] record() refused, retrying for up to 3.0s input=\(RecordingAudioSession.currentInputDescription())")
                }
                // The fallback keeps the iPhone mic; re-pinning by the saved
                // setting would bring the refused headset back.
                if reapplyPreferredInput { await RecordingAudioSession.shared.reapplyPreferredInput() }
            },
            onStartedDespiteRefusal: { attempt in
                log("[IOSRecording] record() refused on attempt \(attempt) but the recorder runs; keeping it")
            }
        )
    }

    // MARK: - Headset after a fallback start

    nonisolated static let headsetReturnDelay: TimeInterval = 1
    nonisolated static let headsetCheckDelay: TimeInterval = 1.5
    private var headsetTask: Task<Void, Never>?

    /// A note that started on the iPhone mic because the headset refused moves
    /// to the headset once it runs (a mid-recording switch to AirPods kept
    /// recording on 24.11), and back if the recorder stalls there.
    private func scheduleHeadsetReturn(for url: URL) {
        headsetTask?.cancel()
        headsetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.headsetReturnDelay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.isRecording, self.recordingURL == url else { return }
            let before = self.audioRecorder?.currentTime ?? 0
            do {
                try await RecordingAudioSession.shared.switchInput(to: .bluetoothWhenConnected, save: false)
            } catch {
                log("[IOSRecording] return to the headset failed: \(error.localizedDescription)")
                return
            }
            guard !Task.isCancelled, self.isRecording, self.recordingURL == url else { return }
            self.refreshMicrophoneState()
            self.resumeRecorderIfStopped()
            self.noteInputChange(reason: "headsetAfterFallback")
            await self.keepRecordingIfHeadsetStalls(url: url, timeBefore: before)
        }
    }

    /// After a move to the headset: if the recorder's time stands still, go
    /// back to the iPhone mic so the note keeps recording.
    private func keepRecordingIfHeadsetStalls(url: URL, timeBefore: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(Self.headsetCheckDelay * 1_000_000_000))
        guard !Task.isCancelled, isRecording, !isPaused, recordingURL == url,
              let recorder = audioRecorder else { return }
        let after = recorder.currentTime
        guard RecordingAudioSession.recorderStalled(timeBefore: timeBefore, timeAfter: after,
                                                    waited: Self.headsetCheckDelay) else {
            log("[IOSRecording] recording runs on the headset input=\(RecordingAudioSession.currentInputDescription())")
            return
        }
        log("[IOSRecording] recorder stalled on the headset (\(String(format: "%.1f", after - timeBefore))s in \(Self.headsetCheckDelay)s); back to the iPhone mic")
        do {
            try await RecordingAudioSession.shared.switchInput(to: .builtInOnly, save: false)
        } catch {
            log("[IOSRecording] return to the iPhone mic failed: \(error.localizedDescription)")
        }
        guard !Task.isCancelled, isRecording, recordingURL == url else { return }
        refreshMicrophoneState()
        resumeRecorderIfStopped()
        noteInputChange(reason: "headsetStalled")
    }

    nonisolated static let startRetryInterval: TimeInterval = 0.25
    nonisolated static let startRetryCount = 12
    nonisolated static var startRetryDelays: [TimeInterval] {
        Array(repeating: startRetryInterval, count: startRetryCount)
    }

    /// `record()` can refuse right after the session activates while iOS is
    /// still building a Bluetooth HFP route; recreate the recorder across a
    /// bounded 3 s window without tearing down the audio session.
    ///
    /// A refused recorder that records anyway (`isRunning`, checked right
    /// after the refusal and again after each wait) is the running note: on
    /// iOS 27.2.1 (25.11) a refused recorder's queue delivered input, and
    /// replacing it first crashed the app, then made every start fail.
    static func startCaptureRetrying<Recorder>(
        retryDelays: [TimeInterval] = startRetryDelays,
        sleep: (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        makeRecorder: () throws -> Recorder,
        start: (Recorder) -> Bool,
        isRunning: (Recorder) -> Bool = { _ in false },
        cleanup: (Recorder) -> Void,
        onRetry: ((Int) async -> Void)? = nil,
        onStartedDespiteRefusal: ((Int) -> Void)? = nil
    ) async throws -> (recorder: Recorder, attempts: Int)? {
        var current = try makeRecorder()
        var attempts = 1
        if start(current) { return (current, attempts) }
        if isRunning(current) {
            onStartedDespiteRefusal?(attempts)
            return (current, attempts)
        }

        for delay in retryDelays {
            await onRetry?(attempts)
            do {
                try await sleep(delay)
            } catch is CancellationError {
                cleanup(current)
                return nil
            }
            if isRunning(current) {
                onStartedDespiteRefusal?(attempts)
                return (current, attempts)
            }
            cleanup(current)
            if Task.isCancelled { return nil }
            current = try makeRecorder()
            attempts += 1
            if start(current) { return (current, attempts) }
            if isRunning(current) {
                onStartedDespiteRefusal?(attempts)
                return (current, attempts)
            }
        }
        cleanup(current)
        return nil
    }

    /// A start that never recorded: drop its header-only file (it holds no
    /// audio, so it is not an original) and leave no state that a caller could
    /// mistake for a running note, including the previous note's live text.
    private func abandonFailedStart() async {
        if let recorder = audioRecorder { retire(recorder, deletingIfEmpty: true) }
        audioRecorder = nil
        recordingURL = nil
        transcribedText = ""
        await RecordingAudioSession.shared.deactivate()
    }

    func releaseSession() async {
        guard !isRecording, !isStarting else { return }
        await RecordingAudioSession.shared.deactivate()
    }

    func pauseRecording() {
        guard isRecording else { return }
        audioRecorder?.pause()
        streamingTranscriber?.isPaused = true
        isPaused = true
        print("Recording paused")
    }
    
    func resumeRecording() {
        guard isRecording else { return }
        audioRecorder?.record()
        streamingTranscriber?.isPaused = false
        isPaused = false
        print("Recording resumed")
    }
    
    /// Only a call may keep the session after stopping. Splits never stop it.
    func stopRecording(keepingSessionActive: Bool = false) async {
        guard isRecording else { return }
        closeCurrentFile()
        if !keepingSessionActive { await releaseSession() }
    }

    /// The delegate error path must stop the same meters, route observer and
    /// live transcriber as an ordinary stop. ReliableRecorder owns final save.
    private func closeCurrentFile() {
        readyCueTask?.cancel()
        readyCueTask = nil
        readyCuePlayer?.stop()
        readyCuePlayer = nil
        micSwitchTask?.cancel()
        micSwitchTask = nil
        headsetTask?.cancel()
        headsetTask = nil
        stopObservingRouteChanges()
        stopLevelMonitoring()
        stopSilenceSplit()
        stopStreamingTranscription()
        if let recordingURL { noteVoiceProcessing(url: recordingURL, atStop: true) }
        voiceProcessingActive = false
        heartRate?.noteStopped()
        
        if let recorder = audioRecorder { retire(recorder) }
        isRecording = false
        isPaused = false
        canSwitchMicrophone = false

        audioRecorder = nil
        recordingURL = nil
        inputName = nil
    }

    /// A voice-processed original says so in its sidecar, with the system mic
    /// mode at start and at stop (the user can change it mid-recording).
    private func noteVoiceProcessing(url: URL, atStop: Bool) {
        guard voiceProcessingActive else { return }
        let key = atStop ? "micModeAtStop" : "micModeAtStart"
        let mode = RecordingAudioSession.activeMicrophoneModeName()
        do {
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: url)) { sidecar in
                var value = sidecar["audioVoiceProcessing"] as? [String: Any] ?? ["sessionMode": "videoChat"]
                value[key] = mode
                sidecar["audioVoiceProcessing"] = value
                return true
            }
        } catch {
            log("[IOSRecording] voice-processing note failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Route changes

    private func startObservingRouteChanges() {
        stopObservingRouteChanges()
        // queue: nil so CoreAudio's route-change thread never synchronously waits
        // on the main thread while the main thread may be calling AVAudioRecorder/Session.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
            Task { @MainActor in await self?.handleRouteChange(reason) }
        }
    }

    private func stopObservingRouteChanges() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
    }

    /// The user's switches, one after another in the order of the taps.
    private var micSwitchTask: Task<Void, Never>?

    /// The user picked headset or iPhone mic on the recording screen. The file
    /// keeps going; the switch is noted like any other input change. The audio
    /// session is changed off the main thread: iOS can hold that call while it
    /// builds the Bluetooth route, and the screen stood still meanwhile (2.12).
    func switchMicrophone(to preference: RecordingMicrophonePreference) {
        guard isRecording, let url = recordingURL else { return }
        headsetTask?.cancel()
        let earlier = micSwitchTask
        micSwitchTask = Task { @MainActor [weak self] in
            await earlier?.value
            guard let self, self.isRecording, self.recordingURL == url else { return }
            let before = self.audioRecorder?.currentTime ?? 0
            do {
                try await RecordingAudioSession.shared.switchInput(to: preference, save: true)
            } catch {
                log("[IOSRecording] mic switch to \(preference.rawValue) failed: \(error.localizedDescription)")
                return
            }
            // The note may have ended while the session moved.
            guard self.isRecording, self.recordingURL == url else { return }
            self.refreshMicrophoneState()
            self.resumeRecorderIfStopped()
            self.noteInputChange(reason: "userSwitch")
            guard preference == .bluetoothWhenConnected,
                  RecordingAudioSession.currentInputPort().map(RecordingAudioSession.headsetPorts.contains) == true
            else { return }
            self.headsetTask?.cancel()
            self.headsetTask = Task { @MainActor [weak self] in
                await self?.keepRecordingIfHeadsetStalls(url: url, timeBefore: before)
            }
        }
    }

    private func refreshMicrophoneState() {
        microphonePreference = .load()
        canSwitchMicrophone = RecordingAudioSession.canSwitchMicrophone(
            preference: microphonePreference,
            availablePorts: RecordingAudioSession.availableInputPorts())
    }

    private func resumeRecorderIfStopped() {
        guard let recorder = audioRecorder, !isPaused, !recorder.isRecording else { return }
        log("[IOSRecording] recorder stopped by route change, resume=\(recorder.record())")
    }

    /// AirPods in or out mid-recording: keep the file going on the new input and
    /// note the switch in the sidecar (`audioInputChanges`).
    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason) async {
        guard isRecording, let recorder = audioRecorder else { return }
        await RecordingAudioSession.shared.reapplyPreferredInput()
        guard isRecording, audioRecorder === recorder else { return }
        log("[IOSRecording] route change reason=\(RecordingAudioSession.describe(reason)) input=\(RecordingAudioSession.currentInputDescription()) recording=\(recorder.isRecording)")
        let timeBefore = recorder.currentTime
        resumeRecorderIfStopped()
        refreshMicrophoneState()
        let inputChanged = noteInputChange(reason: RecordingAudioSession.describe(reason))
        // AirPods that join mid-recording can leave the file standing still
        // while `isRecording` stays true (6.12: 15 s lost until the stop): the
        // same check as after a fallback start, back to the iPhone mic.
        if inputChanged, let url = recordingURL,
           let port = RecordingAudioSession.currentInputPort(),
           RecordingAudioSession.headsetPorts.contains(port) {
            headsetTask?.cancel()
            headsetTask = Task { @MainActor [weak self] in
                await self?.keepRecordingIfHeadsetStalls(url: url, timeBefore: timeBefore)
            }
        }
        // After the file recorder: live text that gave up on the old route
        // gets a new start on this one.
        if liveTextStartedForRecording { streamingTranscriber?.audioRouteChanged() }
    }

    /// Record a new input in the sidecar (`audioInputChanges`) if it changed.
    @discardableResult
    private func noteInputChange(reason: String) -> Bool {
        guard let url = recordingURL,
              let input = AVAudioSession.sharedInstance().currentRoute.inputs.first,
              input.portName != inputName else { return false }
        inputName = input.portName
        inputChanges.append(RecordingInputChange(
            offset: Date().timeIntervalSince(recordingStartedAt),
            name: input.portName, transport: input.portType.rawValue,
            reason: reason))
        FileStore.upsertMetadata(for: url, updates: [
            RecordingInputChange.metadataKey: inputChanges.map(\.sidecarValue)
        ])
        return true
    }
    
    private func startLevelMonitoring() {
        silentInput.reset()
        streamingTranscriber?.feedsSpeechDetector = true
        // Scheduled from the main actor, so it fires on the main run loop.
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readLevel() }
        }
    }

    private func readLevel() {
        guard let recorder = audioRecorder else { return }
        recorder.updateMeters()
        let level = recorder.averagePower(forChannel: 0)
        self.level = Float(MicToggleMode.level(powerDb: level))
        silentInput.feed(powerDb: level, seconds: 0.1)
        if inputSilent != silentInput.isSilent { inputSilent = silentInput.isSilent }
        let speaking = streamingTranscriber?.isSpeech ?? false
        if isSpeech != speaking { isSpeech = speaking }
    }
    
    // MARK: - Silence split

    private func startSilenceSplit() {
        stopSilenceSplit()
        silenceSplitter = SilenceSplitter(policy: .stored())
        guard silenceSplitter.policy.isEnabled else { return }
        let timer = Timer(timeInterval: Self.silencePollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readSilence() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        silenceTimer = timer
    }

    private func stopSilenceSplit() {
        silenceTimer?.invalidate()
        silenceTimer = nil
    }

    private func readSilence() {
        guard let recorder = audioRecorder, !isPaused, recorder.isRecording else { return }
        recorder.updateMeters()
        let rms = Self.amplitude(powerDb: recorder.averagePower(forChannel: 0))
        guard silenceSplitter.feed(rms: rms, seconds: Self.silencePollInterval) else { return }
        log(String(format: "[IOSRecording] %.0f s of quiet after speech; sending the note",
                   silenceSplitter.policy.closeAfterSeconds))
        onSilence?()
    }

    /// The meter's average power (dBFS) as the linear RMS `SilenceSplitter` reads.
    nonisolated static func amplitude(powerDb: Float) -> Float {
        guard powerDb.isFinite else { return 0 }
        return Float(pow(10, Double(min(powerDb, 0)) / 20))
    }

    private func stopLevelMonitoring() {
        levelTimer?.invalidate()
        levelTimer = nil
        streamingTranscriber?.feedsSpeechDetector = false
        level = 0
        isSpeech = false
        inputSilent = false
    }
    
    // MARK: - Streaming Transcription
    
    private func startStreamingTranscription() {
        // Made here at the latest: after the file has started, never before it.
        let transcriber = makeTranscriberIfNeeded()
        transcriber.verbosePartialLog = diagnostics.verboseLiveLog

        do {
            try transcriber.startTranscribing()
            liveTextStartedForRecording = true
            
            if RecordingScreenWork.pollsLiveText(inBackground: isInBackground) { startLiveTextPolling() }
        } catch {
            log("[IOSRecording] live text did not start: \(error.localizedDescription); file recording continues")
        }
    }
    
    /// Copy the live text to the screen once a second, only while Wimm is in
    /// the foreground. The autosave reads the transcriber directly
    /// (`currentLiveText`), so stopping this poll loses nothing. It runs for
    /// the whole recording, not only while the transcriber is transcribing:
    /// live text that gave up comes back after a route change.
    private func startLiveTextPolling() {
        guard streamingTranscriber != nil else { return }
        transcriptionMonitorTask?.cancel()
        transcriptionMonitorTask = Task {
            while Self.keepsPollingLiveText(cancelled: Task.isCancelled, isRecording: isRecording,
                                            liveTextStarted: liveTextStartedForRecording) {
                syncLiveText()
                try? await Task.sleep(nanoseconds: RecordingScreenWork.liveTextPollNanoseconds)
            }
        }
    }

    nonisolated static func keepsPollingLiveText(cancelled: Bool, isRecording: Bool,
                                                 liveTextStarted: Bool) -> Bool {
        !cancelled && isRecording && liveTextStarted
    }

    private func stopLiveTextPolling() {
        transcriptionMonitorTask?.cancel()
        transcriptionMonitorTask = nil
    }

    private func syncLiveText() {
        guard liveTextStartedForRecording, let transcriber = streamingTranscriber else { return }
        if transcribedText != transcriber.transcribedText { transcribedText = transcriber.transcribedText }
    }

    /// Live text heard so far, read from the transcriber itself rather than
    /// the screen copy, which stands still while Wimm is in the background.
    var currentLiveText: String {
        if liveTextStartedForRecording, let transcriber = streamingTranscriber {
            return transcriber.transcribedText
        }
        return transcribedText
    }

    private func stopStreamingTranscription() {
        stopLiveTextPolling()
        streamingTranscriber?.stopTranscribing()
        
        // Get final transcription, only from this recording's own session.
        if liveTextStartedForRecording, let finalText = streamingTranscriber?.transcribedText {
            transcribedText = finalText
        }
        liveTextStartedForRecording = false
    }
    
    // MARK: - Recorder release

    /// Recorders this class let go of, kept alive for `retireDelay`.
    private var retiredRecorders: [AVAudioRecorder] = []
    nonisolated static let retireDelay: TimeInterval = 2

    /// Every recorder this class drops goes through here. An AVAudioRecorder
    /// freed while its audio queue still delivers input crashes in
    /// `AudioRecorderAQInputCallback` (iPhone 25.11, iOS 27.2.1: the queue's
    /// `Destroy` on one thread, a buffer callback on another, seconds after
    /// launch). So it is stopped first, its delegate detached (a late
    /// callback must not end the recording that replaced it), and it is
    /// released only after the callbacks already queued have landed.
    private func retire(_ recorder: AVAudioRecorder, deletingIfEmpty: Bool = false) {
        let neverRecorded = !recorder.isRecording && recorder.currentTime == 0
        recorder.delegate = nil
        recorder.stop()
        if deletingIfEmpty, neverRecorded { recorder.deleteRecording() }
        retiredRecorders.append(recorder)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.retireDelay * 1_000_000_000))
            self?.retiredRecorders.removeAll { $0 === recorder }
        }
    }

    /// The running recorder ended on its own. A callback from any other
    /// recorder (a refused start attempt, a stopped note) is ignored: it once
    /// dropped the live recorder without a stop.
    private func runningRecorderFailed(_ id: ObjectIdentifier, reason: String) {
        guard let recorder = audioRecorder, ObjectIdentifier(recorder) == id else {
            log("[IOSRecording] \(reason) from a recorder that is no longer running: ignored")
            return
        }
        log("[IOSRecording] \(reason)")
        closeCurrentFile()
    }

    // MARK: - AVAudioRecorderDelegate

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        guard !flag else { return }
        let id = ObjectIdentifier(recorder)
        Task { @MainActor in
            self.runningRecorderFailed(id, reason: "recording finished unsuccessfully")
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let id = ObjectIdentifier(recorder)
        let message = error?.localizedDescription ?? "unknown"
        Task { @MainActor in
            self.runningRecorderFailed(id, reason: "encode error: \(message)")
        }
    }
}
#endif
