import XCTest
import WimmDocumentUI
import WimmInfrastructure

final class NoteListLogicTests: XCTestCase {
    func testDocumentSearchFindsBodyBlocksWithTheirHeadingPath() async throws {
        try useBuiltCore()
        let document = try await PersonalDocument(text: """
        # Квартира

        ## Ремонт кухни

        Смету пришлют до пятницы; плитку берём ту же, что в ванной.

        # Здоровье

        Повторный анализ — в декабре.
        """)
        let hits = DocumentSearch.hits(in: document, query: "  ПЛИТКУ ")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].path, ["Квартира", "Ремонт кухни"])
        XCTAssertEqual(hits[0].match, "плитку")
        XCTAssertTrue(hits[0].before.hasSuffix("пятницы; "))
        XCTAssertTrue(hits[0].after.hasPrefix(" берём"))

        let health = DocumentSearch.hits(in: document, query: "декабре")
        XCTAssertEqual(health.first?.path, ["Здоровье"], "A new top heading replaces the old path")
        XCTAssertTrue(DocumentSearch.hits(in: document, query: "Ремонт").isEmpty, "Headings are not hits")
        XCTAssertTrue(DocumentSearch.hits(in: document, query: "   ").isEmpty)
    }

    func testPhotoRunsGroupOnlyNeighbours() {
        let items = ["v1", "p1", "p2", "p3", "t1", "p4", "v2"]
        let rows = PhotoRuns.rows(items) { $0.hasPrefix("p") }
        let shape = rows.map { row -> String in
            switch row {
            case .single(let item): item
            case .run(let run): run.joined(separator: "+")
            }
        }
        XCTAssertEqual(shape, ["v1", "p1+p2+p3", "t1", "p4", "v2"])
    }

    func testRunTilesShowUpToThreeThenTwoAndTheRest() {
        XCTAssertEqual(PhotoRuns.smallTiles(count: 2).shown, 1)
        XCTAssertEqual(PhotoRuns.smallTiles(count: 4).shown, 3)
        XCTAssertEqual(PhotoRuns.smallTiles(count: 4).more, 0)
        let eight = PhotoRuns.smallTiles(count: 8)
        XCTAssertEqual(eight.shown, 2)
        XCTAssertEqual(eight.more, 5, "1 in the square + 2 small + 5 = 8")
    }

    func testNearbyIsTenMinutesEitherSideWithoutTheNoteItself() {
        let start = Date(timeIntervalSinceReferenceDate: 10_000)
        let items: [(String, Date)] = [
            ("self", start), ("before", start - 600), ("tooEarly", start - 601),
            ("after", start + 300), ("tooLate", start + 700),
        ]
        let nearby = NearbyNotes.nearby(items, around: start, excluding: { $0.0 == "self" }, date: \.1)
        XCTAssertEqual(nearby.map(\.0), ["before", "after"])
    }
}
