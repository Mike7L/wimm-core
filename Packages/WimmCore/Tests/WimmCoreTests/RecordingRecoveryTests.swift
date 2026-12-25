import XCTest
@testable import WimmDomain
@testable import WimmInfrastructure

final class RecordingRecoveryTests: XCTestCase {
    func testRecoveryFindsOnlyIncompleteAudioOriginals() throws {
        let dir = try openTestLibrary()
        let open = dir.appendingPathComponent("Wimm_2026-11-21_10-00-00_aaaaaaaa.m4a")
        let done = dir.appendingPathComponent("Wimm_2026-11-21_11-00-00_bbbbbbbb.m4a")
        for url in [open, done] { FileManager.default.createFile(atPath: url.path, contents: Data("a".utf8)) }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("Wimm_2026-11-21_10-00-00_aaaaaaaa_micro.m4a").path, contents: Data("m".utf8))
        try putSidecar(recorderState(of: open, transcription: "как услышано", isComplete: false), for: open)
        try putSidecar(recorderState(of: done, isComplete: true), for: done)

        XCTAssertEqual(RecordingRecovery.incompleteRecordings().map(\.lastPathComponent), [open.lastPathComponent])
        try RecordingRecovery.markAsComplete(open)
        XCTAssertTrue(RecordingRecovery.incompleteRecordings().isEmpty)
        // The live text of an old build, a plain string, is still the note's text.
        let closed = try RecordingMetadata.load(for: open)
        XCTAssertEqual(closed.transcription, "как услышано")
        XCTAssertEqual(closed.duration, 4)
        XCTAssertEqual(closed.timestamp, ISO8601.date(from: "2026-12-01T10:00:00Z"))
    }
}
