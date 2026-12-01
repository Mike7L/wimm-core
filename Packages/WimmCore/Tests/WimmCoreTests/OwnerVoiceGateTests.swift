import XCTest
@testable import WimmInfrastructure

final class OwnerVoiceGateTests: XCTestCase {
    private func chunk(seconds: Double, value: Float, sampleRate: Double = 16_000) -> [Float] {
        [Float](repeating: value, count: Int((seconds * sampleRate).rounded()))
    }

    func testSilenceEmitsNoWindows() {
        var tracker = OwnerVoiceWindowTracker()
        for _ in 0..<40 {
            let window = tracker.feed(samples16k: chunk(seconds: 0.1, value: 0), rms: 0.0005, seconds: 0.1, vadSpeech: false)
            XCTAssertNil(window)
        }
    }

    func testNonSpeechNoiseWithActiveVADEmitsNoWindows() {
        var tracker = OwnerVoiceWindowTracker()
        // Loud keyboard/fan noise above quietRMS, but Silero VAD reports non-speech.
        for _ in 0..<30 {
            let window = tracker.feed(samples16k: chunk(seconds: 0.1, value: 0.05), rms: 0.05, seconds: 0.1, vadSpeech: false)
            XCTAssertNil(window)
        }
        // Pause after non-speech noise still emits nothing.
        for _ in 0..<6 {
            let window = tracker.feed(samples16k: chunk(seconds: 0.1, value: 0), rms: 0.0001, seconds: 0.1, vadSpeech: false)
            XCTAssertNil(window)
        }
    }

    func testContinuousSpeechEmitsInitialAndSlidingTailWindows() {
        var tracker = OwnerVoiceWindowTracker()
        var emitted: [[Float]] = []

        // First 1.1 s: below minWindowSeconds (1.2 s), nothing emitted yet.
        for i in 0..<11 {
            let w = tracker.feed(samples16k: chunk(seconds: 0.1, value: Float(i + 1)), rms: 0.05, seconds: 0.1, vadSpeech: true)
            if let w { emitted.append(w) }
        }
        XCTAssertTrue(emitted.isEmpty)

        // Reaching 1.2 s triggers the first window (19,200 samples).
        if let w = tracker.feed(samples16k: chunk(seconds: 0.1, value: 12), rms: 0.05, seconds: 0.1, vadSpeech: true) {
            emitted.append(w)
        }
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].count, 19_200)

        // Another 2.4 s of speech (tagged with value 99) should trigger sliding rechecks every 0.8 s,
        // and by the end the sliding 2.4 s window holds ONLY the new speaker's samples (99).
        for _ in 0..<24 {
            if let w = tracker.feed(samples16k: chunk(seconds: 0.1, value: 99), rms: 0.05, seconds: 0.1, vadSpeech: true) {
                emitted.append(w)
            }
        }
        XCTAssertEqual(emitted.count, 4) // 1.2 s, 2.0 s, 2.8 s, 3.6 s
        XCTAssertEqual(emitted.last?.count, 38_400) // capped at maxWindowSeconds (2.4 s)
        XCTAssertEqual(emitted.last?.first, 99)
        XCTAssertEqual(emitted.last?.last, 99)
    }

    func testShortUtteranceIsCheckedOnPauseAndTinyClickIsIgnored() {
        var tracker = OwnerVoiceWindowTracker()

        // 0.3 s transient click: below shortUtteranceMinSeconds (0.75 s).
        for _ in 0..<3 {
            XCTAssertNil(tracker.feed(samples16k: chunk(seconds: 0.1, value: 0.1), rms: 0.05, seconds: 0.1, vadSpeech: nil))
        }
        for _ in 0..<6 {
            XCTAssertNil(tracker.feed(samples16k: chunk(seconds: 0.1, value: 0), rms: 0.0001, seconds: 0.1, vadSpeech: nil))
        }

        // 0.9 s short phrase (e.g. "Алёна, да"): below 1.2 s mid-speech, emitted on 0.5 s pause.
        for _ in 0..<9 {
            XCTAssertNil(tracker.feed(samples16k: chunk(seconds: 0.1, value: 0.2), rms: 0.05, seconds: 0.1, vadSpeech: true))
        }
        var flushed: [Float]?
        for _ in 0..<5 {
            if let w = tracker.feed(samples16k: chunk(seconds: 0.1, value: 0), rms: 0.0001, seconds: 0.1, vadSpeech: false) {
                flushed = w
            }
        }
        XCTAssertEqual(flushed?.count, 14_400)
        // Subsequent silence does not re-emit the same utterance.
        XCTAssertNil(tracker.feed(samples16k: chunk(seconds: 0.1, value: 0), rms: 0.0001, seconds: 0.1, vadSpeech: false))
    }

    func testResetBumpsGenerationAndDropsBufferedAudio() {
        var tracker = OwnerVoiceWindowTracker()
        let initialGeneration = tracker.generation
        for _ in 0..<10 {
            _ = tracker.feed(samples16k: chunk(seconds: 0.1, value: 0.2), rms: 0.05, seconds: 0.1, vadSpeech: nil)
        }
        tracker.reset()
        XCTAssertEqual(tracker.generation, initialGeneration + 1)
        // Only 0.2 s after reset should not emit a 1.2 s window.
        for _ in 0..<2 {
            XCTAssertNil(tracker.feed(samples16k: chunk(seconds: 0.1, value: 0.2), rms: 0.05, seconds: 0.1, vadSpeech: nil))
        }
    }

    func testPolicyPersistenceAndAvailabilityWithoutProfile() {
        let suite = "OwnerVoiceGateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(OwnerVoiceGatePolicy.storedEnabled(defaults))
        OwnerVoiceGatePolicy.saveEnabled(true, to: defaults)
        XCTAssertTrue(OwnerVoiceGatePolicy.storedEnabled(defaults))
        XCTAssertTrue(defaults.bool(forKey: DefaultsKey.captureOwnerVoiceOnly))
        OwnerVoiceGatePolicy.saveEnabled(false, to: defaults)
        XCTAssertFalse(OwnerVoiceGatePolicy.storedEnabled(defaults))

        // In test mode no owner.json is installed in the temp library.
        XCTAssertEqual(OwnerVoiceVerifier.availability(profile: nil), .missingProfile)
        XCTAssertFalse(OwnerVoiceAvailability.missingProfile.isReady)
        XCTAssertNotNil(OwnerVoiceAvailability.missingProfile.unavailableMessage)
        XCTAssertNil(OwnerVoiceAvailability.ready.unavailableMessage)
    }

    func testCosineSimilarityAndSilenceSplitterSeedAfterSpeech() {
        XCTAssertEqual(OwnerVoiceVerifier.cosineSimilarity([1, 0], [1, 0]), 1.0, accuracy: 0.0001)
        XCTAssertEqual(OwnerVoiceVerifier.cosineSimilarity([1, 0], [0, 1]), 0.0, accuracy: 0.0001)
        XCTAssertTrue(OwnerVoiceVerifier.cosineSimilarity([], []).isNaN)

        var policy = SilenceSplitPolicy()
        policy.closeAfterSeconds = 2.0
        var splitter = SilenceSplitter(policy: policy)
        // A short phrase finished with 0.5 s of trailing silence inside pre-roll:
        splitter.seedAfterSpeech(trailingQuiet: 0.5)
        XCTAssertFalse(splitter.feed(rms: 0.0001, seconds: 1.0)) // total quiet 1.5 s < 2.0 s
        XCTAssertTrue(splitter.feed(rms: 0.0001, seconds: 0.5))  // total quiet 2.0 s -> sends!
    }
}
