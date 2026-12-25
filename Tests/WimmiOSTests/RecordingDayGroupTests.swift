import XCTest
@testable import WimmiOSApp

final class RecordingDayGroupTests: XCTestCase {
    private func recording(_ id: String, _ date: Date, _ kind: RecordingFacets.Kind = .voice) -> Recording {
        Recording(fileURL: URL(fileURLWithPath: "/tmp/\(id)"), timestamp: date, durationSeconds: 0, titlePreview: id,
                  facets: RecordingFacets(kind: kind, needsRun: false))
    }

    private func ids(_ items: [Recording], _ filter: RecordingFilter, found: Set<String>?, groupsPhotos: Bool = false) async -> [[String]]? {
        await RecordingDayGroup.groups(items, filter: filter, found: found, groupsPhotos: groupsPhotos)?.map { $0.rows.map(\.id) }
    }

    func testFoundAndAdmittedNotesByDayNewestFirst() async throws {
        let today = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600 * 12)
        let yesterday = today.addingTimeInterval(-86_400)
        let items = [recording("a.m4a", today), recording("b.jpg", today.addingTimeInterval(-60), .photo),
                     recording("c.jpg", today.addingTimeInterval(-90), .photo), recording("d.m4a", yesterday)]

        let all = await ids(items, .all, found: nil)
        XCTAssertEqual(all, [["a.m4a", "b.jpg", "c.jpg"], ["d.m4a"]])
        let found = await ids(items, .all, found: ["d.m4a", "b.jpg", "not-in-the-list.txt"])
        XCTAssertEqual(found, [["b.jpg"], ["d.m4a"]])
        let voice = await ids(items, .voice, found: ["b.jpg", "a.m4a"])
        XCTAssertEqual(voice, [["a.m4a"]])
        let none = await ids(items, .all, found: [])
        XCTAssertEqual(none, [], "a search without a hit is no empty search field")
        let runs = await ids(items, .all, found: nil, groupsPhotos: true)
        XCTAssertEqual(runs, [["a.m4a", "run-b.jpg"], ["d.m4a"]])
    }
}
