import XCTest
import WimmDocumentUI
@testable import WimmiOSApp

final class DocumentFeedStoreTests: XCTestCase {
    func testUnreadableStateIsSetAsideBeforeTheFirstSave() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        setenv("WIMM_BASE_DIR", base.path, 1)
        defer {
            unsetenv("WIMM_BASE_DIR")
            try? FileManager.default.removeItem(at: base)
        }
        let store = DocumentFeedStore()
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let damaged = Data(#"{"seenBlocks":["маяк""#.utf8)
        try damaged.write(to: store.directory.appendingPathComponent("feed-state.json"))

        XCTAssertEqual(store.state(), DocumentFeedState())
        let state = DocumentFeedState(seenBlocks: ["новый"])
        store.saveState(state)
        XCTAssertEqual(store.state(), state)
        let kept = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("feed-state.json.unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [damaged])
    }
}
