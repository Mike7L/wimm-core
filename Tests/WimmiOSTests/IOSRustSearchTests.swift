import XCTest
import WimmDomain
import WimmInfrastructure
import WimmSecretary
@testable import WimmiOSApp

/// The linked Rust core on a physical iPhone; a simulator build has no library.
final class IOSRustSearchTests: XCTestCase {
    func testSimulatorBuildSaysItCannotReadNotes() async throws {
        #if targetEnvironment(simulator)
        let source = URL(fileURLWithPath: "/question")
        let tools = VikContextTools(document: "", source: source, isAllowed: { true },
                                    reader: IOSRustSearch.reader(excluding: source))
        let result = try await tools.read("search_notes", arguments: #"{"query":"маяк"}"#)
        XCTAssertTrue(result.hasPrefix("error:") && result.contains("core_missing"), result)
        #else
        throw XCTSkip("Simulator only")
        #endif
    }

    func testLinkedCoreReadsNotesAsSwiftDoes() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone only")
        #else
        let search = try XCTUnwrap(IOSRustSearch.shared)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lighthouse = folder.appendingPathComponent("Wimm_2026-01-02_11-00-00_AAAAAAAA.md")
        let harbour = folder.appendingPathComponent("Wimm_2026-07-02_12-00-00_BBBBBBBB.md")
        try "Ёлка у маяка".write(to: lighthouse, atomically: true, encoding: .utf8)
        try "Пристань".write(to: harbour, atomically: true, encoding: .utf8)

        let reader = search.reader(base: root, excluding: root.appendingPathComponent("question"))
        let found = try await reader.search("елка", nil, .distantFuture, 0, 10)
        XCTAssertEqual(found.total, 1)
        let all = try await reader.search("", nil, .distantFuture, 0, 10)
        // A name's time is local: a core without the phone's time zone would be hours off,
        // in winter or in summer.
        XCTAssertEqual(all.items.map(\.date), [harbour, lighthouse].map { FileStore.recordingDateFromFileName($0) })
        let id = try XCTUnwrap(found.items.first?.id)
        let note = try await reader.read(id, .distantFuture)
        XCTAssertEqual(note?.text, "Ёлка у маяка")
        await search.evict()
        let retained = await search.hasCache
        XCTAssertFalse(retained)
        #endif
    }
}
