import XCTest
@testable import WimmiOSApp

final class RecordingReadyCueTests: XCTestCase {
    func testCueWaitsForEntireADTSFrame() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([0xff, 0xf1, 0x50, 0x40, 0x01, 0x1f, 0xfc]).write(to: url)
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        XCTAssertFalse(RecordingReadyCue.hasCompleteFrame(in: reader))
        let writer = try FileHandle(forWritingTo: url)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([0]))
        try writer.close()
        XCTAssertTrue(RecordingReadyCue.hasCompleteFrame(in: reader))
    }
}
