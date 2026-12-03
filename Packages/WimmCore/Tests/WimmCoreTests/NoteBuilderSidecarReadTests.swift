import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// `NoteBuilder.build` with the stock repositories reads a note's sidecar once
/// and still builds exactly the note it built when it read the sidecar again
/// for the transcript and the transcription details. The reference is the same
/// build with the sidecar handed in (`prefetchedSidecar`), which keeps asking
/// the repositories.
final class NoteBuilderSidecarReadTests: XCTestCase {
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

    private func file(_ name: String, sidecar: [String: Any]?) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data("fixture body".utf8).write(to: url)
        if let sidecar { FileStore.upsertMetadata(for: url, updates: sidecar) }
        return url
    }

    private func fastBuild(_ url: URL) async -> (note: Note, metaReads: Int, transcriptReads: Int) {
        let meta = MetadataRepository(), transcripts = TranscriptRepository()
        let note = await NoteBuilder.build(file: url, index: 0, metaRepo: meta, transcriptRepo: transcripts,
                                           includeSearchMetadata: false)
        return (note, await meta.sidecarReadCount, await transcripts.sidecarReadCount)
    }

    private func referenceBuild(_ url: URL) async -> Note {
        let sidecar = await MetadataRepository().metadataAndNoteCard(for: url)
        return await NoteBuilder.build(file: url, index: 0, metaRepo: MetadataRepository(),
                                       transcriptRepo: TranscriptRepository(),
                                       includeSearchMetadata: false,
                                       prefetchedSidecar: (sidecar.0, sidecar.1))
    }

    func testSameNoteForEveryKindOfSidecar() async throws {
        let fixtures: [(String, [String: Any]?)] = [
            ("typed.txt", ["title": "Заметка"]),
            ("audio.m4a", ["duration": 12.0, "transcription": [
                "transcript": " Сказанный текст ", "provider": "parakeet", "model": "parakeet:ultra"]]),
            ("iphone.m4a", ["duration": 4.0, "transcription": "Живой текст с телефона"]),
            ("bare.m4a", nil),
            ("skipped.m4a", ["isStreamingSkipped": true, "streamingSkipDurationSec": 3.5]),
            ("picture.heic", ["title": "Screenshot", "origin": ["source": "studio-screenshot"]]),
            ("blank.png", ["ocr": ["text": "", "provider": "vision", "model": "VNRecognizeText"]]),
            ("scan.pdf", ["document": ["text": " Страница один ", "pageCount": 1, "textProvider": "pdfkit"]]),
            ("letter.docx", ["document": ["title": "Письмо"]]),
        ]
        for (name, sidecar) in fixtures {
            let url = try file(name, sidecar: sidecar)
            let reference = await referenceBuild(url)
            let fast = await fastBuild(url)
            XCTAssertEqual(fast.note, reference, name)
        }

        let ocr = try file("menu.heic", sidecar: ["title": "Screenshot"])
        await NoteOCRStore.saveDocumentOCR(for: ocr, text: "Меню дня", provider: "vision",
                                         model: "VNRecognizeText", startedAt: Date())
        let ocrReference = await referenceBuild(ocr)
        let ocrFast = await fastBuild(ocr)
        XCTAssertEqual(ocrFast.note, ocrReference)
        XCTAssertEqual(ocrFast.note.text, "Меню дня")
    }

    func testANoteWithoutTranscriptIsReadOnce() async throws {
        for name in ["picture.heic", "scan.pdf", "bare.m4a"] {
            let url = try file(name, sidecar: ["title": "Без текста"])
            let fast = await fastBuild(url)
            XCTAssertEqual(fast.metaReads, 1, name)
            XCTAssertEqual(fast.transcriptReads, 0, name)
        }
    }

    func testLegacyMiniSidecarStillGivesTheTranscriptionDetails() async throws {
        let url = try file("old.m4a", sidecar: ["duration": 30.0])
        let mini = FileStore.miniURL(forRecordingURL: url)
        FileStore.upsertMetadata(for: mini, updates: ["transcription": [
            "transcript": "Старый текст", "provider": "gemini", "model": "gemini-1.5-flash"]])

        let reference = await referenceBuild(url)
        let fast = await fastBuild(url)
        XCTAssertEqual(fast.note, reference)
        XCTAssertEqual(fast.note.transcriptionProvider, "gemini")
        XCTAssertEqual(fast.note.transcriptionModel, "gemini-1.5-flash")
    }

    func testLegacyMiniInferenceIsStillWrittenToTheNote() async throws {
        let url = try file("older.m4a", sidecar: ["duration": 30.0])
        let mini = FileStore.miniURL(forRecordingURL: url)
        FileStore.upsertMetadata(for: mini, updates: ["transcription": [
            "transcript": "Старый текст", "model": "gemini-1.5-flash"]])

        let fast = await fastBuild(url)
        XCTAssertEqual(fast.note.transcriptionProvider, "gemini")
        XCTAssertEqual(fast.note.transcriptionModel, "gemini-1.5-flash")
        let written = await MetadataRepository().metadata(for: url)
        let transcription = try XCTUnwrap(written["transcription"] as? [String: Any])
        XCTAssertEqual(transcription["provider"] as? String, "gemini")
        XCTAssertEqual(transcription["model"] as? String, "gemini-1.5-flash")
    }
}
