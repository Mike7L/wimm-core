import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioImageTextCatchUpTests: XCTestCase {
    private let shot = URL(fileURLWithPath: "/tmp/Wimm_2026-11-16_16-00-19_507D763F.heic")

    func testFreshScreenshotNeedsText() {
        XCTAssertTrue(StudioImageTextCatchUp.needsText(
            file: shot, meta: ["title": "Screenshot", "origin": ["source": "studio-screenshot"]]))
        XCTAssertTrue(StudioImageTextCatchUp.needsText(
            file: URL(fileURLWithPath: "/tmp/Wimm_2026-11-16_16-00-19_507D763F.PNG"), meta: [:]))
    }

    func testReadPictureIsDoneEvenWithoutText() {
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["ocr": ["text": ""]]))
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["ocr": ["text": "Меню"]]))
    }

    func testPictureWithTextFromElsewhereIsDone() {
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["transcription": "Текст с iPhone"]))
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["transcription": ["transcript": "Текст"]]))
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["document": ["text": "Текст"]]))
        XCTAssertTrue(StudioImageTextCatchUp.needsText(file: shot, meta: ["transcription": ["transcript": " "]]))
    }

    func testPlaceholderCaptionsStillNeedOCR() {
        for placeholder in ["Foto", "Photo", "Фото", "  foto \n"] {
            XCTAssertTrue(StudioImageTextCatchUp.needsText(file: shot, meta: ["transcription": placeholder]), placeholder)
        }
        XCTAssertFalse(StudioImageTextCatchUp.needsText(file: shot, meta: ["ocr": ["text": ""], "transcription": "Foto"]))
    }

    /// The file-only check reads a sidecar only for an image and answers what
    /// the check over the read sidecar answers.
    func testFileCheckMatchesTheSidecarCheck() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixtures: [(String, [String: Any]?)] = [
            ("fresh.heic", ["title": "Screenshot"]),
            ("bare.png", nil),
            ("read.heic", ["ocr": ["text": ""]]),
            ("typed.jpg", ["transcription": "Текст с iPhone"]),
            ("doc.webp", ["document": ["text": "Текст"]]),
            ("voice.m4a", [:]),
            ("note.txt", ["title": "Заметка"]),
            ("scan.pdf", nil),
        ]
        for (name, sidecar) in fixtures {
            let file = dir.appendingPathComponent(name)
            try Data([0]).write(to: file)
            if let sidecar {
                try JSONSerialization.data(withJSONObject: sidecar)
                    .write(to: FileStore.metadataURL(forRecordingURL: file))
            }
            XCTAssertEqual(StudioImageTextCatchUp.needsText(file),
                           StudioImageTextCatchUp.needsText(file: file, meta: StudioTranscriptCatchUp.sidecar(of: file)),
                           name)
        }
        XCTAssertTrue(StudioImageTextCatchUp.needsText(dir.appendingPathComponent("fresh.heic")))
        XCTAssertTrue(StudioImageTextCatchUp.needsText(dir.appendingPathComponent("bare.png")))
        XCTAssertFalse(StudioImageTextCatchUp.needsText(dir.appendingPathComponent("read.heic")))

        // A non-image with an unreadable sidecar is answered by its name alone.
        let audio = dir.appendingPathComponent("broken.m4a")
        try Data([0]).write(to: audio)
        try Data("{ not json".utf8).write(to: FileStore.metadataURL(forRecordingURL: audio))
        XCTAssertFalse(StudioImageTextCatchUp.needsText(audio))
    }

    func testOtherMediaIsSkipped() {
        for name in ["Wimm_2026-11-16_16-00-19_507D763F.m4a", "note.txt", "scan.pdf"] {
            XCTAssertFalse(StudioImageTextCatchUp.needsText(file: URL(fileURLWithPath: "/tmp/\(name)"), meta: [:]), name)
        }
    }
}
