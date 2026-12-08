import XCTest
@testable import WimmDomain

/// Launch recovery reads only recordings created since the last scan began,
/// and the next window reaches back to any recording a scan left open.
final class RecordingRecoveryWindowTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wimm-recovery-window-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
    }

    override func tearDown() {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: base)
    }

    private func unfinishedRecording(_ name: String, createdAt: Date) throws -> URL {
        let url = FileStore.recordingsDirectory().appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data("a".utf8))
        try FileManager.default.setAttributes([.creationDate: createdAt], ofItemAtPath: url.path)
        var metadata = RecordingMetadata(recordingURL: url)
        metadata.isComplete = false
        try metadata.save()
        return url
    }

    func testWindowSkipsRecordingsCreatedBeforeIt() throws {
        let now = Date()
        let old = try unfinishedRecording("Wimm_2026-12-01_10-00-00_aaaaaaaa.m4a", createdAt: now.addingTimeInterval(-7 * 86_400))
        let recent = try unfinishedRecording("Wimm_2026-12-08_10-00-00_bbbbbbbb.m4a", createdAt: now.addingTimeInterval(-60))

        XCTAssertEqual(RecordingRecovery.incompleteRecordings(createdSince: now.addingTimeInterval(-3600)).map(\.lastPathComponent),
                       [recent.lastPathComponent])
        // Without a window (first scan of a build) every one is checked.
        XCTAssertEqual(Set(RecordingRecovery.incompleteRecordings().map(\.lastPathComponent)),
                       [old.lastPathComponent, recent.lastPathComponent])
    }

    func testNextWindowReachesBackToARecordingLeftOpen() throws {
        let scanStart = Date()
        let liveStart = scanStart.addingTimeInterval(-2 * 3600)
        let live = try unfinishedRecording("Wimm_2026-12-08_08-00-00_cccccccc.m4a", createdAt: liveStart)

        XCTAssertEqual(RecordingRecovery.nextScanStart(scanStartedAt: scanStart, keptOpen: []), scanStart)
        let next = try XCTUnwrap(RecordingRecovery.nextScanStart(scanStartedAt: scanStart, keptOpen: [live]))
        XCTAssertEqual(next.timeIntervalSince1970, liveStart.timeIntervalSince1970, accuracy: 1)
        // A crash of that recording is inside the next scan's window.
        let since = next.addingTimeInterval(-RecordingRecovery.scanMargin)
        XCTAssertEqual(RecordingRecovery.incompleteRecordings(createdSince: since).map(\.lastPathComponent),
                       [live.lastPathComponent])

        let missing = FileStore.recordingsDirectory().appendingPathComponent("gone.m4a")
        XCTAssertNil(RecordingRecovery.nextScanStart(scanStartedAt: scanStart, keptOpen: [missing]),
                     "a file without a date makes the next scan check everything")
    }
}
