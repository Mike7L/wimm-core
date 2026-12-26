import XCTest
@preconcurrency import AVFoundation
@testable import WimmStudio
@testable import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

@MainActor
final class OwnerVoiceCaptureTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    private func recordingFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: FileStore.recordingsDirectory(),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []).filter { FileStore.isAudioFile($0) }
    }

    private func cleanRecordings() {
        let dir = FileStore.recordingsDirectory()
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func fastPolicy() -> OwnerVoiceGatePolicy {
        var policy = OwnerVoiceGatePolicy()
        policy.minWindowSeconds = 0.2
        policy.shortUtteranceMinSeconds = 0.1
        policy.maxWindowSeconds = 0.6
        policy.recheckStrideSeconds = 0.2
        policy.pauseResetSeconds = 0.2
        policy.preRollSeconds = 1.0
        return policy
    }

    func testNonOwnerSpeechCreatesNoLibraryNoteAndNeverStartsLiveOrVik() async {
        cleanRecordings()
        defer { cleanRecordings() }

        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Эй Алёна, ответь")
        let scorer = ScriptedOwnerScorer(decisions: [false, false, false])

        let capture = CaptureSession(
            sourceFactory: { mic },
            liveFactory: { live },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { .ready },
            ownerGatePolicy: fastPolicy()
        )
        var savedNotes: [URL] = []
        capture.onNoteSaved = { savedNotes.append($0) }
        defer { capture.finishForTermination() }

        XCTAssertTrue(capture.setOwnerVoiceOnly(true))
        await capture.start()
        XCTAssertEqual(capture.phase, .recording)
        XCTAssertTrue(capture.isWaitingForOwner)
        XCTAssertEqual(capture.ownerVoiceStatus, .waitingForOwner)
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(recordingFiles().isEmpty)

        // Feed loud non-owner speech (0.5 s).
        mic.emit(seconds: 0.5, amplitude: 0.08)
        await waitUntil { capture.ownerVoiceStatus == .ignoringOtherVoice }

        XCTAssertTrue(capture.isWaitingForOwner)
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(capture.liveText.isEmpty)
        let prepares = await live.prepareCount
        XCTAssertEqual(prepares, 0, "Live ASR must not run for ignored non-owner speech")
        XCTAssertTrue(recordingFiles().isEmpty, "No file may be created in Recordings/ for non-owner speech")

        await capture.stop()
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(capture.ownerVoiceStatus, .off)
        XCTAssertTrue(savedNotes.isEmpty)
        XCTAssertTrue(recordingFiles().isEmpty)
    }

    func testOwnerSpeechOpensNoteWithPreRollAndRolloverReturnsToStandby() async throws {
        cleanRecordings()
        defer { cleanRecordings() }

        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Моя заметка")
        // First check: stranger (false). Second check: owner (true).
        let scorer = ScriptedOwnerScorer(decisions: [false, true])

        let capture = CaptureSession(
            sourceFactory: { mic },
            liveFactory: { live },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { .ready },
            ownerGatePolicy: fastPolicy()
        )
        var savedNotes: [URL] = []
        capture.onNoteSaved = { savedNotes.append($0) }
        defer { capture.finishForTermination() }

        XCTAssertTrue(capture.setOwnerVoiceOnly(true))
        await capture.start()
        XCTAssertTrue(capture.isWaitingForOwner)

        // Stranger talks first -> ignored.
        mic.emit(seconds: 0.25, amplitude: 0.08)
        await waitUntil { capture.ownerVoiceStatus == .ignoringOtherVoice }
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(recordingFiles().isEmpty)

        // Owner speaks -> matched! Note opens and flushes pre-roll into AAC + live ASR.
        mic.emit(seconds: 0.25, amplitude: 0.08)
        await waitUntil { capture.recordingURL != nil }

        let ownerNote = try XCTUnwrap(capture.recordingURL)
        XCTAssertEqual(capture.ownerMatchedFile, ownerNote)
        XCTAssertEqual(capture.ownerVoiceStatus, .ownerConfirmed)
        XCTAssertFalse(capture.isWaitingForOwner)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerNote.path))
        await waitUntil { capture.liveText == "Моя заметка" }
        let receivedSamples = await live.totalSamples
        XCTAssertGreaterThan(receivedSamples, 0, "Pre-roll audio must be flushed into live ASR")

        // Sending the owner note saves it and returns capture to standby without creating an empty next note.
        await capture.send()
        XCTAssertEqual(capture.phase, .recording)
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(capture.isWaitingForOwner)
        XCTAssertEqual(capture.ownerVoiceStatus, .waitingForOwner)
        XCTAssertTrue(savedNotes.contains(ownerNote))
        XCTAssertEqual(recordingFiles().map(\.lastPathComponent), [ownerNote.lastPathComponent])

        // Stopping while in standby leaves only the one saved owner note.
        await capture.stop()
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(recordingFiles().map(\.lastPathComponent), [ownerNote.lastPathComponent])
    }

    func testCommandedStartNeverWaitsForALoadingVoiceModel() async throws {
        cleanRecordings()
        defer { cleanRecordings() }

        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Сразу")
        let scorer = SlowOwnerScorer()
        let capture = CaptureSession(
            sourceFactory: { mic },
            liveFactory: { live },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { .ready },
            ownerGatePolicy: fastPolicy()
        )
        capture.ownerPrepareWait = .milliseconds(50)
        defer { capture.finishForTermination() }

        XCTAssertTrue(capture.setOwnerVoiceOnly(true))
        let started = ContinuousClock.now
        await capture.start()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "start waited for the voice model")
        XCTAssertEqual(capture.phase, .recording)
        let note = try XCTUnwrap(capture.recordingURL, "the pressed button must open a note at once")
        XCTAssertNotEqual(capture.ownerMatchedFile, note)
        XCTAssertTrue(FileManager.default.fileExists(atPath: note.path))
        XCTAssertFalse(capture.isWaitingForOwner)

        // The next note goes through the voice check again.
        await capture.send()
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(capture.isWaitingForOwner)
        await capture.stop()
    }

    func testTurningTheModeOnWarmsTheVoiceModelOnce() async {
        let scorer = ScriptedOwnerScorer(decisions: [true])
        let capture = CaptureSession(
            sourceFactory: { ScriptedMicrophone() },
            liveFactory: { CountingLiveASR(text: "") },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { .ready },
            ownerGatePolicy: fastPolicy()
        )
        defer { capture.finishForTermination() }

        XCTAssertNil(capture.warmOwnerVoice(), "mode off: nothing to warm")
        XCTAssertTrue(capture.setOwnerVoiceOnly(true))
        await capture.warmOwnerVoice()?.value
        let prepares = await scorer.prepareCount
        XCTAssertEqual(prepares, 1)
    }

    /// The launch does not check on the main thread whether the model is there; a warm-up that finds none is no warm-up.
    func testAVoiceModelThatIsNotThereIsLookedForAgain() async throws {
        let suite = "wimm.owner-voice-warmup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        OwnerVoiceGatePolicy.saveEnabled(true, to: defaults)
        let scorer = ScriptedOwnerScorer(decisions: [], readiness: .missingModels)
        var checks = 0
        let capture = CaptureSession(
            deviceSourceFactory: { _ in ScriptedMicrophone() },
            liveFactory: { CountingLiveASR(text: "") },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { checks += 1; return .missingModels },
            ownerGatePolicy: fastPolicy(),
            availableInputsProvider: { [] },
            systemDefaultUIDProvider: { nil },
            preferences: defaults
        )
        for _ in 0..<2 { await capture.warmOwnerVoice()?.value }
        let prepares = await scorer.prepareCount
        XCTAssertEqual(prepares, 2)
        XCTAssertEqual(checks, 0)
    }

    func testEnablingMidRecordingNeverDeletesAlreadyOpenNoteAndDisablingWhileWaitingOpensNote() async throws {
        cleanRecordings()
        defer { cleanRecordings() }

        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Обычная заметка")
        let scorer = ScriptedOwnerScorer(decisions: [false])

        let capture = CaptureSession(
            sourceFactory: { mic },
            liveFactory: { live },
            ownerScorerFactory: { scorer },
            ownerAvailabilityProvider: { .ready },
            ownerGatePolicy: fastPolicy()
        )
        defer { capture.finishForTermination() }

        // Start in normal mode -> note A is already open.
        await capture.start()
        let firstNote = try XCTUnwrap(capture.recordingURL)
        XCTAssertFalse(capture.ownerVoiceOnly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstNote.path))

        // Enabling owner-only mid-recording keeps note A intact.
        XCTAssertTrue(capture.setOwnerVoiceOnly(true))
        XCTAssertEqual(capture.recordingURL, firstNote)
        XCTAssertEqual(capture.ownerVoiceStatus, .ownerConfirmed)

        // Once note A is sent, capture enters owner standby with no note B created.
        await capture.send()
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(capture.isWaitingForOwner)
        XCTAssertEqual(recordingFiles().map(\.lastPathComponent), [firstNote.lastPathComponent])

        // Disabling owner-only while waiting opens a normal note immediately.
        XCTAssertTrue(capture.setOwnerVoiceOnly(false))
        XCTAssertNotNil(capture.recordingURL)
        XCTAssertNotEqual(capture.recordingURL, firstNote)
        XCTAssertEqual(capture.ownerVoiceStatus, .off)
        XCTAssertFalse(capture.isWaitingForOwner)

        await capture.stop()
    }

    func testUnavailableProfileRefusesToEnableAndFailsClosedOnStart() async {
        cleanRecordings()
        defer { cleanRecordings() }

        let suite = "wimm.owner-voice-unavailable.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let mic = ScriptedMicrophone()
        let capture = CaptureSession(
            deviceSourceFactory: { _ in mic },
            liveFactory: { CountingLiveASR(text: "") },
            ownerScorerFactory: { ScriptedOwnerScorer(decisions: []) },
            ownerAvailabilityProvider: { .missingProfile },
            ownerGatePolicy: fastPolicy(),
            availableInputsProvider: { [] },
            systemDefaultUIDProvider: { nil },
            preferences: defaults
        )

        XCTAssertFalse(capture.setOwnerVoiceOnly(true))
        XCTAssertFalse(capture.ownerVoiceOnly)
        XCTAssertNotNil(capture.errorMessage)

        // If ownerVoiceOnly was persisted earlier and profile later disappeared, start() fails closed.
        OwnerVoiceGatePolicy.saveEnabled(true, to: defaults)
        let persisted = CaptureSession(
            deviceSourceFactory: { _ in mic },
            liveFactory: { CountingLiveASR(text: "") },
            ownerScorerFactory: { ScriptedOwnerScorer(decisions: []) },
            ownerAvailabilityProvider: { .missingProfile },
            ownerGatePolicy: fastPolicy(),
            availableInputsProvider: { [] },
            systemDefaultUIDProvider: { nil },
            preferences: defaults
        )
        XCTAssertTrue(persisted.ownerVoiceOnly)
        await persisted.start()
        XCTAssertEqual(persisted.phase, .idle)
        XCTAssertNil(persisted.recordingURL)
        XCTAssertNotNil(persisted.errorMessage)
        XCTAssertTrue(recordingFiles().isEmpty)
    }

    func testHUDMicIconOwnerVoiceTooltips() {
        let onTip = HUDMicIcon.ownerVoiceTooltip(isOn: true, availability: .ready)
        XCTAssertTrue(onTip.contains("включён"))
        let offTip = HUDMicIcon.ownerVoiceTooltip(isOn: false, availability: .ready)
        XCTAssertTrue(offTip.contains("все голоса"))
        let missingTip = HUDMicIcon.ownerVoiceTooltip(isOn: false, availability: .missingProfile)
        XCTAssertTrue(missingTip.contains("недоступно"))
    }
}

private final class ScriptedMicrophone: LiveAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: LiveAudioBufferHandler?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    func requestAccess() async throws {}

    func start(
        bufferHandler: @escaping LiveAudioBufferHandler,
        completionHandler _: @escaping LiveAudioCompletionHandler
    ) throws -> AVAudioFormat {
        lock.lock()
        handler = bufferHandler
        lock.unlock()
        return format
    }

    func emit(seconds: Double, amplitude: Float) {
        lock.lock()
        let currentHandler = handler
        lock.unlock()
        guard let currentHandler else { return }
        let chunkFrames = 800 // 50 ms at 16 kHz
        let chunks = max(1, Int((seconds / 0.05).rounded()))
        for _ in 0..<chunks {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else { continue }
            buffer.frameLength = AVAudioFrameCount(chunkFrames)
            if let data = buffer.floatChannelData?[0] {
                for i in 0..<chunkFrames { data[i] = amplitude }
            }
            currentHandler(buffer)
        }
    }

    func stop() {
        lock.lock()
        handler = nil
        lock.unlock()
    }
}

private actor CountingLiveASR: CaptureLiveTranscribing {
    let text: String
    var prepareCount = 0
    var totalSamples = 0

    init(text: String) { self.text = text }

    func prepare() async throws { prepareCount += 1 }
    func append(_ samples: [Float]) async { totalSamples += samples.count }
    func refresh() async throws -> String? { text }
    func finish() async throws -> String { text }
}

private actor ScriptedOwnerScorer: OwnerVoiceScoring {
    private var decisions: [Bool]
    private var index = 0

    private let readiness: OwnerVoiceAvailability

    init(decisions: [Bool], readiness: OwnerVoiceAvailability = .ready) {
        self.decisions = decisions
        self.readiness = readiness
    }

    private(set) var prepareCount = 0

    func prepare() async throws -> OwnerVoiceAvailability {
        prepareCount += 1
        return readiness
    }

    func score(samples16k _: [Float]) async throws -> OwnerVoiceCheckResult? {
        let isOwner = index < decisions.count ? decisions[index] : (decisions.last ?? false)
        index += 1
        return OwnerVoiceCheckResult(
            isOwner: isOwner,
            score: isOwner ? 0.72 : 0.18,
            threshold: 0.5,
            profileID: "test-profile"
        )
    }
}

/// A voice model stuck behind another model's warm-up.
private struct SlowOwnerScorer: OwnerVoiceScoring {
    func prepare() async throws -> OwnerVoiceAvailability {
        try await Task.sleep(for: .seconds(30))
        return .ready
    }

    func score(samples16k _: [Float]) async throws -> OwnerVoiceCheckResult? { nil }
}

/// Wake standby: the microphone open in memory while nothing is recording.
@MainActor
final class WakeStandbyCaptureTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    private func recordingFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: FileStore.recordingsDirectory(), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []).filter { FileStore.isAudioFile($0) }
    }

    private func cleanRecordings() {
        let dir = FileStore.recordingsDirectory()
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func fastPolicy() -> OwnerVoiceGatePolicy {
        var policy = OwnerVoiceGatePolicy()
        policy.minWindowSeconds = 0.2
        policy.shortUtteranceMinSeconds = 0.1
        policy.maxWindowSeconds = 0.6
        policy.recheckStrideSeconds = 0.2
        policy.pauseResetSeconds = 0.2
        policy.preRollSeconds = 1.0
        return policy
    }

    private func makeCapture(mic: ScriptedMicrophone, live: CountingLiveASR, heard: ScriptedWakeReader,
                             inputs: [AudioInputOption] = [builtIn, airPods]) -> CaptureSession {
        let capture = CaptureSession(
            deviceSourceFactory: { [weak self] uid in
                self?.openedInputs.append(uid)
                return mic
            },
            liveFactory: { live },
            wakeGatePolicy: fastPolicy(), wakeReader: { _ in await heard.next() },
            availableInputsProvider: { inputs },
            systemDefaultUIDProvider: { "airpods" })
        return capture
    }

    /// The device each opened microphone was bound to (nil = system default).
    private var openedInputs: [String?] = []
    private static let builtIn = AudioInputOption(uid: "builtin", name: "MacBook Microphone", transport: "builtIn")
    private static let airPods = AudioInputOption(uid: "airpods", name: "AirPods", transport: "bluetooth")

    func testStandbyListensOnlyThroughTheBuiltInMicrophone() async throws {
        cleanRecordings()
        defer { cleanRecordings() }
        let mic = ScriptedMicrophone()
        let heard = ScriptedWakeReader(["Алёна"])
        let capture = makeCapture(mic: mic, live: CountingLiveASR(text: "Алёна"), heard: heard)
        defer { capture.finishForTermination() }

        // Recording follows the system default (AirPods); the standby still binds the built-in microphone.
        capture.setWakeStandby(heardName)
        await waitUntil { capture.isAwaitingWake }
        XCTAssertEqual(openedInputs, ["builtin"])
        mic.emit(seconds: 0.25, amplitude: 0.08)
        await waitUntil { capture.phase == .recording }
        XCTAssertEqual(openedInputs, ["builtin"], "The name's note keeps the microphone that heard it")
        await capture.stop()

        let headless = makeCapture(mic: mic, live: CountingLiveASR(text: ""), heard: heard, inputs: [Self.airPods])
        defer { headless.finishForTermination() }
        openedInputs = []
        headless.setWakeStandby(heardName)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(headless.isAwaitingWake, "No built-in microphone: no standby, never a headset")
        XCTAssertTrue(openedInputs.isEmpty)
    }

    private let heardName: @MainActor (String) -> Bool = { $0.contains("Алёна") }

    func testOtherSpeechSavesNothingAndTheNameOpensOneNoteFromPreRoll() async throws {
        cleanRecordings()
        defer { cleanRecordings() }
        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Алёна, который час")
        let heard = ScriptedWakeReader(["просто разговор", "Алёна, который"])
        let capture = makeCapture(mic: mic, live: live, heard: heard)
        var saved: [URL] = [], closing = 0
        capture.onNoteSaved = { saved.append($0) }
        capture.onWakeNoteClosing = { closing += 1 }
        defer { capture.finishForTermination() }

        capture.setWakeStandby(heardName)
        await waitUntil { capture.isAwaitingWake }
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertFalse(capture.isRecording)

        mic.emit(seconds: 0.25, amplitude: 0.08)
        for _ in 0..<200 {
            if await heard.reads == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let firstReads = await heard.reads
        XCTAssertEqual(firstReads, 1)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.recordingURL)
        XCTAssertTrue(recordingFiles().isEmpty, "Speech without the name never reaches Recordings/")
        let prepares = await live.prepareCount
        XCTAssertEqual(prepares, 0, "No live ASR session in standby")

        let revision = capture.actionRevision
        mic.emit(seconds: 0.25, amplitude: 0.08)
        await waitUntil { capture.phase == .recording }
        let note = try XCTUnwrap(capture.recordingURL)
        XCTAssertTrue(capture.openedByWake)
        XCTAssertFalse(capture.isAwaitingWake)
        XCTAssertNotEqual(capture.actionRevision, revision)
        await waitUntil { capture.liveText == "Алёна, который час" }
        let samples = await live.totalSamples
        XCTAssertGreaterThan(samples, 0, "The pre-roll with the name reaches the note")

        // The repeated wish never disturbs an open note.
        capture.setWakeStandby(heardName)
        XCTAssertEqual(capture.recordingURL, note)

        // Silence or Send ends the one note; recording is off again, not rolled over.
        await capture.send()
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(closing, 1)
        XCTAssertTrue(saved.contains(note))
        XCTAssertEqual(recordingFiles().map(\.lastPathComponent), [note.lastPathComponent])

        capture.setWakeStandby(heardName)
        await waitUntil { capture.isAwaitingWake }
        capture.setWakeStandby(nil)
        XCTAssertFalse(capture.isAwaitingWake)
        mic.emit(seconds: 0.25, amplitude: 0.08)
        XCTAssertEqual(recordingFiles().count, 1)
    }

    func testCommandedRecordingReplacesStandbyAndIsAnOrdinaryRecording() async throws {
        cleanRecordings()
        defer { cleanRecordings() }
        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Заметка")
        let heard = ScriptedWakeReader(["Алёна"])
        let capture = makeCapture(mic: mic, live: live, heard: heard)
        defer { capture.finishForTermination() }

        capture.setWakeStandby(heardName)
        await waitUntil { capture.isAwaitingWake }
        await capture.start()
        XCTAssertEqual(capture.phase, .recording)
        XCTAssertFalse(capture.isAwaitingWake)
        XCTAssertFalse(capture.openedByWake)
        let first = try XCTUnwrap(capture.recordingURL)
        mic.emit(seconds: 0.25, amplitude: 0.08)
        let reads = await heard.reads
        XCTAssertEqual(reads, 0, "A recording is read by live ASR, not by the standby reader")

        await capture.send()
        XCTAssertEqual(capture.phase, .recording, "An ordinary recording still rolls over")
        XCTAssertNotEqual(capture.recordingURL, first)
        await capture.stop()
        XCTAssertEqual(capture.phase, .idle)
    }

    func testSingleNoteStartEndsRecordingAtSend() async throws {
        cleanRecordings()
        defer { cleanRecordings() }
        let mic = ScriptedMicrophone()
        let capture = makeCapture(mic: mic, live: CountingLiveASR(text: "Который час"), heard: ScriptedWakeReader([]))
        defer { capture.finishForTermination() }

        await capture.startSingleNote()
        XCTAssertEqual(capture.phase, .recording)
        XCTAssertTrue(capture.openedByWake)
        await capture.send()
        XCTAssertEqual(capture.phase, .idle, "One note, then recording is off")
        XCTAssertEqual(recordingFiles().count, 1)
    }

    func testWakeNoteEndsAtItsTimeLimit() async throws {
        cleanRecordings()
        defer { cleanRecordings() }
        let mic = ScriptedMicrophone()
        let live = CountingLiveASR(text: "Алёна")
        let heard = ScriptedWakeReader(["Алёна"])
        let capture = makeCapture(mic: mic, live: live, heard: heard)
        capture.wakeNoteLimit = .milliseconds(150)
        defer { capture.finishForTermination() }

        capture.setWakeStandby(heardName)
        await waitUntil { capture.isAwaitingWake }
        mic.emit(seconds: 0.25, amplitude: 0.08)
        await waitUntil { capture.phase == .recording }
        await waitUntil { capture.phase == .idle }
        XCTAssertEqual(recordingFiles().count, 1)
    }
}

private actor ScriptedWakeReader {
    private var texts: [String]
    private(set) var reads = 0
    init(_ texts: [String]) { self.texts = texts }
    func next() -> String {
        reads += 1
        return texts.isEmpty ? "" : texts.removeFirst()
    }
}
