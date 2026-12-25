import XCTest
import WimmDomain

final class NoteContentTests: XCTestCase {
    func testKindByExtension() {
        func kind(_ name: String) -> NoteContent.Kind { NoteContent.kind(of: URL(fileURLWithPath: "/tmp/\(name)")) }
        XCTAssertEqual(kind("a.m4a"), .audio)
        XCTAssertEqual(kind("a.PDF"), .pdf)
        for ext in ["heic", "heif", "tif"] { XCTAssertEqual(kind("a.\(ext)"), .image, ext) }
        for ext in ["txt", "md", "markdown"] { XCTAssertEqual(kind("a.\(ext)"), .text, ext) }
        XCTAssertEqual(kind("a.docx"), .document)
    }
}
