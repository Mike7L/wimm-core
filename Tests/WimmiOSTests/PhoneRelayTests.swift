import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmiOSApp

final class PhoneRelayTests: XCTestCase {
    func testEmbeddedServiceAndLocalSearch() async throws {
        let appex = try XCTUnwrap(Bundle.main.builtInPlugInsURL).appendingPathComponent("WimmNotificationService.appex")
        let info = try XCTUnwrap(Bundle(url: appex)?.infoDictionary?["NSExtension"] as? [String: String])
        XCTAssertEqual(info["NSExtensionPointIdentifier"], "com.apple.usernotifications.service")
        guard StoragePaths.isTestProcess, !PrivateMode.isEnabled else { throw XCTSkip("Isolated test library required") }
        let notes = try available(PhoneNotes.shared)
        let folder = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Wimm_2026-10-30_12-00-05.txt")
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        try "У абрикосовой калитки девять ступеней.".write(to: file, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: sidecar)
        }
        try FileStore.mutateSidecar(at: sidecar) { $0["recordingId"] = UUID().uuidString; return true }
        let published = try await notes.publish()
        let attrs = try FileManager.default.attributesOfItem(atPath: published.path)
        XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        let request = try JSONDecoder().decode(PhoneNotes.SearchRequest.self, from: Data(#"{"query":"калитки","limit":1}"#.utf8))
        XCTAssertTrue(try notes.search(request).snippets.first?.contains("девять ступеней") == true)
    }

    private func available(_ notes: PhoneNotes?) throws -> PhoneNotes {
        guard let notes else { throw XCTSkip("The simulator has no Rust core") }
        return notes
    }
}
