import XCTest
@testable import WimmInfrastructure

/// One sync pass asks where the document is three times (document, review
/// queue, secretary workspace); the bookmark is resolved once for all three.
final class PersonalDocumentBookmarkCacheTests: XCTestCase {
    func testAResolvedBookmarkAnswersForAMomentAndOnlyForItself() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = folder.appendingPathComponent("me_structured.md")
        try Data("# Doc".utf8).write(to: document)

        let bookmark = Data("bookmark-a".utf8)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var cache = PersonalDocumentLocation.ResolvedBookmark()
        XCTAssertNil(cache.url(for: bookmark, now: now), "nothing resolved yet")
        cache.remember(document, for: bookmark, now: now)

        XCTAssertEqual(cache.url(for: bookmark, now: now.addingTimeInterval(2)), document)
        XCTAssertNil(cache.url(for: Data("bookmark-b".utf8), now: now.addingTimeInterval(2)), "another bookmark is resolved itself")
        XCTAssertNil(cache.url(for: bookmark, now: now.addingTimeInterval(PersonalDocumentLocation.ResolvedBookmark.lifetime)),
                     "the next pass resolves again and finds a moved document")
        XCTAssertNil(cache.url(for: bookmark, now: now.addingTimeInterval(-1)), "a clock that went back")

        try FileManager.default.removeItem(at: document)
        XCTAssertNil(cache.url(for: bookmark, now: now.addingTimeInterval(2)), "a file that is gone is resolved again")
        XCTAssertLessThan(PersonalDocumentLocation.ResolvedBookmark.lifetime, 15, "shorter than the poll")
    }
}
