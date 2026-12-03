#if os(iOS)
import Foundation
import AVFoundation
import Combine
import WimmDomain
import WimmInfrastructure

/// Which microphone a voice recording may use.
enum RecordingMicrophonePreference: String, CaseIterable, Identifiable {
    /// AirPods or another Bluetooth headset (HFP) when connected, else the iPhone mic.
    case bluetoothWhenConnected
    /// Always the iPhone's built-in mic, even with a headset connected.
    case builtInOnly

    static let defaultsKey = "ios.recording.microphonePreference"
    static let `default`: RecordingMicrophonePreference = .bluetoothWhenConnected

    var id: String { rawValue }

    /// Stored in the App Group defaults like the other iOS settings.
    static func load(from defaults: UserDefaults = SharedUserDefaults.store) -> RecordingMicrophonePreference {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .default
    }

    func save(to defaults: UserDefaults = SharedUserDefaults.store) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Trial: record through iOS voice processing, so the system microphone modes
/// (Voice Isolation, Wide Spectrum) apply to the recording. Off by default.
/// With it on, the original file is the processed audio (noise suppression,
/// automatic gain); the unprocessed sound is not kept.
enum RecordingVoiceIsolationSetting {
    static let defaultsKey = "ios.recording.voiceIsolation"

    static func isEnabled(defaults: UserDefaults = SharedUserDefaults.store) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static func set(_ enabled: Bool, defaults: UserDefaults = SharedUserDefaults.store) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}

/// The one place that configures `AVAudioSession` for voice capture. The file
/// recorder and the live transcriber share the session, so they must never set
/// their own category (the later call used to overwrite the earlier one).
enum RecordingAudioSession {
    struct Plan: Equatable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        /// Pin the input to the built-in mic so iOS never picks a headset.
        let pinBuiltInMic: Bool
    }

    /// Pure: the session settings for a preference. `.measurement` + `.duckOthers`
    /// are what the live transcriber used before; they stay unchanged here.
    /// With `voiceProcessing` the session asks iOS for voice processing
    /// (`.playAndRecord` + `.videoChat`; `.measurement` turns it off), which is
    /// what makes the system microphone modes available.
    static func plan(for preference: RecordingMicrophonePreference, voiceProcessing: Bool = false) -> Plan {
        let base = basePlan(for: preference)
        guard voiceProcessing else { return base }
        return Plan(category: .playAndRecord, mode: .videoChat,
                    options: base.options, pinBuiltInMic: base.pinBuiltInMic)
    }

    private static func basePlan(for preference: RecordingMicrophonePreference) -> Plan {
        switch preference {
        case .bluetoothWhenConnected:
            return Plan(category: .record, mode: .measurement,
                        options: [.duckOthers, .allowBluetoothHFP], pinBuiltInMic: false)
        case .builtInOnly:
            return Plan(category: .record, mode: .measurement,
                        options: [.duckOthers], pinBuiltInMic: true)
        }
    }

    /// Inputs that count as headphones: Bluetooth (HFP/LE) first, then a wired headset.
    static let headsetPorts: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothLE, .headsetMic]

    /// Pure: the input type to prefer among the available ones (`nil` = let iOS
    /// route). Built-in-only pins the iPhone mic; the headset choice names the
    /// headset explicitly, so switching back from the iPhone mic mid-recording
    /// really moves the input instead of leaving the old pin in place.
    static func preferredPort(for plan: Plan, among ports: [AVAudioSession.Port]) -> AVAudioSession.Port? {
        if plan.pinBuiltInMic {
            return ports.contains(.builtInMic) ? .builtInMic : nil
        }
        return headsetPorts.first { ports.contains($0) }
    }

    /// Pure: whether a headset ↔ iPhone switch can change anything, by the saved
    /// setting alone. With the built-in-only plan Bluetooth is not allowed, so
    /// iOS does not list AirPods among the inputs; the switch back then stays
    /// available (with no headset it just keeps the iPhone mic).
    /// The recording screen does not go by this: it shows `MicrophoneSwitch`,
    /// which also knows the session that keeps the iPhone mic while the setting
    /// says headset (`useBuiltInMicKeepingSetting`).
    static func canSwitchMicrophone(preference: RecordingMicrophonePreference,
                                    availablePorts: [AVAudioSession.Port]) -> Bool {
        preference == .builtInOnly || availablePorts.contains { headsetPorts.contains($0) }
    }

    /// Configure and activate the session for recording.
    /// Voice processing of the running recording, read once at activation so a
    /// settings change mid-recording does not change the session under it.
    nonisolated(unsafe) private(set) static var voiceProcessingActive = false

    static func activate(preference: RecordingMicrophonePreference = .load(),
                         voiceProcessing: Bool = RecordingVoiceIsolationSetting.isEnabled()) throws {
        let session = AVAudioSession.sharedInstance()
        let plan = plan(for: preference, voiceProcessing: voiceProcessing)
        try session.setCategory(plan.category, mode: plan.mode, options: plan.options)
        try session.setActive(true)
        voiceProcessingActive = voiceProcessing
        applyPreferredInput(plan: plan)
        log("[IOSRecording] session active mic=\(preference.rawValue) voiceProcessing=\(voiceProcessing) micMode=\(activeMicrophoneModeName()) input=\(currentInputDescription())")
    }

    /// The system microphone mode now in effect (standard / voiceIsolation / wideSpectrum).
    static func activeMicrophoneModeName() -> String {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .standard: return "standard"
        case .voiceIsolation: return "voiceIsolation"
        case .wideSpectrum: return "wideSpectrum"
        @unknown default: return "unknown"
        }
    }

    /// Open the system sheet where the user picks Voice Isolation etc.
    static func showMicrophoneModes() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    /// Switch the microphone while a recording runs: apply the new plan to the
    /// already active session and keep it as the setting. The session stays
    /// active; the recorder and the live transcriber follow the route change
    /// they are notified of. The setting is saved only if the session took it.
    static func switchActiveSession(to preference: RecordingMicrophonePreference) throws {
        let session = AVAudioSession.sharedInstance()
        let plan = plan(for: preference, voiceProcessing: voiceProcessingActive)
        if session.category != plan.category || session.mode != plan.mode
            || session.categoryOptions != plan.options {
            try session.setCategory(plan.category, mode: plan.mode, options: plan.options)
        }
        // The user asked for this microphone: name it again even if it is
        // already the preferred one while another input records.
        applyPreferredInput(plan: plan, insist: true)
        preference.save()
        log("[IOSRecording] mic switched to \(preference.rawValue) input=\(currentInputDescription())")
    }

    /// Pure: start the note on the iPhone mic after every attempt on the
    /// headset was refused. On iOS 27.2.1 (25.–26.11) `record()` refused every
    /// start while AirPods (HFP) were the input, so no note could start at all;
    /// the built-in mic still started.
    static func shouldStartOnBuiltInMic(preference: RecordingMicrophonePreference,
                                        input: AVAudioSession.Port?) -> Bool {
        guard preference == .bluetoothWhenConnected, let input else { return false }
        return headsetPorts.contains(input)
    }

    /// Pure: the recorder stood still after moving to the headset (its
    /// `currentTime` advanced by less than a third of the wait).
    static func recorderStalled(timeBefore: TimeInterval, timeAfter: TimeInterval,
                                waited: TimeInterval) -> Bool {
        timeAfter - timeBefore < waited / 3
    }

    /// The iPhone mic for the running session without saving it as the
    /// setting: the start fallback, and the way back when the headset stalls.
    static func useBuiltInMicKeepingSetting() throws {
        let session = AVAudioSession.sharedInstance()
        let plan = plan(for: .builtInOnly, voiceProcessing: voiceProcessingActive)
        if session.category != plan.category || session.mode != plan.mode
            || session.categoryOptions != plan.options {
            try session.setCategory(plan.category, mode: plan.mode, options: plan.options)
        }
        applyPreferredInput(plan: plan)
        log("[IOSRecording] iPhone mic for now (setting kept) input=\(currentInputDescription())")
    }

    static func currentInputPort() -> AVAudioSession.Port? {
        AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType
    }

    /// Re-pin the preferred input after a route change (a wired headset can still
    /// take over the input when Bluetooth is off).
    static func reapplyPreferredInput(preference: RecordingMicrophonePreference = .load()) {
        applyPreferredInput(plan: plan(for: preference, voiceProcessing: voiceProcessingActive))
    }

    static func availableInputPorts() -> [AVAudioSession.Port] {
        (AVAudioSession.sharedInstance().availableInputs ?? []).map(\.portType)
    }

    /// Pure: whether `setPreferredInput` has to be called. Normally only when
    /// the preferred input changes. `insist` (the user's own switch) also calls
    /// it when the wanted input is already the preferred one but another input
    /// records: on 2.12 the setting said headset, AirPods were listed and the
    /// iPhone mic recorded, and the switch to the headset did nothing.
    static func needsPreferredInput(preferred: String?, target: String?,
                                    routed: String?, insist: Bool) -> Bool {
        if preferred != target { return true }
        return insist && target != nil && routed != target
    }

    private static func applyPreferredInput(plan: Plan, insist: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.availableInputs ?? []
        let port = preferredPort(for: plan, among: inputs.map(\.portType))
        let target = port.flatMap { port in inputs.first { $0.portType == port } }
        guard needsPreferredInput(preferred: session.preferredInput?.uid, target: target?.uid,
                                  routed: session.currentRoute.inputs.first?.uid,
                                  insist: insist) else { return }
        do {
            try session.setPreferredInput(target)
        } catch {
            log("[IOSRecording] setPreferredInput failed: \(error.localizedDescription)")
        }
    }

    /// What the microphone switch needs to know, read from the session now.
    /// Safe off the main thread; the name is a Bluetooth headset's only (a wired
    /// headset's port is called "headset microphone", which is no name).
    static func microphoneReading() -> MicrophoneSwitch.Reading {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.availableInputs ?? []
        let current = session.currentRoute.inputs.first
        let bluetooth: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothLE]
        let named = ([current].compactMap { $0 } + inputs).first { bluetooth.contains($0.portType) }
        return MicrophoneSwitch.Reading(
            preference: .load(),
            bluetoothAllowed: session.categoryOptions.contains(.allowBluetoothHFP),
            inputPort: current?.portType,
            availablePorts: inputs.map(\.portType),
            headsetName: named?.portName)
    }

    static func currentInputDescription() -> String {
        guard let input = AVAudioSession.sharedInstance().currentRoute.inputs.first else { return "none" }
        return "\(input.portName) (\(input.portType.rawValue))"
    }

    static func describe(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        default: return "unknown(\(reason.rawValue))"
        }
    }
}

/// The headset ↔ iPhone switch of the recording screen: whether it is there,
/// which position is lit and what the headset side is called.
///
/// The lit position is the microphone that records now (the route's input),
/// not the saved setting: after a refused or stalled headset the setting still
/// says headset while the iPhone mic records. The headset's name comes only
/// from a headset port; on 2.12 it was taken from whatever input recorded while
/// the setting said headset, so the headset side read "iPhone-Mikrofon".
struct MicrophoneSwitch: Equatable {
    /// One reading of the audio session.
    struct Reading: Equatable {
        var preference: RecordingMicrophonePreference
        /// The session's category lets iOS use a Bluetooth input. Without it
        /// iOS lists no AirPods, so a headset missing from the inputs says nothing.
        var bluetoothAllowed: Bool
        /// Input of the current route; nil while iOS rebuilds the route.
        var inputPort: AVAudioSession.Port?
        var availablePorts: [AVAudioSession.Port]
        /// Name of the Bluetooth headset among the inputs, if there is one.
        var headsetName: String?
    }

    /// How long a tapped position stays lit before the route got there, and how
    /// long a headset may be missing from the inputs right after Bluetooth was
    /// allowed (iOS lists it a moment after the category change).
    static let settleSeconds: TimeInterval = 4

    private(set) var isOffered = false
    /// The position that is lit; `.bluetoothWhenConnected` is the headset side.
    private(set) var selected = RecordingMicrophonePreference.default
    /// The headset's name as iOS gives it, kept while the iPhone mic records.
    private(set) var headsetName: String?
    /// The position the user tapped, until the route gets there.
    private(set) var pending: RecordingMicrophonePreference?
    /// End of the settle time; the owner reads the session again then.
    private(set) var settlesAt: Date?
    private var bluetoothWasAllowed = false

    static func position(of port: AVAudioSession.Port) -> RecordingMicrophonePreference {
        RecordingAudioSession.headsetPorts.contains(port) ? .bluetoothWhenConnected : .builtInOnly
    }

    /// The user tapped a position: it is lit at once, before the session moved.
    mutating func tapped(_ position: RecordingMicrophonePreference, at now: Date) {
        pending = position
        selected = position
        settlesAt = now.addingTimeInterval(Self.settleSeconds)
    }

    mutating func apply(_ reading: Reading, isRecording: Bool, now: Date) {
        if let until = settlesAt, now >= until {
            settlesAt = nil
            pending = nil
        }
        let inputPosition = reading.inputPort.map(Self.position(of:))
        if pending != nil, inputPosition == pending { pending = nil }

        let headsetListed = inputPosition == .bluetoothWhenConnected
            || reading.availablePorts.contains { RecordingAudioSession.headsetPorts.contains($0) }
        if reading.bluetoothAllowed, !bluetoothWasAllowed, !headsetListed {
            let until = now.addingTimeInterval(Self.settleSeconds)
            settlesAt = max(settlesAt ?? until, until)
        }
        bluetoothWasAllowed = reading.bluetoothAllowed

        if headsetListed {
            isOffered = true
        } else if !reading.bluetoothAllowed {
            // A recording on the iPhone-only session: by the setting, or because
            // the headset refused or stalled. The way to the headset stays open;
            // between two notes the switch stays as it was.
            if isRecording { isOffered = true }
        } else if settlesAt == nil {
            isOffered = false
        }

        if let name = reading.headsetName {
            headsetName = name
        } else if !isOffered {
            headsetName = nil
        }
        selected = pending ?? inputPosition ?? reading.preference
    }

    /// The headset side's title; nil = the plain word for headphones.
    var headsetTitle: String? { headsetName.flatMap(Self.shortHeadsetName) }

    /// The headset's own name without its owner: "AirPods Pro von Mikhail",
    /// "Mikhail’s AirPods Pro" and "AirPods Pro (Михаил)" all read "AirPods Pro".
    static func shortHeadsetName(_ name: String) -> String? {
        var short = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownerPatterns = [
            #"^[^'’]{1,40}['’]s?\s+"#,
            #"\s+(von|de|di|van)\s+\S.*$"#,
            #"\s*\([^)]*\)$"#,
            #"\s+[-–—]\s+\S.*$"#,
        ]
        for pattern in ownerPatterns {
            let cut = short.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !cut.isEmpty { short = cut }
        }
        return short.isEmpty ? nil : short
    }

    /// SF Symbol of the headset side.
    static func headsetSymbol(for name: String?) -> String {
        let name = name?.lowercased() ?? ""
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if name.contains("airpods") { return "airpods" }
        return "headphones"
    }
}

/// `MicrophoneSwitch` kept current for the recording screen. It reads the
/// session itself on every route change, so the switch does not depend on which
/// of the recorder's steps ran last, and reads it off the main thread: these
/// calls can wait while iOS builds a Bluetooth route.
@MainActor
final class MicrophoneSwitchModel: ObservableObject {
    @Published private(set) var state = MicrophoneSwitch()
    private var isRecording = false
    private var readCount = 0
    private var routeObserver: AnyCancellable?
    private var settleTask: Task<Void, Never>?

    init() {
        routeObserver = NotificationCenter.default
            .publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    func recordingChanged(_ isRecording: Bool) {
        self.isRecording = isRecording
        refresh()
    }

    func tapped(_ position: RecordingMicrophonePreference) {
        state.tapped(position, at: Date())
        scheduleSettledRead()
    }

    func refresh() {
        readCount += 1
        let read = readCount
        Task { [weak self] in
            let reading = await Task.detached(priority: .userInitiated) {
                RecordingAudioSession.microphoneReading()
            }.value
            // A newer read is on its way: this one may be older than the screen.
            guard let self, read == self.readCount else { return }
            var next = self.state
            next.apply(reading, isRecording: self.isRecording, now: Date())
            if next != self.state { self.state = next }
            self.scheduleSettledRead()
        }
    }

    private func scheduleSettledRead() {
        settleTask?.cancel()
        settleTask = nil
        guard let settlesAt = state.settlesAt else { return }
        settleTask = Task { [weak self] in
            let wait = max(0, settlesAt.timeIntervalSinceNow) + 0.05
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }
}

/// One input the recording used, kept in the sidecar under `audioInputChanges`
/// (the start input stays in `audioInput`, written by `RecordingInputDevice`).
struct RecordingInputChange: Equatable {
    static let metadataKey = "audioInputChanges"
    let offset: TimeInterval
    let name: String
    let transport: String
    let reason: String

    var sidecarValue: [String: Any] {
        ["offsetSeconds": (offset * 10).rounded() / 10, "name": name,
         "transport": transport, "reason": reason]
    }
}
#endif
