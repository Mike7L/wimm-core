import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// What `recordRunSuccess` hands over and answers. What a run replaces and what it keeps of the note is
/// tested in Rust (`note_change/tests.rs`).
final class TranscriptionLogTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        file = try openTestLibrary().appendingPathComponent("Wimm_2026-10-24_10-00-00_AAAA0001.m4a")
        try Data().write(to: file)
    }

    private func stored() throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        let sidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(sidecar["transcription"] as? [String: Any])
    }

    private func record(_ text: String, _ status: TranscriptionSpeechStatus = .speech) throws -> RunOutcome {
        try recordRunSuccess(file: file, provider: "gemini", model: "flash", audioDuration: 4, startedAt: Date(),
                             elapsedSeconds: 1, transcript: text, speechStatus: status, rawResponse: nil)
    }

    /// A result that was not saved is an error, and what cannot be read stays as it is.
    func testRunSuccessRefusesDamagedStateAndChangesNothing() throws {
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        for damaged in [#"{"transcription":{"previousRuns":"lost?","provider":"gemini","transcript":"good text"}}"#,
                        "not json"] {
            try Data(damaged.utf8).write(to: sidecar)
            XCTAssertThrowsError(try record("new text"))
            XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), damaged)
        }
    }

    func testWithoutTheCoreARunIsAnError() throws {
        RustCore.current = nil
        XCTAssertThrowsError(try record("text"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path))
    }

    /// Only the name goes to the core: a file elsewhere must not change the note that has the same one.
    func testAFileOutsideTheLibraryIsAnError() throws {
        XCTAssertEqual(try record("text"), .stored)
        let note = file!
        file = FileStore.baseDirectory().appendingPathComponent(note.lastPathComponent)
        try Data().write(to: file)
        XCTAssertThrowsError(try record("other"))
        file = note
        XCTAssertEqual(try stored()["transcript"] as? String, "text")
    }

    func testTheAnswerSaysWhatBecameOfTheText() throws {
        XCTAssertEqual(try record("  \n"), .empty)
        XCTAssertEqual(try record("text"), .stored)
        XCTAssertEqual(try record("", .noSpeech), .kept)
        XCTAssertEqual(try stored()["transcript"] as? String, "text")
    }

    func testARunIsStoredWithAllThatIsKnownOfIt() throws {
        let timed = (0..<10).map { i in
            SpeakerTurns.Word(text: "слово\(i)", start: Double(i), end: Double(i) + 0.5, confidence: i < 4 ? 0.45 : 0.90)
        }
        try recordRunSuccess(
            file: file, provider: "parakeet", model: "ultra", audioDuration: 42.75,
            startedAt: Date(timeIntervalSince1970: 1_790_000_000.6), elapsedSeconds: 0.25,
            transcript: timed.map(\.text).joined(separator: " "), speechStatus: .speech, rawResponse: "{}",
            agentRecommendation: "keep", agentReason: "clear", confidence: 0.78, timedWords: timed
        )
        let run = try stored()
        XCTAssertEqual(run["provider"] as? String, "parakeet")
        XCTAssertEqual(run["model"] as? String, "ultra")
        XCTAssertEqual(run["startedAt"] as? String, "2026-09-21T14:13:20Z")
        XCTAssertEqual(run["elapsedMs"] as? Int, 250)
        XCTAssertEqual(run["audioDurationSec"] as? Double, 42.75)
        XCTAssertEqual(run["speechStatus"] as? String, "speech")
        XCTAssertEqual(run["raw"] as? String, "{}")
        XCTAssertEqual(run["agentRecommendation"] as? String, "keep")
        XCTAssertEqual(run["agentReason"] as? String, "clear")
        XCTAssertEqual(run["confidence"] as? Double, 0.78)
        let quality = try XCTUnwrap(run["quality"] as? [String: Any])
        XCTAssertEqual(quality["issues"] as? [String], ["confidence:low_word_confidence"])
        XCTAssertEqual((quality["p10Confidence"] as? NSNumber)?.doubleValue ?? 0, 0.45, accuracy: 0.001)
    }

    /// JSON has no such numbers, and one of them would lose the text.
    func testNumbersThatAreNoneDoNotLoseTheText() throws {
        try recordRunSuccess(
            file: file, provider: "parakeet", model: "ultra", audioDuration: .nan, startedAt: Date(), elapsedSeconds: 1,
            transcript: "text", speechStatus: .speech, rawResponse: nil, confidence: .nan,
            timedWords: [SpeakerTurns.Word(text: "text", start: .infinity, end: 1, confidence: .nan)]
        )
        XCTAssertEqual(try stored()["transcript"] as? String, "text")
    }
}
