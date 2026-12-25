import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmiOSApp

/// The Rust core linked into the app.
final class IOSRustSearchTests: XCTestCase {
    func testLinkedCoreReadsNotesInLocalTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lighthouse = folder.appendingPathComponent("Wimm_2026-01-02_11-00-00_AAAAAAAA.md")
        let harbour = folder.appendingPathComponent("Wimm_2026-07-02_12-00-00_BBBBBBBB.md")
        try "Ёлка у маяка".write(to: lighthouse, atomically: true, encoding: .utf8)
        try "Пристань".write(to: harbour, atomically: true, encoding: .utf8)

        let core = try XCTUnwrap(RustCore(.linked, base: root))
        let reader = try AlenaReader(core: core, surface: .phone, document: .text(""), search: false)
        struct Page: Decodable {
            struct Item: Decodable { let id: String, date: Date }
            let items: [Item], total: Int
        }
        struct Note: Decodable { let text: String }
        func read<Answer: Decodable>(_ name: String, _ arguments: [String: String]) throws -> Answer {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let text = try reader.read(name, arguments: String(decoding: JSONEncoder().encode(arguments), as: UTF8.self)).text
            return try decoder.decode(Answer.self, from: Data(text.utf8))
        }
        let found: Page = try read("search_notes", ["query": "елка"])
        XCTAssertEqual(found.total, 1)
        // A name's time is local: a core without the phone's time zone would be hours off,
        // in winter or in summer.
        let all: Page = try read("search_notes", ["since": "2026-01-01"])
        XCTAssertEqual(all.items.map(\.date), [harbour, lighthouse].map { FileStore.recordingDateFromFileName($0) })
        let note: Note = try read("read_note", ["id": XCTUnwrap(found.items.first?.id)])
        XCTAssertTrue(note.text.contains("Ёлка у маяка"))
    }
}
