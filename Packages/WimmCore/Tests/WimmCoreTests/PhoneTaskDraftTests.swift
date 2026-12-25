import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// Task drafts from Rust to Studio. Which note is a draft is tested in Rust.
final class PhoneTaskDraftTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    /// An invented note as the phone relay leaves it (`phone_create.rs`).
    @discardableResult
    private func save(_ text: String, kind: String = "task-draft", after seconds: TimeInterval) throws -> URL {
        let identity = RecordingIdentity(createdAt: start.addingTimeInterval(seconds))
        let file = FileStore.recordingsDirectory().appendingPathComponent(identity.fileName(extension: "md", idLength: 32))
        try Data(text.utf8).write(to: file)
        try putSidecar([
            RecordingIdentity.metadataKey: identity.id.uuidString,
            "createdAt": ISO8601.string(from: identity.createdAt),
            "origin": ["source": "agent-discussion", "channel": "phone-relay", "kind": kind, "client": "claude"],
        ], for: file)
        return file
    }

    func testWaitingDraftsAreToldOldestFirst() throws {
        _ = try openTestLibrary()
        let second = try save("Второе: полить герань на веранде.", after: 700)
        let first = try save("Первое: купить рассаду у рынка.", after: 0)
        try save("Давнее: починить скворечник.", after: -90_000)
        let plain = try save("У зелёной калитки семь ступеней.", kind: "note", after: 10)

        let now = start.addingTimeInterval(1_500)
        let waiting = try PhoneTaskDraft.waiting(now: now)
        XCTAssertEqual(waiting.map(\.file.lastPathComponent), [first, second].map(\.lastPathComponent))
        XCTAssertEqual(waiting.first?.text, "Первое: купить рассаду у рынка.")
        XCTAssertEqual(waiting.first?.created, start)
        XCTAssertEqual(waiting.first?.client, "claude")
        XCTAssertEqual(try PhoneTaskDraft.waiting(among: [second, plain], now: now), [waiting[1]])
        XCTAssertEqual(try PhoneTaskDraft.waiting(now: start.addingTimeInterval(PhoneTaskDraft.lifetime)), [waiting[1]])
    }

    func testDraftsThatCannotBeReadAreNotNone() throws {
        XCTAssertThrowsError(try PhoneTaskDraft.waiting(core: nil))
    }
}
