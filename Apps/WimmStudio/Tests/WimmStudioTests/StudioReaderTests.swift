import WimmDomain
import WimmInfrastructure
import XCTest

/// The bundled core as Studio loads it and as Alyona reads through it.
final class StudioReaderTests: XCTestCase {
    private struct Page: Decodable {
        struct Item: Decodable { let id: String }
        let items: [Item]
        let total: Int
    }

    private func reader() throws -> AlenaReader {
        try AlenaReader(core: RustCore.current, surface: .studio, document: .text(""), search: false)
    }

    private func search(_ query: String, in reader: AlenaReader) throws -> Page {
        let text = try reader.read("search_notes", arguments: "{\"query\":\"\(query)\"}").text
        return try JSONDecoder().decode(Page.self, from: Data(text.utf8))
    }

    func testAFailedLoadSaysWhy() {
        let missing = URL(fileURLWithPath: "/nonexistent/libwimm_core.dylib")
        XCTAssertThrowsError(try RustCore.Functions(library: missing)) {
            XCTAssertTrue($0.localizedDescription.contains("libwimm_core.dylib"), $0.localizedDescription)
        }
        // A library of the system, without our functions.
        XCTAssertThrowsError(try RustCore.Functions(library: URL(fileURLWithPath: "/usr/lib/libz.dylib"))) {
            XCTAssertEqual($0.localizedDescription, "no function wimm_core_open_v1")
        }
    }

    func testAnOpenReaderKeepsItsNotesWhenTheIdleOnesAreDropped() async throws {
        let note = try openTestLibrary().appendingPathComponent("Wimm_2026-01-02_10-00-00_AAAAAAAA.txt")
        try "маяк".write(to: note, atomically: true, encoding: .utf8)
        let first = try reader()
        XCTAssertEqual(try search("маяк", in: first).total, 1)
        let notes = AlenaNotes(core: try XCTUnwrap(RustCore.current), idleSeconds: 0.05)
        notes.used()
        try "порт".write(to: note, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try search("маяк", in: first).total, 1, "one question sees one state of the notes")
        XCTAssertEqual(try search("порт", in: reader()).total, 1)
        first.close()
        XCTAssertThrowsError(try search("маяк", in: first)) { XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "not_open")) }
    }

    /// `scripts/benchmark_studio_search.sh` runs it on an invented library of 3000 notes.
    func testSearchBenchmark() throws {
        guard ProcessInfo.processInfo.environment["WIMM_BENCH_SEARCH"] != nil else { throw XCTSkip("Benchmark only") }
        let root = StoragePaths.baseDirectory()
        RustCore.current = try builtCore(at: root)
        defer { RustCore.current = nil }
        let reader = try reader()
        var times: [Double] = []
        let queries = ["маяк", "порт журнал", "архив", "парус"]
        var results: [String: [String]] = [:]
        for i in 0...40 {
            let query = queries[i % queries.count]
            let before = ProcessInfo.processInfo.systemUptime
            let page = try search(query, in: reader)
            times.append((ProcessInfo.processInfo.systemUptime - before) * 1000)
            XCTAssertEqual(page.items.count, 10)
            let signature = [String(page.total)] + page.items.map(\.id)
            if let old = results[query] { XCTAssertEqual(old, signature) }
            results[query] = signature
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let report: [String: Any] = ["first": times[0], "warm": Array(times.dropFirst()), "rss": usage.ru_maxrss, "results": results]
        try JSONSerialization.data(withJSONObject: report).write(to: root.appendingPathComponent("search.json"))
    }
}
