import XCTest
@testable import WimmDomain

final class NoteOriginTests: XCTestCase {
    // MARK: - displayString

    func testDisplayStringFromFullOrigin() {
        let meta: [String: Any] = ["origin": ["platform": "macOS", "device": "Michas-MacBook-Pro"]]
        XCTAssertEqual(
            NoteOrigin.displayString(metadata: meta, fileName: "Wimm_2026-07-19_10-00-00.m4a"),
            "macOS · Michas-MacBook-Pro"
        )
    }

    func testDisplayStringCollapsesEqualPlatformAndDevice() {
        let meta: [String: Any] = ["origin": ["platform": "iPhone", "device": "iPhone"]]
        XCTAssertEqual(NoteOrigin.displayString(metadata: meta, fileName: "x.m4a"), "iPhone")
    }

    func testDisplayStringPlatformOnly() {
        let meta: [String: Any] = ["origin": ["platform": "iPad"]]
        XCTAssertEqual(NoteOrigin.displayString(metadata: meta, fileName: "x.m4a"), "iPad")
    }

    func testDisplayStringFallsBackToRecordingPrefix() {
        XCTAssertEqual(
            NoteOrigin.displayString(metadata: [:], fileName: "recording_2026-07-19T10:00:00Z.m4a"),
            "iPhone"
        )
    }

    func testDisplayStringUnknownForAmbiguousWimmPrefix() {
        XCTAssertNil(
            NoteOrigin.displayString(metadata: [:], fileName: "Wimm_2026-07-19_10-00-00.m4a")
        )
    }

    // MARK: - stamp + sidecar interplay

    func testInputDeviceAppearsAlongsideRecordingOrigin() {
        let meta: [String: Any] = [
            "origin": ["platform": "macOS", "device": "MacBook"],
            "audioInput": ["name": "AirPods Pro", "transport": "bluetooth"]
        ]
        XCTAssertEqual(NoteOrigin.displayString(metadata: meta, fileName: "x.m4a"),
                       "macOS · MacBook · AirPods Pro")
        XCTAssertNil(RecordingInputDevice.displayName(metadata: ["audioInput": ["name": "  "]]))
    }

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
