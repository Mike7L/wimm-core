import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// `recordRunSuccess` must never let an empty (re-)transcription
/// overwrite a transcript that was already captured. A note transcribed once to
/// real text, then re-run later and returning "" (e.g. [[NO_SPEECH]] on quiet
/// audio), used to lose its stored transcript and fall out of audit coverage.
final class TranscriptionLogTests: XCTestCase {
    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", tempDir.path, 1)
    }

    override func tearDown() {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func storedTranscript(for file: URL) -> String? {
        storedTranscription(for: file)["transcript"] as? String
    }

    private func storedMetadata(for file: URL) -> [String: Any] {
        let metaURL = FileStore.metadataURL(forRecordingURL: file)
        guard let data = try? Data(contentsOf: metaURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return json
    }

    private func storedTranscription(for file: URL) -> [String: Any] {
        storedMetadata(for: file)["transcription"] as? [String: Any] ?? [:]
    }

    func testRunSuccessWriterFieldsAreExplicitlyClassified() {
        XCTAssertEqual(
            transcriptionFieldsWrittenByRunSuccess,
            transcriptionRunScopedKeys.union(transcriptionContentKeys)
        )
        XCTAssertTrue(
            transcriptionRunScopedKeys.isDisjoint(with: transcriptionContentKeys),
            "A field cannot have both run-scoped and content lifecycle semantics"
        )
    }

    /// A result that was not saved is an error, and what cannot be read stays as it is.
    func testRunSuccessRefusesDamagedStateAndChangesNothing() throws {
        let file = tempDir.appendingPathComponent("damaged.m4a")
        try Data().write(to: file)
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        for damaged in [#"{"transcription":{"previousRuns":"lost?","provider":"gemini","transcript":"good text"}}"#,
                        "not json"] {
            try Data(damaged.utf8).write(to: sidecar)
            XCTAssertThrowsError(try recordRunSuccess(
                file: file, provider: "gemini", model: "m", audioDuration: nil, startedAt: Date(),
                elapsedSeconds: 1, transcript: "new text", speechStatus: .speech, rawResponse: nil))
            XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), damaged)
        }
    }

    func testRunSuccessPreservesDurableAndUnknownFieldsButResetsOldRun() throws {
        let file = tempDir.appendingPathComponent("classified.m4a")
        try Data().write(to: file)
        FileStore.upsertTranscriptionFields(
            for: file,
            updates: [
                "localTranscript": "device hypothesis",
                "extensionSentinel": "keep me",
                "provider": "old provider",
                "model": "old model",
                "startedAt": "old start",
                "elapsedMs": 999,
                "raw": "old raw",
                "agentRecommendation": "old recommendation",
                "agentReason": "old reason",
                "transcript": "old transcript",
                "audioDurationSec": 999.0,
                "speakerTurns": ["speakers": 2, "turns": [["speaker": 1, "text": "old transcript"]]],
            ]
        )

        try recordRunSuccess(
            file: file, provider: "gemini", model: "new model",
            audioDuration: nil, startedAt: Date(), elapsedSeconds: 0.25,
            transcript: "new transcript", speechStatus: .speech, rawResponse: nil
        )

        let transcription = storedTranscription(for: file)
        XCTAssertEqual(transcription["localTranscript"] as? String, "device hypothesis")
        XCTAssertEqual(transcription["extensionSentinel"] as? String, "keep me")
        XCTAssertEqual(transcription["provider"] as? String, "gemini")
        XCTAssertEqual(transcription["model"] as? String, "new model")
        XCTAssertEqual(transcription["transcript"] as? String, "new transcript")
        XCTAssertNil(transcription["raw"])
        XCTAssertNil(transcription["agentRecommendation"])
        XCTAssertNil(transcription["agentReason"])
        XCTAssertNil(transcription["audioDurationSec"])
        XCTAssertNil(transcription["speakerTurns"], "a speaker split of the replaced text must not survive")
        XCTAssertNotEqual(transcription["startedAt"] as? String, "old start")
        XCTAssertEqual(transcription["elapsedMs"] as? Int, 250)
    }

    func testRunSuccessStoresDurationAndClearsFailuresInSameOperation() throws {
        let file = tempDir.appendingPathComponent("duration.m4a")
        try Data().write(to: file)
        FileStore.upsertMetadata(
            for: file,
            updates: [
                "transcriptionFailure": "old failure",
                "transcriptionFailureDetails": ["reason": "old"],
            ]
        )

        try recordRunSuccess(
            file: file, provider: "vision", model: "PDFKit",
            audioDuration: 42.75, startedAt: Date(), elapsedSeconds: 0.1,
            transcript: "document text", speechStatus: .speech, rawResponse: nil
        )

        let metadata = storedMetadata(for: file)
        let transcription = storedTranscription(for: file)
        XCTAssertEqual(transcription["audioDurationSec"] as? Double, 42.75)
        XCTAssertNil(metadata["transcriptionFailure"])
        XCTAssertNil(metadata["transcriptionFailureDetails"])
    }

    func testEmptyRetranscriptionLeavesFailureMarkersIntact() throws {
        let file = tempDir.appendingPathComponent("suspicious-empty.m4a")
        try Data().write(to: file)
        FileStore.upsertMetadata(
            for: file,
            updates: [
                "transcription": ["transcript": "existing text"],
                "transcriptionFailure": "retry failed",
            ]
        )

        try recordRunSuccess(
            file: file, provider: "gemini", model: "model",
            audioDuration: 4, startedAt: Date(), elapsedSeconds: 0.1,
            transcript: "  \n", speechStatus: .noSpeech, rawResponse: nil
        )

        XCTAssertEqual(storedTranscript(for: file), "existing text")
        XCTAssertEqual(storedMetadata(for: file)["transcriptionFailure"] as? String, "retry failed")
    }

    func testConcurrentNestedMutationsDoNotLoseFields() throws {
        let file = tempDir.appendingPathComponent("concurrent.m4a")
        try Data().write(to: file)
        let count = 64

        DispatchQueue.concurrentPerform(iterations: count) { index in
            FileStore.upsertTranscriptionFields(
                for: file,
                updates: ["extension-\(index)": index]
            )
        }

        let transcription = storedTranscription(for: file)
        for index in 0..<count {
            XCTAssertEqual(transcription["extension-\(index)"] as? Int, index)
        }
    }

    func testEmptyRetranscriptionDoesNotClobberExistingTranscript() throws {
        let file = tempDir.appendingPathComponent("note.m4a")
        try Data(repeating: 1, count: 16).write(to: file)

        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 30, startedAt: Date(), elapsedSeconds: 2,
            transcript: "It's so early. I am very tired.",
            speechStatus: .speech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "It's so early. I am very tired.")

        // A later empty re-run (NO_SPEECH → "") must be ignored.
        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 30, startedAt: Date(), elapsedSeconds: 1,
            transcript: "", speechStatus: .noSpeech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "It's so early. I am very tired.",
                       "empty re-transcription overwrote a non-empty transcript")

        // Whitespace-only is treated as empty too.
        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 30, startedAt: Date(), elapsedSeconds: 1,
            transcript: "   \n ", speechStatus: .noSpeech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "It's so early. I am very tired.")
    }

    func testNoSpeechRunIsRecordedOverLiveTextCopy() throws {
        // Studio capture promotes the live text into `transcript` (no provider).
        // A file run that hears no speech must still be recorded; the live text
        // stays readable in `localTranscript`.
        let file = tempDir.appendingPathComponent("live-only.m4a")
        try Data(repeating: 1, count: 16).write(to: file)
        FileStore.mutateTranscription(for: file) { t in
            t["transcript"] = "The first fellow and west."
            t["localTranscript"] = "The first fellow and west."
            t["speechStatus"] = TranscriptionSpeechStatus.speech.rawValue
            return true
        }

        try recordRunSuccess(
            file: file, provider: "parakeet", model: "parakeet:ultra",
            audioDuration: 24, startedAt: Date(), elapsedSeconds: 0.2,
            transcript: "", speechStatus: .noSpeech, rawResponse: nil
        )
        let t = storedTranscription(for: file)
        XCTAssertEqual(t["transcript"] as? String, "")
        XCTAssertEqual(t["provider"] as? String, "parakeet")
        XCTAssertEqual(t["speechStatus"] as? String, TranscriptionSpeechStatus.noSpeech.rawValue)
        XCTAssertEqual(t["localTranscript"] as? String, "The first fellow and west.")
        XCTAssertNil(t["previousRuns"], "the live copy is not a run to archive")
    }

    func testStoreLiveTextWritesOneShapeAndKeepsAFileRun() throws {
        // An iPhone recorder snapshot (plain string) becomes the shape Studio writes.
        let file = tempDir.appendingPathComponent("phone.m4a")
        try Data(repeating: 1, count: 16).write(to: file)
        try RecordingMetadata(recordingURL: file, transcription: "hello").save()
        FileStore.storeLiveText(" hello there ", for: file)
        var t = storedTranscription(for: file)
        XCTAssertEqual(t["transcript"] as? String, "hello there")
        XCTAssertEqual(t["localTranscript"] as? String, "hello there")
        XCTAssertEqual(t["speechStatus"] as? String, TranscriptionSpeechStatus.speech.rawValue)

        // A later snapshot does not turn the dictionary back into a string.
        try RecordingMetadata(recordingURL: file, transcription: "hello there again").save()
        FileStore.storeLiveText("", for: file)
        XCTAssertEqual(storedTranscription(for: file)["localTranscript"] as? String, "hello there")

        try recordRunSuccess(
            file: file, provider: "parakeet", model: "parakeet:ultra",
            audioDuration: 5, startedAt: Date(), elapsedSeconds: 1,
            transcript: "Hello, there.", speechStatus: .speech, rawResponse: nil
        )
        FileStore.storeLiveText("hello there, late", for: file)
        t = storedTranscription(for: file)
        XCTAssertEqual(t["transcript"] as? String, "Hello, there.")
        XCTAssertEqual(t["localTranscript"] as? String, "hello there, late")
    }

    func testNoSpeechKeepsLiveTextThatAFileRunConfirmed() throws {
        // Once a file run wrote text (provider set), a later no-speech run is ignored
        // even when that text equals the live text.
        let file = tempDir.appendingPathComponent("confirmed.m4a")
        try Data(repeating: 1, count: 16).write(to: file)
        FileStore.mutateTranscription(for: file) { t in
            t["localTranscript"] = "hello there"
            return true
        }
        try recordRunSuccess(
            file: file, provider: "parakeet", model: "parakeet:ultra",
            audioDuration: 5, startedAt: Date(), elapsedSeconds: 1,
            transcript: "hello there", speechStatus: .speech, rawResponse: nil
        )
        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 5, startedAt: Date(), elapsedSeconds: 1,
            transcript: "", speechStatus: .noSpeech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "hello there")
        XCTAssertEqual(storedTranscription(for: file)["provider"] as? String, "parakeet")
    }

    func testEmptyFirstTranscriptionIsStillRecorded() throws {
        // No prior transcript → an empty result (genuine silence) is recorded as
        // "" so the note still carries transcription metadata.
        let file = tempDir.appendingPathComponent("silent.m4a")
        try Data(repeating: 1, count: 16).write(to: file)

        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 5, startedAt: Date(), elapsedSeconds: 1,
            transcript: "", speechStatus: .noSpeech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "")
        XCTAssertEqual(
            storedTranscription(for: file)["speechStatus"] as? String,
            TranscriptionSpeechStatus.noSpeech.rawValue
        )
    }

    func testNonEmptyRetranscriptionStillOverwrites() throws {
        let file = tempDir.appendingPathComponent("corrected.m4a")
        try Data(repeating: 1, count: 16).write(to: file)

        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 10, startedAt: Date(), elapsedSeconds: 1,
            transcript: "first pass", speechStatus: .speech, rawResponse: nil
        )
        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-2.5-flash",
            audioDuration: 10, startedAt: Date(), elapsedSeconds: 1,
            transcript: "second, better pass", speechStatus: .speech, rawResponse: nil
        )
        XCTAssertEqual(storedTranscript(for: file), "second, better pass")
    }

    /// One note = one media: an old-form `{base}_Attach_*` file has its own
    /// sidecar, so its run or failure never lands on the note beside it
    /// (2026-10-05: it used to overwrite that note's transcript).
    func testOldFormAttachFileNeverTouchesTheNoteBesideIt() throws {
        let note = tempDir.appendingPathComponent("Wimm_2026-02-09_15-51-51.m4a")
        let attachment = tempDir.appendingPathComponent("Wimm_2026-02-09_15-51-51_Attach_voice.opus")
        try Data().write(to: note)
        try Data().write(to: attachment)

        try recordRunSuccess(
            file: note, provider: "test", model: "m", audioDuration: 1,
            startedAt: Date(), elapsedSeconds: 0, transcript: "main note text",
            speechStatus: .speech, rawResponse: nil
        )
        try recordRunSuccess(
            file: attachment, provider: "test", model: "m", audioDuration: 1,
            startedAt: Date(), elapsedSeconds: 0, transcript: "attachment text",
            speechStatus: .speech, rawResponse: nil
        )
        persistTranscriptionFailure(file: attachment, reason: .network, underlying: nil)

        XCTAssertEqual(storedTranscript(for: note), "main note text")
        XCTAssertNil(storedMetadata(for: note)["transcriptionFailure"])
        XCTAssertEqual(storedTranscript(for: attachment), "attachment text")
    }

    func testRunSuccessPersistsAndArchivesConfidenceAndQuality() throws {
        let file = tempDir.appendingPathComponent("quality.m4a")
        try Data().write(to: file)
        let timed = (0..<10).map { i in
            SpeakerTurns.Word(text: "слово\(i)", start: Double(i), end: Double(i) + 0.5, confidence: i < 4 ? 0.45 : 0.90)
        }

        try recordRunSuccess(
            file: file, provider: "parakeet", model: "ultra",
            audioDuration: 20, startedAt: Date(), elapsedSeconds: 0.3,
            transcript: timed.map(\.text).joined(separator: " "),
            speechStatus: .speech, rawResponse: nil,
            confidence: 0.78, timedWords: timed
        )

        let first = storedTranscription(for: file)
        XCTAssertEqual((first["confidence"] as? NSNumber)?.doubleValue ?? 0, 0.78, accuracy: 0.001)
        let firstQuality = try XCTUnwrap(first["quality"] as? [String: Any])
        XCTAssertEqual(firstQuality["status"] as? String, "suspect")
        XCTAssertEqual(firstQuality["issues"] as? [String], ["confidence:low_word_confidence"])
        XCTAssertEqual((firstQuality["p10Confidence"] as? NSNumber)?.doubleValue ?? 0, 0.45, accuracy: 0.001)
        XCTAssertEqual((firstQuality["lowConfidenceWordShare"] as? NSNumber)?.doubleValue ?? 0, 0.40, accuracy: 0.001)

        // A cloud re-run archives the Parakeet confidence & quality in `previousRuns`
        // and replaces the current `quality` with the cloud run's own report.
        try recordRunSuccess(
            file: file, provider: "gemini", model: "gemini-3-flash-preview",
            audioDuration: 20, startedAt: Date(), elapsedSeconds: 1.2,
            transcript: "чистый облачный транскрипт без повторов",
            speechStatus: .speech, rawResponse: nil
        )

        let second = storedTranscription(for: file)
        XCTAssertNil(second["confidence"], "cloud run has no Parakeet confidence")
        let secondQuality = try XCTUnwrap(second["quality"] as? [String: Any])
        XCTAssertEqual(secondQuality["status"] as? String, "unknown")
        XCTAssertEqual((secondQuality["checks"] as? [String: String])?["confidence"], "unavailable")
        XCTAssertEqual(secondQuality["issues"] as? [String], [])

        let archived = try XCTUnwrap((second["previousRuns"] as? [[String: Any]])?.first)
        XCTAssertEqual((archived["confidence"] as? NSNumber)?.doubleValue ?? 0, 0.78, accuracy: 0.001)
        let archivedQuality = try XCTUnwrap(archived["quality"] as? [String: Any])
        XCTAssertEqual(archivedQuality["issues"] as? [String], ["confidence:low_word_confidence"])
    }
}
