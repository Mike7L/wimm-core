import XCTest
@testable import WimmDomain

final class NoteOriginTests: XCTestCase {
    /// The iPhone's recorder stamps a note before its file is there.
    func testAFirstWriteAndTheStampsStandSideBySide() throws {
        let url = try openTestLibrary().appendingPathComponent("Wimm_2026-07-19_10-00-00.m4a")
        let identity = RecordingIdentity()
        identity.persist(for: url, with: ["title": "Маяк"])
        NoteOrigin.stamp(url)
        RecordingInputDevice(name: "USB Microphone", transport: "usb").stamp(url)

        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: url))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(meta["recordingId"] as? String, identity.id.uuidString)
        XCTAssertEqual(meta["title"] as? String, "Маяк")
        XCTAssertEqual(meta["origin"] as? [String: String], NoteOrigin.metadataValue)
        XCTAssertEqual(meta["audioInput"] as? [String: String], ["name": "USB Microphone", "transport": "usb"])
    }
}
