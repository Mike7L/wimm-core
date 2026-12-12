import XCTest
import AVFoundation
@testable import WimmiOSApp

final class RecordingAudioSessionTests: XCTestCase {
    func testTemporaryInputDoesNotChangeTheSavedSettingAndReleaseIsIdempotent() async throws {
        guard AVAudioApplication.shared.recordPermission == .granted else { throw XCTSkip("no microphone permission") }
        let session = RecordingAudioSession.shared
        let saved = RecordingMicrophonePreference.load()
        let initial = try await session.activate(preference: .bluetoothWhenConnected, voiceProcessing: false)
        addTeardownBlock { await session.deactivate() }
        XCTAssertFalse(initial.pinBuiltInMic)
        let playback = try await session.activatePlayback()
        XCTAssertFalse(playback)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, initial.category)
        try await session.switchInput(to: .builtInOnly, save: false)
        await session.reapplyPreferredInput()
        let fallback = await session.activePlan
        XCTAssertEqual(fallback, RecordingAudioSession.plan(for: .builtInOnly))
        XCTAssertEqual(RecordingMicrophonePreference.load(), saved)
        await session.deactivate()
        await session.deactivate()
        try await session.switchInput(to: .bluetoothWhenConnected, save: false)
        let released = await session.activePlan
        XCTAssertNil(released)
    }

    func testBluetoothPreferenceAllowsHFPAndDoesNotPinMic() {
        let plan = RecordingAudioSession.plan(for: .bluetoothWhenConnected)
        XCTAssertEqual(plan.category, .playAndRecord)
        XCTAssertEqual(plan.mode, .measurement)
        XCTAssertTrue(plan.options.contains(.allowBluetoothHFP))
        XCTAssertTrue(plan.options.contains(.duckOthers))
        XCTAssertFalse(plan.pinBuiltInMic)
    }

    func testBuiltInOnlyNeverAllowsBluetoothAndPinsMic() {
        let plan = RecordingAudioSession.plan(for: .builtInOnly)
        XCTAssertEqual(plan.category, .playAndRecord)
        XCTAssertFalse(plan.options.contains(.allowBluetoothHFP))
        XCTAssertFalse(plan.options.contains(.allowBluetoothA2DP))
        XCTAssertTrue(plan.pinBuiltInMic)
    }

    func testPlansDifferOnlyInBluetoothChoice() {
        let bt = RecordingAudioSession.plan(for: .bluetoothWhenConnected)
        let builtIn = RecordingAudioSession.plan(for: .builtInOnly)
        XCTAssertEqual(bt.category, builtIn.category)
        XCTAssertEqual(bt.mode, builtIn.mode)
        XCTAssertEqual(bt.options.subtracting(.allowBluetoothHFP), builtIn.options)
    }

    func testPreferredPortPinsBuiltInOrPicksHeadset() {
        let bt = RecordingAudioSession.plan(for: .bluetoothWhenConnected)
        let builtIn = RecordingAudioSession.plan(for: .builtInOnly)
        let withAirPods: [AVAudioSession.Port] = [.builtInMic, .bluetoothHFP]
        XCTAssertEqual(RecordingAudioSession.preferredPort(for: builtIn, among: withAirPods), .builtInMic)
        XCTAssertEqual(RecordingAudioSession.preferredPort(for: bt, among: withAirPods), .bluetoothHFP)
        // Bluetooth wins over a wired headset; with only the iPhone mic iOS routes.
        XCTAssertEqual(RecordingAudioSession.preferredPort(for: bt, among: [.headsetMic, .builtInMic, .bluetoothHFP]), .bluetoothHFP)
        XCTAssertEqual(RecordingAudioSession.preferredPort(for: bt, among: [.builtInMic, .headsetMic]), .headsetMic)
        XCTAssertNil(RecordingAudioSession.preferredPort(for: bt, among: [.builtInMic]))
        XCTAssertNil(RecordingAudioSession.preferredPort(for: builtIn, among: []))
    }

    func testMicrophoneSwitchOfferedOnlyWhenItCanChangeSomething() {
        // Headset mode without any headset: nothing to switch.
        XCTAssertFalse(RecordingAudioSession.canSwitchMicrophone(
            preference: .bluetoothWhenConnected, availablePorts: [.builtInMic]))
        XCTAssertTrue(RecordingAudioSession.canSwitchMicrophone(
            preference: .bluetoothWhenConnected, availablePorts: [.builtInMic, .bluetoothHFP]))
        XCTAssertTrue(RecordingAudioSession.canSwitchMicrophone(
            preference: .bluetoothWhenConnected, availablePorts: [.builtInMic, .headsetMic]))
        // iPhone-only mode hides AirPods from the inputs, so the way back stays open.
        XCTAssertTrue(RecordingAudioSession.canSwitchMicrophone(
            preference: .builtInOnly, availablePorts: [.builtInMic]))
    }

    // MARK: - The switch on the recording screen

    private func reading(preference: RecordingMicrophonePreference = .bluetoothWhenConnected,
                         bluetoothAllowed: Bool = true,
                         input: AVAudioSession.Port? = .builtInMic,
                         ports: [AVAudioSession.Port] = [.builtInMic, .bluetoothHFP],
                         headset: String? = "AirPods Pro von Mikhail") -> MicrophoneSwitch.Reading {
        MicrophoneSwitch.Reading(preference: preference, bluetoothAllowed: bluetoothAllowed,
                                 inputPort: input, availablePorts: ports, headsetName: headset)
    }

    /// Setting = headset, session without Bluetooth, so iOS lists no AirPods:
    /// what a temporary switch leaves after a refused or stalled headset.
    private var keptOnIPhone: MicrophoneSwitch.Reading {
        reading(bluetoothAllowed: false, input: .builtInMic, ports: [.builtInMic], headset: nil)
    }

    func testSwitchLightsTheMicrophoneThatRecordsNotTheSetting() {
        // 2.12: the setting said headset, AirPods were listed, the iPhone mic
        // recorded. The headset side was lit and called "iPhone-Mikrofon".
        var state = MicrophoneSwitch()
        state.apply(reading(), isRecording: true, now: Date())
        XCTAssertTrue(state.isOffered)
        XCTAssertEqual(state.selected, .builtInOnly)
        XCTAssertEqual(state.headsetTitle, "AirPods Pro")

        state.apply(reading(input: .bluetoothHFP), isRecording: true, now: Date())
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)
        // The route is being rebuilt and has no input: the setting stands in.
        state.apply(reading(input: nil), isRecording: true, now: Date())
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)
    }

    func testSwitchStaysWhenTheHeadsetWasRefusedOrStalled() {
        let now = Date()
        var state = MicrophoneSwitch()
        state.apply(reading(input: .bluetoothHFP), isRecording: true, now: now)
        state.apply(keptOnIPhone, isRecording: true, now: now)
        XCTAssertTrue(state.isOffered)
        XCTAssertEqual(state.selected, .builtInOnly)
        XCTAssertEqual(state.headsetTitle, "AirPods Pro")
        // Between two notes it stays as it was.
        state.apply(keptOnIPhone, isRecording: false, now: now)
        XCTAssertTrue(state.isOffered)

        // A note that started on the iPhone mic before the screen saw the headset.
        var fresh = MicrophoneSwitch()
        fresh.apply(keptOnIPhone, isRecording: true, now: now)
        XCTAssertTrue(fresh.isOffered)
        XCTAssertNil(fresh.headsetTitle)
    }

    func testNoSwitchWithoutAHeadset() {
        let now = Date()
        let alone = reading(ports: [.builtInMic], headset: nil)
        var state = MicrophoneSwitch()
        // Bluetooth was just allowed: iOS may list the headset a moment later.
        state.apply(alone, isRecording: true, now: now)
        XCTAssertFalse(state.isOffered)
        XCTAssertNotNil(state.settlesAt)
        state.apply(alone, isRecording: true, now: now + MicrophoneSwitch.settleSeconds + 1)
        XCTAssertFalse(state.isOffered)
        XCTAssertNil(state.settlesAt)

        // No recording and a session that does not list Bluetooth: nothing is known.
        var idle = MicrophoneSwitch()
        idle.apply(keptOnIPhone, isRecording: false, now: now)
        XCTAssertFalse(idle.isOffered)
    }

    func testSwitchGoesWithTheHeadset() {
        let now = Date()
        var state = MicrophoneSwitch()
        state.apply(reading(input: .bluetoothHFP), isRecording: true, now: now)
        XCTAssertTrue(state.isOffered)
        // AirPods back in the case: Bluetooth is allowed and lists nothing.
        state.apply(reading(ports: [.builtInMic], headset: nil), isRecording: true, now: now + 30)
        XCTAssertFalse(state.isOffered)
        XCTAssertNil(state.headsetTitle)
        XCTAssertEqual(state.selected, .builtInOnly)
    }

    func testTappedPositionIsLitAtOnceAndTheSwitchStaysWhileTheRouteIsRebuilt() {
        let start = Date()
        var state = MicrophoneSwitch()
        state.apply(reading(preference: .builtInOnly, bluetoothAllowed: false, input: .builtInMic,
                            ports: [.builtInMic], headset: nil), isRecording: true, now: start)
        XCTAssertTrue(state.isOffered)
        XCTAssertEqual(state.selected, .builtInOnly)
        XCTAssertNil(state.headsetTitle)

        state.tapped(.bluetoothWhenConnected, at: start)
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)
        // Bluetooth is allowed now, but iOS lists no headset yet and has no route.
        state.apply(reading(input: nil, ports: [.builtInMic], headset: nil),
                    isRecording: true, now: start + 0.5)
        XCTAssertTrue(state.isOffered)
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)

        state.apply(reading(input: .bluetoothHFP), isRecording: true, now: start + 1)
        XCTAssertTrue(state.isOffered)
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)
        XCTAssertNil(state.pending)
        XCTAssertEqual(state.headsetTitle, "AirPods Pro")
    }

    func testTappedHeadsetThatNeverRecordsGoesBackToTheMicrophoneThatDoes() {
        let start = Date()
        var state = MicrophoneSwitch()
        state.apply(reading(), isRecording: true, now: start)
        state.tapped(.bluetoothWhenConnected, at: start)
        state.apply(reading(), isRecording: true, now: start + 1)
        XCTAssertEqual(state.selected, .bluetoothWhenConnected)

        state.apply(reading(), isRecording: true, now: start + MicrophoneSwitch.settleSeconds + 0.1)
        XCTAssertEqual(state.selected, .builtInOnly)
        XCTAssertTrue(state.isOffered)
        XCTAssertNil(state.settlesAt)

        // Tapped with no headset anywhere: the switch goes once that is certain.
        var alone = MicrophoneSwitch()
        alone.apply(reading(preference: .builtInOnly, bluetoothAllowed: false, input: .builtInMic,
                            ports: [.builtInMic], headset: nil), isRecording: true, now: start)
        alone.tapped(.bluetoothWhenConnected, at: start)
        let nothing = reading(ports: [.builtInMic], headset: nil)
        alone.apply(nothing, isRecording: true, now: start + 1)
        XCTAssertTrue(alone.isOffered)
        alone.apply(nothing, isRecording: true, now: start + MicrophoneSwitch.settleSeconds + 2)
        XCTAssertFalse(alone.isOffered)
    }

    func testHeadsetNameLosesItsOwner() {
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("AirPods Pro von Mikhail"), "AirPods Pro")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("Mikhail’s AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("Chris’ AirPods Max"), "AirPods Max")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("AirPods Pro (Михаил)"), "AirPods Pro")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("AirPods Pro de Ana María"), "AirPods Pro")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("WH-1000XM4"), "WH-1000XM4")
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("Jabra Elite 75t"), "Jabra Elite 75t")
        // Nothing is cut down to an empty name.
        XCTAssertEqual(MicrophoneSwitch.shortHeadsetName("(Михаил)"), "(Михаил)")
        XCTAssertNil(MicrophoneSwitch.shortHeadsetName("  "))
    }

    func testHeadsetSymbol() {
        XCTAssertEqual(MicrophoneSwitch.headsetSymbol(for: "AirPods Pro von Mikhail"), "airpodspro")
        XCTAssertEqual(MicrophoneSwitch.headsetSymbol(for: "Mikhail’s AirPods Max"), "airpodsmax")
        XCTAssertEqual(MicrophoneSwitch.headsetSymbol(for: "AirPods"), "airpods")
        XCTAssertEqual(MicrophoneSwitch.headsetSymbol(for: "WH-1000XM4"), "headphones")
        XCTAssertEqual(MicrophoneSwitch.headsetSymbol(for: nil), "headphones")
    }

    func testPreferredInputIsNamedAgainOnlyWhenTheUserInsists() {
        XCTAssertTrue(RecordingAudioSession.needsPreferredInput(
            preferred: "iphone", target: "airpods", routed: "iphone", insist: false))
        XCTAssertTrue(RecordingAudioSession.needsPreferredInput(
            preferred: "iphone", target: nil, routed: "iphone", insist: false))
        // AirPods are the preferred input already, the iPhone mic records.
        XCTAssertFalse(RecordingAudioSession.needsPreferredInput(
            preferred: "airpods", target: "airpods", routed: "iphone", insist: false))
        XCTAssertTrue(RecordingAudioSession.needsPreferredInput(
            preferred: "airpods", target: "airpods", routed: "iphone", insist: true))
        XCTAssertFalse(RecordingAudioSession.needsPreferredInput(
            preferred: "airpods", target: "airpods", routed: "airpods", insist: true))
        XCTAssertFalse(RecordingAudioSession.needsPreferredInput(
            preferred: nil, target: nil, routed: "iphone", insist: true))
    }

    func testRefusedHeadsetStartFallsBackToBuiltInMicOnlyForAHeadsetInput() {
        XCTAssertTrue(RecordingAudioSession.shouldStartOnBuiltInMic(
            preference: .bluetoothWhenConnected, input: .bluetoothHFP))
        XCTAssertTrue(RecordingAudioSession.shouldStartOnBuiltInMic(
            preference: .bluetoothWhenConnected, input: .headsetMic))
        // A refusal on the iPhone mic itself has nothing to fall back to.
        XCTAssertFalse(RecordingAudioSession.shouldStartOnBuiltInMic(
            preference: .bluetoothWhenConnected, input: .builtInMic))
        XCTAssertFalse(RecordingAudioSession.shouldStartOnBuiltInMic(
            preference: .bluetoothWhenConnected, input: nil))
        XCTAssertFalse(RecordingAudioSession.shouldStartOnBuiltInMic(
            preference: .builtInOnly, input: .bluetoothHFP))
    }

    func testRecorderStalledWhenItsTimeBarelyMoves() {
        XCTAssertTrue(RecordingAudioSession.recorderStalled(timeBefore: 4, timeAfter: 4, waited: 1.5))
        XCTAssertTrue(RecordingAudioSession.recorderStalled(timeBefore: 4, timeAfter: 4.4, waited: 1.5))
        XCTAssertFalse(RecordingAudioSession.recorderStalled(timeBefore: 4, timeAfter: 5.4, waited: 1.5))
    }

    func testVoiceProcessingPlanKeepsMicChoice() {
        for preference in RecordingMicrophonePreference.allCases {
            let plain = RecordingAudioSession.plan(for: preference)
            let processed = RecordingAudioSession.plan(for: preference, voiceProcessing: true)
            // .measurement turns voice processing off; the trial needs a voice mode.
            XCTAssertEqual(plain.mode, .measurement)
            XCTAssertEqual(processed.mode, .videoChat)
            XCTAssertEqual(processed.category, .playAndRecord)
            XCTAssertEqual(processed.options, plain.options)
            XCTAssertEqual(processed.pinBuiltInMic, plain.pinBuiltInMic)
        }
    }

    func testVoiceIsolationIsOffByDefaultAndRoundTrips() throws {
        let suite = "wimm.tests.voice-isolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(RecordingVoiceIsolationSetting.isEnabled(defaults: defaults))
        RecordingVoiceIsolationSetting.set(true, defaults: defaults)
        XCTAssertTrue(RecordingVoiceIsolationSetting.isEnabled(defaults: defaults))
    }

    func testPreferenceDefaultsToBluetoothAndRoundTrips() throws {
        let suite = "wimm.tests.mic-preference.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(RecordingMicrophonePreference.load(from: defaults), .bluetoothWhenConnected)
        RecordingMicrophonePreference.builtInOnly.save(to: defaults)
        XCTAssertEqual(RecordingMicrophonePreference.load(from: defaults), .builtInOnly)
        defaults.set("garbage", forKey: RecordingMicrophonePreference.defaultsKey)
        XCTAssertEqual(RecordingMicrophonePreference.load(from: defaults), .bluetoothWhenConnected)
    }

    func testInputChangeSidecarValue() {
        let change = RecordingInputChange(offset: 12.345, name: "AirPods Pro",
                                          transport: AVAudioSession.Port.bluetoothHFP.rawValue,
                                          reason: "newDeviceAvailable")
        let value = change.sidecarValue
        XCTAssertEqual(value["offsetSeconds"] as? Double, 12.3)
        XCTAssertEqual(value["name"] as? String, "AirPods Pro")
        XCTAssertEqual(value["transport"] as? String, "BluetoothHFP")
        XCTAssertEqual(value["reason"] as? String, "newDeviceAvailable")
    }

    @MainActor
    func testStartCaptureRetryingSucceedsAfterTransientRefusalsWithFreshRecorders() async throws {
        var createdIDs: [Int] = []
        var cleanedIDs: [Int] = []
        var retriedAttempts: [Int] = []
        var sleptDelays: [TimeInterval] = []
        var nextID = 0

        let result = try await IOSAudioRecorder.startCaptureRetrying(
            sleep: { delay in sleptDelays.append(delay) },
            makeRecorder: {
                nextID += 1
                createdIDs.append(nextID)
                return nextID
            },
            start: { recorderID in recorderID >= 4 },
            cleanup: { recorderID in cleanedIDs.append(recorderID) },
            onRetry: { attempt in retriedAttempts.append(attempt) }
        )

        XCTAssertEqual(result?.recorder, 4)
        XCTAssertEqual(result?.attempts, 4)
        XCTAssertEqual(createdIDs, [1, 2, 3, 4])
        XCTAssertEqual(cleanedIDs, [1, 2, 3])
        XCTAssertEqual(retriedAttempts, [1, 2, 3])
        XCTAssertEqual(sleptDelays, [0.25, 0.25, 0.25])
    }

    @MainActor
    func testStartCaptureRetryingReturnsNilAfterExhausting3SecondWindow() async throws {
        var createdIDs: [Int] = []
        var cleanedIDs: [Int] = []
        var sleptDelays: [TimeInterval] = []
        var nextID = 0

        let result = try await IOSAudioRecorder.startCaptureRetrying(
            sleep: { delay in sleptDelays.append(delay) },
            makeRecorder: {
                nextID += 1
                createdIDs.append(nextID)
                return nextID
            },
            start: { _ in false },
            cleanup: { recorderID in cleanedIDs.append(recorderID) }
        )

        XCTAssertNil(result)
        XCTAssertEqual(createdIDs.count, 1 + IOSAudioRecorder.startRetryCount)
        XCTAssertEqual(cleanedIDs, createdIDs)
        XCTAssertEqual(sleptDelays.count, IOSAudioRecorder.startRetryCount)
        XCTAssertEqual(sleptDelays.reduce(0, +), 3.0, accuracy: 0.001)
    }

    @MainActor
    func testStartCaptureRetryingKeepsARefusedRecorderThatRuns() async throws {
        var createdIDs: [Int] = []
        var cleanedIDs: [Int] = []
        var keptAttempts: [Int] = []
        var nextID = 0

        let result = try await IOSAudioRecorder.startCaptureRetrying(
            sleep: { _ in },
            makeRecorder: {
                nextID += 1
                createdIDs.append(nextID)
                return nextID
            },
            start: { _ in false },
            isRunning: { _ in true },
            cleanup: { recorderID in cleanedIDs.append(recorderID) },
            onStartedDespiteRefusal: { keptAttempts.append($0) }
        )

        XCTAssertEqual(result?.recorder, 1)
        XCTAssertEqual(result?.attempts, 1)
        XCTAssertEqual(createdIDs, [1])
        XCTAssertEqual(cleanedIDs, [])
        XCTAssertEqual(keptAttempts, [1])
    }

    @MainActor
    func testStartCaptureRetryingKeepsARefusedRecorderThatStartsDuringTheWait() async throws {
        var createdIDs: [Int] = []
        var cleanedIDs: [Int] = []
        var waits = 0
        var nextID = 0

        let result = try await IOSAudioRecorder.startCaptureRetrying(
            sleep: { _ in waits += 1 },
            makeRecorder: {
                nextID += 1
                createdIDs.append(nextID)
                return nextID
            },
            start: { _ in false },
            // Recorder 2 begins delivering only after the wait that follows it.
            isRunning: { recorderID in recorderID == 2 && waits >= 2 },
            cleanup: { recorderID in cleanedIDs.append(recorderID) }
        )

        XCTAssertEqual(result?.recorder, 2)
        XCTAssertEqual(result?.attempts, 2)
        XCTAssertEqual(createdIDs, [1, 2])
        XCTAssertEqual(cleanedIDs, [1])
    }

    @MainActor
    func testStartCaptureRetryingStopsImmediatelyOnCancellation() async throws {
        var createdIDs: [Int] = []
        var cleanedIDs: [Int] = []
        var nextID = 0

        let result = try await IOSAudioRecorder.startCaptureRetrying(
            sleep: { _ in throw CancellationError() },
            makeRecorder: {
                nextID += 1
                createdIDs.append(nextID)
                return nextID
            },
            start: { _ in false },
            cleanup: { recorderID in cleanedIDs.append(recorderID) }
        )

        XCTAssertNil(result)
        XCTAssertEqual(createdIDs, [1])
        XCTAssertEqual(cleanedIDs, [1])
    }
}
