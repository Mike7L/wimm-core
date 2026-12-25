import XCTest
import WimmDomain
import WimmInfrastructure

final class HallucinatedTranscriptClearingTests: XCTestCase {
    private let text = "What else do you need to know about the Sony Inzone M3?"

    private func note(editedAt: Any = NSNull(), transcript: String? = nil) throws -> URL {
        let audio = try openTestLibrary().appendingPathComponent("Wimm_2025-08-12_13-49-44.m4a")
        try Data([0]).write(to: audio)
        try putSidecar([
            "noteCard": ["title": "Sony Inzone M3", "summary": "A monitor review.", "refined_text": text, "refined_edited_at": editedAt,
                         "processed_at": 814_210_649.5, "note_file": audio.lastPathComponent],
            "transcription": ["transcript": transcript ?? text, "speechStatus": "speech", "model": "gemini-3-flash-preview"],
        ], for: audio)
        return audio
    }

    private func clear(_ audio: URL, apply: Bool = true) throws -> HallucinatedTranscriptClearing.Outcome {
        try HallucinatedTranscriptClearing.clear(audio, reason: "confirmed_no_speech", apply: apply)
    }

    /// Without `apply`, and for a note that is left alone, nothing is written.
    func testWhatIsNotClearedStaysAsItIs() throws {
        let cases: [(editedAt: Any, transcript: String, apply: Bool, outcome: HallucinatedTranscriptClearing.Outcome)] = [
            (NSNull(), text, false, .cleared(text: text)),
            (814_210_700.0, text, true, .skippedUserEdited),
            (NSNull(), "  ", true, .skippedAlreadyEmpty),
        ]
        for (editedAt, transcript, apply, outcome) in cases {
            let audio = try note(editedAt: editedAt, transcript: transcript)
            let sidecar = FileStore.metadataURL(forRecordingURL: audio), before = try Data(contentsOf: sidecar)
            XCTAssertEqual(try clear(audio, apply: apply), outcome)
            XCTAssertEqual(try Data(contentsOf: sidecar), before)
        }
    }

    func testClearedNoteBuildsAsNoSpeech() async throws {
        let audio = try note()
        XCTAssertEqual(try clear(audio), .cleared(text: text))
        let built = await NoteBuilder.build(
            file: audio, index: 0,
            metaRepo: MetadataRepository(), transcriptRepo: TranscriptRepository()
        )
        XCTAssertEqual(built.text, "No speech detected")
        XCTAssertFalse(built.isFailed)
        XCTAssertTrue(built.suspectedNoSpeech)
    }
}
