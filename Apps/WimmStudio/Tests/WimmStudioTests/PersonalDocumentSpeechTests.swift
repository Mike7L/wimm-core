import AVFoundation
import XCTest
import WimmDocumentUI
import WimmInfrastructure

@MainActor
final class PersonalDocumentSpeechTests: XCTestCase {
    private final class MockFallbackSynthesizer: PersonalDocumentSpeechSynthesizing {
        var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate
        var voiceIdentifier: String?
        private(set) var spokenTexts: [String] = []
        private(set) var recordedVoiceIdentifiers: [String?] = []
        private(set) var stopCount = 0
        var autoFinish = true
        var pendingFinish: (@MainActor () -> Void)?

        func speak(_ text: String, onFinish: @escaping @MainActor () -> Void) {
            spokenTexts.append(text)
            recordedVoiceIdentifiers.append(voiceIdentifier)
            if autoFinish {
                onFinish()
            } else {
                pendingFinish = onFinish
            }
        }

        func stop() {
            stopCount += 1
            pendingFinish = nil
        }
    }

    private actor CallCounter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    func testNeuralSpeechDefaultStepsIsFour() {
        XCTAssertEqual(NeuralSpeech.defaultSteps, 4)
    }

    func testUnsupportedOSFallsBackImmediatelyWithoutPrepare() async {
        let fallback = MockFallbackSynthesizer()
        let prepareCalls = CallCounter()
        let synthCalls = CallCounter()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { false },
            isReady: { _ in true },
            prepareNeural: { _ in await prepareCalls.increment() },
            synthesizeNeural: { _, _, _ in
                await synthCalls.increment()
                return [0.1, 0.2]
            }
        )

        var finished = false
        synth.speak("Привет, это тестовый абзац на русском языке.") { finished = true }

        XCTAssertTrue(finished)
        XCTAssertEqual(fallback.spokenTexts, ["Привет, это тестовый абзац на русском языке."])
        let p = await prepareCalls.count
        let s = await synthCalls.count
        XCTAssertEqual(p, 0)
        XCTAssertEqual(s, 0)
    }

    func testColdStartFallsBackImmediatelyAndTriggersSingleBackgroundPrepare() async {
        let fallback = MockFallbackSynthesizer()
        let prepareCalls = CallCounter()
        let synthCalls = CallCounter()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in false },
            prepareNeural: { _ in await prepareCalls.increment() },
            synthesizeNeural: { _, _, _ in
                await synthCalls.increment()
                return [0.1]
            }
        )

        let firstDone = expectation(description: "first paragraph finished")
        synth.speak("Первый русский абзац для проверки прогрева.") { firstDone.fulfill() }
        await fulfillment(of: [firstDone], timeout: 1)

        let secondDone = expectation(description: "second paragraph finished")
        synth.speak("Второй русский абзац пока модель ещё не готова.") { secondDone.fulfill() }
        await fulfillment(of: [secondDone], timeout: 1)

        // Allow utility background prepare task to run.
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(fallback.spokenTexts.count, 2)
        let p = await prepareCalls.count
        let s = await synthCalls.count
        XCTAssertEqual(p, 1)
        XCTAssertEqual(s, 0)
    }

    func testReadyNeuralSynthesizesAndAdvancesParagraphs() async {
        let fallback = MockFallbackSynthesizer()
        var synthesized: [(text: String, voice: String, speed: Float)] = []
        var playedSampleCounts: [Int] = []
        let finishedAll = expectation(description: "all paragraphs played")

        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            prepareNeural: { _ in XCTFail("prepare should not be called when already ready") },
            synthesizeNeural: { text, voice, speed in
                await MainActor.run {
                    synthesized.append((text, voice.name, speed))
                }
                return [0.25, -0.25, 0.5]
            },
            playSamples: { samples, onFinish in
                playedSampleCounts.append(samples.count)
                Task { @MainActor in
                    onFinish()
                    if playedSampleCounts.count == 2 {
                        finishedAll.fulfill()
                    }
                }
            }
        )

        let speech = PersonalDocumentSpeech(synthesizer: synth)
        let doc = PersonalDocument(text: """
        Первый абзац документа на русском языке.

        Второй абзац документа на русском языке.
        """)

        speech.startFromBeginning(in: doc)
        await fulfillment(of: [finishedAll], timeout: 2)
        // Let the last onFinish clear speakingBlockID.
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(fallback.spokenTexts.isEmpty)
        XCTAssertEqual(synthesized.map(\.text), [
            "Первый абзац документа на русском языке.",
            "Второй абзац документа на русском языке.",
        ])
        XCTAssertEqual(synthesized.map(\.voice), ["F4", "F4"])
        XCTAssertEqual(synthesized[0].speed, 1.05, accuracy: 0.01)
        XCTAssertEqual(playedSampleCounts, [3, 3])
        XCTAssertFalse(speech.isSpeaking)
    }

    func testNonRussianTextUsesFallback() async {
        let fallback = MockFallbackSynthesizer()
        let synthCalls = CallCounter()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                await synthCalls.increment()
                return [0.1]
            }
        )

        var finished = false
        synth.speak("This is a purely English paragraph for document playback.") { finished = true }

        XCTAssertTrue(finished)
        XCTAssertEqual(fallback.spokenTexts, ["This is a purely English paragraph for document playback."])
        let s = await synthCalls.count
        XCTAssertEqual(s, 0)
    }

    func testExplicitSystemVoiceUsesFallbackWithExactIdentifier() async {
        let fallback = MockFallbackSynthesizer()
        let synthCalls = CallCounter()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                await synthCalls.increment()
                return [0.1]
            }
        )
        synth.voiceIdentifier = "com.apple.voice.compact.ru-RU.Milena"

        var finished = false
        synth.speak("Русский текст с явно выбранным системным голосом.") { finished = true }

        XCTAssertTrue(finished)
        XCTAssertEqual(fallback.recordedVoiceIdentifiers, ["com.apple.voice.compact.ru-RU.Milena"])
        let s = await synthCalls.count
        XCTAssertEqual(s, 0)
    }

    func testExplicitNeuralVoiceStripsCustomIdentifierWhenFallingBack() async {
        let fallback = MockFallbackSynthesizer()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in false },
            prepareNeural: { _ in }
        )
        synth.voiceIdentifier = NeuralPersonalDocumentSpeechSynthesizer.neuralVoiceIdentifier

        let done = expectation(description: "fallback done")
        synth.speak("Русский текст при холодном старте нейросети.") { done.fulfill() }
        await fulfillment(of: [done], timeout: 1)

        XCTAssertEqual(fallback.recordedVoiceIdentifiers, [nil])
    }

    func testSynthesisErrorFallsBackGracefully() async {
        let fallback = MockFallbackSynthesizer()
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                throw CocoaError(.fileReadUnknown)
            }
        )

        let done = expectation(description: "error fallback finished")
        synth.speak("Текст, на котором нейросеть вернула ошибку.") { done.fulfill() }
        await fulfillment(of: [done], timeout: 1)

        XCTAssertEqual(fallback.spokenTexts, ["Текст, на котором нейросеть вернула ошибку."])
    }

    func testStopCancelsInFlightSynthesisWithoutPlayingOrAdvancing() async {
        let fallback = MockFallbackSynthesizer()
        let synthesisStarted = expectation(description: "synthesis started")
        var played = false
        var finished = false
        var stopHookCount = 0

        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                synthesisStarted.fulfill()
                try await Task.sleep(for: .milliseconds(150))
                return [0.2, 0.3]
            },
            playSamples: { _, onFinish in
                played = true
                onFinish()
            },
            stopSamples: {
                stopHookCount += 1
            }
        )

        synth.speak("Длинный абзац на русском, который пользователь сразу остановит.") {
            finished = true
        }
        await fulfillment(of: [synthesisStarted], timeout: 1)
        synth.stop()

        try? await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(played)
        XCTAssertFalse(finished)
        XCTAssertTrue(fallback.spokenTexts.isEmpty)
        XCTAssertGreaterThanOrEqual(stopHookCount, 2) // once on speak()->stop(), once on explicit stop()
    }

    func testPCM16WAVEncodingHeaderAndClamping() {
        let samples: [Float] = [0, 1, -1, 1.5, -2.0, .nan]
        let wav = NeuralPersonalDocumentSpeechSynthesizer.pcm16WAVData(samples: samples, sampleRate: 44_100)

        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")

        let decoded: [Int16] = (0..<samples.count).map { i in
            let offset = 44 + i * 2
            let lo = UInt16(wav[offset])
            let hi = UInt16(wav[offset + 1]) << 8
            return Int16(bitPattern: lo | hi)
        }
        XCTAssertEqual(decoded, [0, 32767, -32767, 32767, -32767, 0])
    }
}
