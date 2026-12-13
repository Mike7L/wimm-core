import Foundation
import XCTest
import WimmInfrastructure

final class VoiceTaskProbeTests: XCTestCase {
    func testReceiptSurvivesSeparateReadsUntilExpiry() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let now = Date()
        let created = try VoiceTaskProbe.execute(.create, in: file, now: now)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(created.utf8)) as? [String: Any])
        XCTAssertNil(json["code"])
        let id = try XCTUnwrap(json["id"] as? Int)
        XCTAssertTrue((100000...999999).contains(id))
        let reply = try VoiceTaskProbe.execute(.read(id), in: file, now: now.addingTimeInterval(599))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        XCTAssertTrue((1000...9999).contains(try XCTUnwrap(result["code"] as? Int)))
        XCTAssertEqual(result["id"] as? Int, id)
        XCTAssertFalse(try VoiceTaskProbe.execute(.read(id), in: file, now: now.addingTimeInterval(600)).contains("code"))
    }
}
