import XCTest
@testable import WimmStudio

final class StudioBuildQueueTests: XCTestCase {
    func testForegroundChangesAcrossStepsAndLargeNotes() throws {
        let paths = (0..<134).map(String.init)
        let readings = Dictionary(uniqueKeysWithValues: paths.enumerated().map {
            ($0.element, StudioNoteStamps(low: UInt64($0.offset), high: 0))
        })
        var queue = StudioBuildQueue(small: Array(paths.prefix(131)), large: Array(paths.suffix(3)),
                                     readings: readings, index: nil)
        queue.discard(["0", "0", "new"])
        let first = try XCTUnwrap(queue.next())
        XCTAssertEqual(first.width, 2)
        XCTAssertEqual(first.paths, Array(paths[1...128]))
        XCTAssertEqual(first.readings, readings.filter { first.paths.contains($0.key) })
        XCTAssertEqual(queue.count, 5)

        queue.discard(["130", "132"])
        XCTAssertEqual(queue.next()?.paths, ["129"])
        for path in ["131", "133"] {
            let step = try XCTUnwrap(queue.next())
            XCTAssertEqual(step.width, 1)
            XCTAssertEqual(step.paths, [path])
            XCTAssertEqual(step.readings[path], readings[path])
        }
        XCTAssertEqual(queue.count, 0)
        XCTAssertNil(queue.next())
    }
}
