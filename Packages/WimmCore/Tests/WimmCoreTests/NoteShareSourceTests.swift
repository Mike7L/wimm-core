import XCTest
import WimmDomain

final class NoteShareSourceTests: XCTestCase {
    func testAnAppIsNamedALinkShowsItsSiteAndAFileItsName() {
        XCTAssertEqual(NoteShareSource(app: "Voice Memos", fileName: "Kitchen.m4a").displayString, "Voice Memos")
        XCTAssertEqual(NoteShareSource(url: URL(string: "https://www.example.com/a?b=1"), title: "Page").displayString, "example.com")
        XCTAssertEqual(NoteShareSource(fileName: "Report.pdf").displayString, "Report.pdf")
        XCTAssertNil(NoteShareSource().displayString)
    }
}
