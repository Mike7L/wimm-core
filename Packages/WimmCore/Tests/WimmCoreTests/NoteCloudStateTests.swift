import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class NoteCloudStateTests: XCTestCase {
    private func entry(_ path: String, _ status: RecordingSyncStatus, tag: String? = nil, error: String? = nil) -> RecordingSyncEntry {
        RecordingSyncEntry(syncId: SyncRecordingID(), localRelativePath: path, status: status,
                           lastError: error, cloudChangeTag: tag)
    }

    private func states(_ entries: [RecordingSyncEntry]) -> NoteCloudStates {
        NoteCloudStates(RecordingSyncState(entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.syncId.rawValue, $0) })))
    }

    private func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/Library/Wimm/Recordings").appendingPathComponent(name)
    }

    func testLedgerStatusBecomesListState() {
        let states = states([
            entry("Recordings/Wimm_up.m4a", .uploaded, tag: "t"),
            entry("Recordings/Wimm_down.m4a", .downloaded),
            entry("Recordings/Wimm_new.m4a", .pendingUpload),
            entry("Recordings/Wimm_edited.m4a", .pendingUpload, tag: "t"),
            entry("Recordings/Wimm_bad.m4a", .failed, error: "quota"),
            entry("Recordings/Wimm_badEdit.m4a", .failed, tag: "t", error: "quota"),
            entry("Recordings/Wimm_gone.m4a", .pendingDelete),
        ])
        XCTAssertEqual(states.state(of: url("Wimm_up.m4a")), .inCloud)
        XCTAssertEqual(states.state(of: url("Wimm_down.m4a")), .inCloud)
        XCTAssertEqual(states.state(of: url("Wimm_new.m4a")), .waiting)
        XCTAssertEqual(states.state(of: url("Wimm_edited.m4a")), .inCloud, "an older version is already in the cloud")
        XCTAssertEqual(states.state(of: url("Wimm_bad.m4a")), .failed("quota"))
        XCTAssertEqual(states.state(of: url("Wimm_badEdit.m4a")), .inCloud)
        XCTAssertEqual(states.state(of: url("Wimm_gone.m4a")), .notQueued)
        XCTAssertEqual(states.state(of: url("Wimm_never.m4a")), .notQueued)
    }

    /// Old backfills queued the screenshot; until the next pass moves the
    /// entry, the audio itself is not in the cloud.
    func testEntryOnAnotherFileOfTheNoteIsWaiting() {
        let states = states([
            entry("Recordings/Wimm_shot.heic", .uploaded, tag: "t"),
            entry("Recordings/Wimm_grab_screen2.heic", .uploaded, tag: "t"),
        ])
        XCTAssertEqual(states.state(of: url("Wimm_shot.m4a")), .waiting)
        XCTAssertEqual(states.state(of: url("Wimm_grab.m4a")), .waiting)
        XCTAssertEqual(states.state(of: url("Wimm_shot.heic")), .inCloud)
    }

    func testWorstOfARun() {
        XCTAssertEqual(NoteCloudState.worst([.inCloud, .waiting, .inCloud]), .waiting)
        XCTAssertEqual(NoteCloudState.worst([.notQueued, .failed(nil)]), .failed(nil))
        XCTAssertEqual(NoteCloudState.worst([]), .inCloud)
    }
}
