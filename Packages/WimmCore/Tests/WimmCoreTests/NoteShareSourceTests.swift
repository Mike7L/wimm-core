import XCTest
@testable import WimmDomain

/// Rust writes `shareSource` (`share_import.rs`); the app reads and shows it.
final class NoteShareSourceTests: XCTestCase {
    private func source(_ fields: [String: Any]) -> NoteShareSource? {
        NoteShareSource(metadata: [NoteShareSource.metadataKey: fields])
    }

    func testReadsWhatTheImportWrote() throws {
        let source = try XCTUnwrap(source([
            "app": "Voice Memos", "fileName": "Kitchen.m4a", "date": "2026-10-01T08:30:00Z",
            "dateBasis": "embedded", "sharedAt": "2026-10-19T10:00:00Z",
        ]))
        XCTAssertEqual(source, NoteShareSource(
            app: "Voice Memos", fileName: "Kitchen.m4a", date: ISO8601.date(from: "2026-10-01T08:30:00Z"),
            dateBasis: .embedded, sharedAt: ISO8601.date(from: "2026-10-19T10:00:00Z")))
        XCTAssertEqual(source.displayString, "Voice Memos")
        XCTAssertNil(NoteShareSource(metadata: [:]))
    }

    func testLinkShowsItsSiteAndAFileItsName() {
        XCTAssertEqual(source(["url": "https://www.example.com/a?b=1", "title": "Page"])?.displayString, "example.com")
        XCTAssertEqual(source(["fileName": "Report.pdf"])?.displayString, "Report.pdf")
    }
}
