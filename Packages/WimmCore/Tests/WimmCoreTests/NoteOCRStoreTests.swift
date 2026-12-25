import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// Text read from a picture or a scan: it becomes the note's text, and what it replaces is kept.
final class NoteOCRStoreTests: XCTestCase {
    private func sidecar(of file: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testDocumentOCRUpdatesReaderAndArchivesTheReplacedText() throws {
        let file = try openTestLibrary().appendingPathComponent("scan.pdf")
        try Data([1]).write(to: file)
        try putSidecar([
            "transcription": ["transcript": "Old body", "provider": "gemini", "model": "gemini-test"],
            "document": ["text": "Old body"],
            "title": "Keep title",
        ], for: file)
        try NoteOCRStore.saveDocumentOCR(for: file, text: " New OCR ", provider: "vision",
                                         model: "VNRecognizeText", startedAt: Date())
        XCTAssertEqual(try LibraryNote.read(file)?.text, "New OCR")
        let metadata = try sidecar(of: file)
        let transcription = try XCTUnwrap(metadata["transcription"] as? [String: Any])
        let previous = try XCTUnwrap(transcription["previousRuns"] as? [[String: Any]])
        XCTAssertEqual(previous.first?["transcript"] as? String, "Old body")
        XCTAssertEqual((metadata["document"] as? [String: Any])?["text"] as? String, "New OCR")
        XCTAssertEqual(metadata["title"] as? String, "Keep title")

        try NoteOCRStore.saveDocumentOCR(for: file, text: "  ", provider: "vision",
                                         model: "VNRecognizeText", startedAt: Date())
        XCTAssertEqual(try LibraryNote.read(file)?.text, "New OCR")
    }

    /// Both texts are saved in one step: when one cannot be, neither is.
    func testOCRRefusesUnreadableEarlierTextsAndChangesNothing() throws {
        let file = try openTestLibrary().appendingPathComponent("scan.pdf")
        try Data([1]).write(to: file)
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        let damaged = #"{"document":{"previousRuns":"lost?","text":"Old body"},"ocr":{"text":"Old OCR"}}"#
        try Data(damaged.utf8).write(to: sidecar)
        XCTAssertThrowsError(try NoteOCRStore.saveDocumentOCR(for: file, text: "New OCR", provider: "vision",
                                                              model: "VNRecognizeText", startedAt: Date()))
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), damaged)
    }

    /// Old imports keep `ocr` as a bare string.
    func testOCRKeepsTheTextOfAnOldPlainRecord() throws {
        let file = try openTestLibrary().appendingPathComponent("recording.m4a")
        try Data([1]).write(to: file)
        try putSidecar(["ocr": "Old screen text"], for: file)
        try NoteOCRStore.saveOCR(for: file, text: "New screen text", provider: "vision",
                                 model: "VNRecognizeText", startedAt: Date())
        let ocr = try XCTUnwrap(sidecar(of: file)["ocr"] as? [String: Any])
        XCTAssertEqual(ocr["text"] as? String, "New screen text")
        XCTAssertEqual((ocr["previousRuns"] as? [[String: Any]])?.first?["text"] as? String, "Old screen text")
    }

    func testScreenshotOCRDoesNotReplaceTheAudioTranscript() throws {
        let file = try openTestLibrary().appendingPathComponent("recording.m4a")
        try Data([1]).write(to: file)
        try putSidecar(["transcription": ["transcript": "Spoken text"]], for: file)
        try NoteOCRStore.saveDocumentOCR(for: file, text: "Screen text", provider: "vision",
                                         model: "VNRecognizeText", startedAt: Date())
        XCTAssertEqual(try LibraryNote.read(file)?.text, "Spoken text")
    }
}
