import AVFoundation
import CryptoKit
import SQLite3
import XCTest
import WimmDocumentUI
import WimmInfrastructure
import zlib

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

    func testTeraSpeechPreferredWhenInstalledAndReady() async {
        let fallback = MockFallbackSynthesizer()
        let supertonicCalls = CallCounter()
        var teraCalls: [(String, TeraSpeech.Voice, Float)] = []
        let played = expectation(description: "tera audio played")

        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                await supertonicCalls.increment()
                return [0.1]
            },
            isTeraAvailable: { true },
            isTeraReady: { true },
            synthesizeTera: { text, voice, speed in
                await MainActor.run { teraCalls.append((text, voice, speed)) }
                return [0.2, -0.2]
            },
            playSamples: { samples, onFinish in
                XCTAssertEqual(samples, [0.2, -0.2])
                onFinish()
                played.fulfill()
            }
        )

        synth.speak("Привет, проверяем TeraTTSv2 в приоритете.") {}
        await fulfillment(of: [played], timeout: 1)

        let st = await supertonicCalls.count
        XCTAssertEqual(st, 0)
        XCTAssertEqual(teraCalls.count, 1)
        XCTAssertEqual(teraCalls[0].0, "Привет, проверяем TeraTTSv2 в приоритете.")
        XCTAssertEqual(teraCalls[0].1, .ruF2)
        XCTAssertTrue(fallback.spokenTexts.isEmpty)
    }

    func testTeraExplicitVoiceRoutesRequestedVoiceAndStripsOnFallback() async {
        let fallback = MockFallbackSynthesizer()
        var recordedVoice: TeraSpeech.Voice?
        let played = expectation(description: "male tera voice played")

        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { false },
            isTeraAvailable: { true },
            isTeraReady: { true },
            synthesizeTera: { _, voice, _ in
                await MainActor.run { recordedVoice = voice }
                return [0.2, -0.2]
            },
            playSamples: { _, onFinish in
                onFinish()
                played.fulfill()
            }
        )
        synth.voiceIdentifier = NeuralPersonalDocumentSpeechSynthesizer.teraVoiceIdentifier(for: .ruM1)
        synth.speak("Проверка мужского голоса TeraTTSv2.") {}
        await fulfillment(of: [played], timeout: 1)
        XCTAssertEqual(recordedVoice, .ruM1)

        // When falling back (cold start), custom Tera voice id must be stripped to nil.
        let coldSynth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { false },
            isTeraAvailable: { true },
            isTeraReady: { false },
            prepareTera: {}
        )
        coldSynth.voiceIdentifier = NeuralPersonalDocumentSpeechSynthesizer.teraVoiceIdentifier(for: .ruM5)
        let fellBack = expectation(description: "fallback ran")
        coldSynth.speak("Холодный старт мужского голоса.") { fellBack.fulfill() }
        await fulfillment(of: [fellBack], timeout: 1)
        XCTAssertEqual(fallback.recordedVoiceIdentifiers, [nil])
    }

    func testTeraColdStartTriggersPrepareAndFallsBackToReadySupertonic() async {
        let fallback = MockFallbackSynthesizer()
        let teraPrepareCalls = CallCounter()
        let supertonicCalls = CallCounter()
        let played = expectation(description: "supertonic fallback played")

        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { _ in true },
            synthesizeNeural: { _, _, _ in
                await supertonicCalls.increment()
                return [0.3, -0.3]
            },
            isTeraAvailable: { true },
            isTeraReady: { false },
            prepareTera: { await teraPrepareCalls.increment() },
            playSamples: { _, onFinish in
                onFinish()
                played.fulfill()
            }
        )

        synth.speak("Пока TeraTTSv2 греется, озвучит Supertonic.") {}
        await fulfillment(of: [played], timeout: 1)
        try? await Task.sleep(for: .milliseconds(40))

        let tp = await teraPrepareCalls.count
        let st = await supertonicCalls.count
        XCTAssertEqual(tp, 1)
        XCTAssertEqual(st, 1)
        XCTAssertTrue(fallback.spokenTexts.isEmpty)
    }

    func testRussianAccentorSQLiteDictionaryHomographsAndOOV() throws {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-accent-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        let schema = """
        CREATE TABLE accents (word TEXT PRIMARY KEY, pos INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE omographs (word TEXT PRIMARY KEY, variants TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE yo_words (word TEXT PRIMARY KEY, yo TEXT NOT NULL) WITHOUT ROWID;
        INSERT INTO accents(word, pos) VALUES ('сохранила', 6), ('заметку', 3);
        INSERT INTO omographs(word, variants) VALUES ('дома', 'д+ома' || char(10) || 'дом+а');
        INSERT INTO yo_words(word, yo) VALUES ('ежик', 'ёжик');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let accentor = try RussianAccentor(
            sqliteURL: dbURL,
            omographResolver: { sentence, variants in
                sentence.lowercased().contains("новые") ? variants[1] : variants[0]
            },
            oovAccentor: { word in
                word.lowercased() == "вайбкодинг" ? "вайбк+одинг" : word
            }
        )

        let out = accentor.accent("Ежик сохранила заметку дома, вайбкодинг.")
        XCTAssertEqual(out, "Ёжик сохран+ила зам+етку д+ома, вайбк+одинг.")

        let out2 = accentor.accent("Новые дома.")
        XCTAssertEqual(out2, "Новые дом+а.")
    }

    func testRussianNumberExpanderAndChunking() {
        XCTAssertEqual(RussianNumberExpander.expand(in: "В 2026 году 14 встреч и 3.5 часа."),
                       "В две тысячи двадцать шесть году четырнадцать встреч и три целых пять десятых часа.")
        XCTAssertEqual(RussianNumberExpander.spellOut("-7"), "минус семь")

        let longSentence = String(repeating: "Очень длинное предложение про заметки, ", count: 8)
        let chunks = TeraSpeech.chunkText(longSentence, maxCharacters: 120)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 120 })
    }

    func testTeraArchiveExtractionNestedFilesTraversalAndSHA256() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-tera-extract-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Nested directories + files + valid SHA-256
        let validArchive = root.appendingPathComponent("valid.tar.gz")
        let payloadA = Data("hello neural tts\n".utf8)
        let payloadB = Data(repeating: 0xAB, count: 1500)
        try Self.writeTarGz(
            entries: [
                .directory("nested/sub/"),
                .file("nested/sub/greeting.txt", payloadA),
                .file("weights.bin", payloadB),
                .file("empty.txt", Data()),
            ],
            to: validArchive
        )
        let expectedDigest = try TeraSpeech.sha256Hex(ofFileAt: validArchive)

        let outDir = root.appendingPathComponent("extracted", isDirectory: true)
        try TeraSpeech.extractTarGz(archiveURL: validArchive, to: outDir, expectedSHA256: expectedDigest)

        XCTAssertEqual(try Data(contentsOf: outDir.appendingPathComponent("nested/sub/greeting.txt")), payloadA)
        XCTAssertEqual(try Data(contentsOf: outDir.appendingPathComponent("weights.bin")), payloadB)
        XCTAssertEqual(try Data(contentsOf: outDir.appendingPathComponent("empty.txt")), Data())

        // 2. SHA-256 mismatch rejection
        let mismatchOut = root.appendingPathComponent("mismatch", isDirectory: true)
        XCTAssertThrowsError(
            try TeraSpeech.extractTarGz(
                archiveURL: validArchive,
                to: mismatchOut,
                expectedSHA256: String(repeating: "0", count: 64)
            )
        ) { error in
            guard case TeraSpeechArchiveError.sha256Mismatch = error else {
                XCTFail("Expected sha256Mismatch, got \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mismatchOut.appendingPathComponent("weights.bin").path))

        // 3. Path traversal rejection (.. and absolute /)
        let traversalArchive = root.appendingPathComponent("traversal.tar.gz")
        try Self.writeTarGz(
            entries: [.file("../escape.txt", Data("bad".utf8))],
            to: traversalArchive
        )
        let traversalOut = root.appendingPathComponent("traversal_out", isDirectory: true)
        XCTAssertThrowsError(try TeraSpeech.extractTarGz(archiveURL: traversalArchive, to: traversalOut)) { error in
            guard case TeraSpeechArchiveError.unsafeTarPath = error else {
                XCTFail("Expected unsafeTarPath for .., got \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))

        let absoluteArchive = root.appendingPathComponent("absolute.tar.gz")
        try Self.writeTarGz(
            entries: [.file("/tmp/abs_escape.txt", Data("bad".utf8))],
            to: absoluteArchive
        )
        let absoluteOut = root.appendingPathComponent("absolute_out", isDirectory: true)
        XCTAssertThrowsError(try TeraSpeech.extractTarGz(archiveURL: absoluteArchive, to: absoluteOut)) { error in
            guard case TeraSpeechArchiveError.unsafeTarPath = error else {
                XCTFail("Expected unsafeTarPath for /, got \(error)")
                return
            }
        }
    }

    func testTeraSpeechPrivateModeRefusesDownload() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wimm-tera-private-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let requiredNames = [
            "duration_predictor.mlpackage/Manifest.json",
            "text_encoder.mlpackage/Manifest.json",
            "sampler_step_int8.mlpackage/Manifest.json",
            "vocoder.mlpackage/Manifest.json",
            "nn_accent.mlpackage/Manifest.json",
            "nn_omograph_int8.mlpackage/Manifest.json",
            "ruaccent.sqlite",
            "unicode_indexer.bin",
            "nn_accent_vocab.txt",
            "nn_accent_config.json",
            "nn_omograph_vocab.json",
            "nn_omograph_merges.txt",
            "nn_omograph_added.json",
        ] + TeraSpeech.Voice.allCases.flatMap { ["\($0.rawValue)_style_dp.bin", "\($0.rawValue)_style_ttl.bin"] }
        let bundleArchive = root.appendingPathComponent("bundle.tar.gz")
        try Self.writeTarGz(
            entries: requiredNames.map { .file($0, Data("ok".utf8)) },
            to: bundleArchive
        )
        let bundleSHA = try TeraSpeech.sha256Hex(ofFileAt: bundleArchive)

        let wasPrivate = PrivateMode.isEnabled
        PrivateMode.setStored(true)
        defer { PrivateMode.setStored(wasPrivate) }

        let destDir = root.appendingPathComponent("teratts-v2-coreml-v1", isDirectory: true)
        let tera = TeraSpeech()

        do {
            try await tera.ensureInstalled(to: destDir, downloadURL: bundleArchive, expectedSHA256: bundleSHA)
            XCTFail("Expected PrivateMode refusal when downloading TeraSpeech assets")
        } catch {
            XCTAssertTrue(PrivateMode.isRefusal(error), "Expected PrivateModeError, got \(error)")
        }
        XCTAssertFalse(TeraSpeech.isInstalled(at: destDir))

        // Disable private mode -> download + atomic install succeeds
        PrivateMode.setStored(false)
        try await tera.ensureInstalled(to: destDir, downloadURL: bundleArchive, expectedSHA256: bundleSHA)
        XCTAssertTrue(TeraSpeech.isInstalled(at: destDir))

        // Once installed locally, private mode must not block ensureInstalled (or offline use)
        PrivateMode.setStored(true)
        try await tera.ensureInstalled(to: destDir, downloadURL: bundleArchive, expectedSHA256: bundleSHA)
    }

    func testUnifiedTTSVoiceChoiceParsingAndExplicitSupertonicRouting() async {
        XCTAssertEqual(TTSVoiceChoice.parse("", default: .auto), .auto)
        XCTAssertEqual(TTSVoiceChoice.parse("tera:ru_f1"), .tera(.ruF1))
        XCTAssertEqual(TTSVoiceChoice.parse("tera:ru_m5"), .tera(.ruM5))
        XCTAssertEqual(TTSVoiceChoice.parse("wimm.neural.teratts2.ru_f2"), .tera(.ruF2))
        XCTAssertEqual(TTSVoiceChoice.parse("supertonic:M3"), .supertonic("M3"))
        XCTAssertEqual(TTSVoiceChoice.parse("wimm.neural.supertonic3.F4"), .supertonic("F4"))
        XCTAssertEqual(TTSVoiceChoice.parse("M5"), .supertonic("M5"))
        XCTAssertEqual(TTSVoiceChoice.parse("system:auto"), .system(identifier: nil))
        XCTAssertEqual(TTSVoiceChoice.parse("system:com.apple.voice.compact.ru-RU.Milena"),
                       .system(identifier: "com.apple.voice.compact.ru-RU.Milena"))
        XCTAssertEqual(TTSVoiceChoice.parse("com.apple.voice.compact.ru-RU.Milena"),
                       .system(identifier: "com.apple.voice.compact.ru-RU.Milena"))
        XCTAssertEqual(TTSVoiceChoice.parse("bogus", default: .auto), .auto)

        // Selecting a specific Supertonic voice (e.g. M3) must route directly to that voice, not F4.
        let fallback = MockFallbackSynthesizer()
        var recordedVoice: String?
        let played = expectation(description: "supertonic M3 played")
        let synth = NeuralPersonalDocumentSpeechSynthesizer(
            fallback: fallback,
            isSupported: { true },
            isReady: { $0.name == "M3" },
            synthesizeNeural: { _, voice, _ in
                await MainActor.run { recordedVoice = voice.name }
                return [0.25, -0.25]
            },
            isTeraAvailable: { true },
            isTeraReady: { true },
            playSamples: { _, onFinish in
                onFinish()
                played.fulfill()
            }
        )
        synth.voiceIdentifier = TTSVoiceChoice.supertonic("M3").rawID
        synth.speak("Проверка выбора конкретного мужского голоса Supertonic.") {}
        await fulfillment(of: [played], timeout: 1)
        XCTAssertEqual(recordedVoice, "M3")
        XCTAssertTrue(fallback.spokenTexts.isEmpty)
    }

    // MARK: - Pure-Swift ustar + gzip test fixture builder

    private enum TarFixtureEntry {
        case directory(String)
        case file(String, Data)
    }

    private static func writeTarGz(entries: [TarFixtureEntry], to url: URL) throws {
        var tarData = Data()
        for entry in entries {
            switch entry {
            case .directory(let path):
                tarData.append(ustarHeader(path: path, size: 0, typeFlag: UInt8(ascii: "5")))
            case .file(let path, let content):
                tarData.append(ustarHeader(path: path, size: content.count, typeFlag: UInt8(ascii: "0")))
                tarData.append(content)
                let rem = content.count % 512
                if rem != 0 {
                    tarData.append(Data(count: 512 - rem))
                }
            }
        }
        tarData.append(Data(count: 1024)) // two zero blocks end of archive

        var stream = z_stream()
        let rc = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        XCTAssertEqual(rc, Z_OK)
        defer { deflateEnd(&stream) }

        var gzData = Data()
        var outChunk = Data(count: 16 * 1024)
        try tarData.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(tarData.count)
            while true {
                var produced = 0
                let status: Int32 = outChunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    let res = deflate(&stream, Z_FINISH)
                    produced = rawOut.count - Int(stream.avail_out)
                    return res
                }
                if produced > 0 { gzData.append(outChunk.prefix(produced)) }
                if status == Z_STREAM_END { break }
                XCTAssertEqual(status, Z_OK)
            }
        }
        try gzData.write(to: url)
    }

    private static func ustarHeader(path: String, size: Int, typeFlag: UInt8) -> Data {
        var header = Data(count: 512)
        let nameBytes = Array(path.utf8.prefix(100))
        header.replaceSubrange(0..<nameBytes.count, with: nameBytes)

        func putOctal(_ value: Int, range: Range<Int>, width: Int) {
            let formatted = String(format: "%0\(width)o", value)
            let bytes = Array(formatted.utf8.prefix(range.count - 1))
            header.replaceSubrange(range.lowerBound..<(range.lowerBound + bytes.count), with: bytes)
        }

        putOctal(typeFlag == UInt8(ascii: "5") ? 0o755 : 0o644, range: 100..<108, width: 7)
        putOctal(0, range: 108..<116, width: 7)
        putOctal(0, range: 116..<124, width: 7)
        putOctal(size, range: 124..<136, width: 11)
        putOctal(0, range: 136..<148, width: 11)

        // Checksum field filled with spaces during computation
        header.replaceSubrange(148..<156, with: Array(repeating: UInt8(ascii: " "), count: 8))
        header[156] = typeFlag
        let magic = Array("ustar\0".utf8)
        header.replaceSubrange(257..<263, with: magic)
        header.replaceSubrange(263..<265, with: Array("00".utf8))

        let sum = header.reduce(0) { $0 + Int($1) }
        let chk = String(format: "%06o", sum)
        let chkBytes = Array(chk.utf8)
        header.replaceSubrange(148..<(148 + chkBytes.count), with: chkBytes)
        header[154] = 0
        header[155] = UInt8(ascii: " ")
        return header
    }
}
