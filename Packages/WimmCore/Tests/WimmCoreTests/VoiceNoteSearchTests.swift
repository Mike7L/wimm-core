import Foundation
import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class VoiceNoteSearchTests: XCTestCase {
    func testRefusesBeforeLibraryLoad() {
        XCTAssertThrowsError(try VoiceNoteSearch.search(.init(query: "корзина"), in: URL(fileURLWithPath: "/missing"),
                                                       isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
    }

    func testFirstPublicationReportsFailureAndRetriesEmptyLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        defer {
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent("blocked")
        try Data().write(to: dir)
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: dir)
        do {
            try await source.publishForVoiceSearch()
            XCTFail("Could not write the snapshot")
        } catch { }
        try FileManager.default.removeItem(at: dir)
        try await source.publishForVoiceSearch()
        let hits = try VoiceNoteSearch.search(.init(query: "калитка"), in: dir, isPrivate: { false })
        XCTAssertEqual(hits, [])
    }

    func testMappedSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        defer {
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 1...4 {
            let url = folder.appendingPathComponent("Wimm_2026-10-30_12-00-0\(i).txt")
            let text = "Секрет " + String(repeating: "я", count: 10000) + " Я оставил корзину у реки \(i)."
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: url)) {
                $0["recordingId"] = UUID().uuidString; return true
            }
        }
        let dir = VoiceNoteSearch.directory
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: dir)
        try await source.publishForVoiceSearch()
        var query = VoiceNoteSearch.Request(query: "Корзина")
        func search() throws -> [VoiceNoteSearch.Fragment] {
            try VoiceNoteSearch.search(query, in: dir, isPrivate: { false })
        }
        let rows = try search()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.first?.text.contains("корзину у реки 4") == true)
        XCTAssertFalse(rows.contains { $0.text.contains("Секрет") })
        query.limit = 1
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Wimm_2026-10-30_12-00-04.txt"))
        let next = try search()
        XCTAssertEqual(next.count, 1)
        XCTAssertTrue(next.first?.text.contains("реки 3") == true)
        query.until = "2026-10-29"
        XCTAssertTrue(try search().isEmpty)
        query.until = nil
        query.query = "?!"
        XCTAssertThrowsError(try search())
        query.query = "реки"
        let file = dir.appendingPathComponent(LibraryRecallSource.cacheFileName)
        try Data(contentsOf: file).dropLast().write(to: file)
        XCTAssertThrowsError(try search())
    }
}
