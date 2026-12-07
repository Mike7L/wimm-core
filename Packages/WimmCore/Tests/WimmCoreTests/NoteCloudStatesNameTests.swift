import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// The badges take a ledger file's name from its path string; they used to
/// make a `URL` of each library-relative path, which asked the system for the
/// working directory and probed the disk for every one of ~10 000 entries.
final class NoteCloudStatesNameTests: XCTestCase {
    func testNamesAndBasesAreWhatAURLOfThePathGave() {
        let paths = [
            "Recordings/Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a",
            "Recordings/Wimm_2026-11-11_10-00-01_BBBBBBBB.heic",
            "Recordings/Wimm_2026-11-11_10-00-02_CCCCCCCC_screen2.png",
            "Recordings/Angebot.final.pdf",
            "Recordings/nested/",
            "/Users/someone/Library/Wimm/Recordings/absolute.txt",
            "plain.m4a",
        ]
        for path in paths {
            let entry = RecordingSyncEntry(syncId: SyncRecordingID(), localRelativePath: path, status: .pendingUpload)
            let states = NoteCloudStates(RecordingSyncState(entries: [entry.syncId.rawValue: entry]))
            // The old reading of the same path.
            let old = URL(fileURLWithPath: path)
            let base = FileStore.previewImageSessionBase(old) ?? old.deletingPathExtension().lastPathComponent
            let folder = URL(fileURLWithPath: "/elsewhere", isDirectory: true)
            XCTAssertEqual(states.state(of: folder.appendingPathComponent(old.lastPathComponent)), .waiting, path)
            // Another file of the same note finds the entry through its base.
            XCTAssertEqual(states.state(of: folder.appendingPathComponent(base + ".other")), .waiting, path)
            XCTAssertEqual(states.state(of: folder.appendingPathComponent("unrelated.m4a")), .notQueued, path)
        }
    }

    func testAnEmptyPathIsNoNote() {
        let entry = RecordingSyncEntry(syncId: SyncRecordingID(), localRelativePath: "", status: .pendingUpload)
        XCTAssertTrue(NoteCloudStates(RecordingSyncState(entries: [entry.syncId.rawValue: entry])).isEmpty)
    }
}
