import XCTest
import WimmDomain
import WimmInfrastructure
import WimmSecretary
@testable import WimmStudio

final class RustStudioSearchTests: XCTestCase {
    private func bindings(idleSeconds: TimeInterval = 900) throws -> RustStudioSearch {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("Run scripts/benchmark_studio_search.sh")
        }
        return try RustStudioSearch(url: URL(fileURLWithPath: path), idleSeconds: idleSeconds)
    }

    func testAFailedLoadSaysWhy() {
        let missing = URL(fileURLWithPath: "/nonexistent/libwimm_core.dylib")
        XCTAssertThrowsError(try RustStudioSearch(url: missing)) {
            XCTAssertTrue($0.localizedDescription.contains("libwimm_core.dylib"), $0.localizedDescription)
        }
        // A library of the system, without our functions.
        XCTAssertThrowsError(try RustStudioSearch(url: URL(fileURLWithPath: "/usr/lib/libz.dylib"))) {
            XCTAssertEqual($0.localizedDescription, "no function wimm_core_open_v1")
        }
    }

    func testStudioKeywordSearch() async throws {
        let api = try bindings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func file(_ i: Int) -> URL {
            dir.appendingPathComponent(String(format: "Wimm_2026-01-02_00-00-%02d_AAAAAAAA.md", i))
        }
        for i in 0...13 { try "Ёлка маяк".write(to: file(i), atomically: true, encoding: .utf8) }
        let source = dir.appendingPathComponent("current.txt")
        try "Ёлка маяк".write(to: source, atomically: true, encoding: .utf8)
        let reader = api.reader(base: root, excluding: source)
        let tools = VikContextTools(document: "", source: source, asOf: Date.distantFuture,
                                    isAllowed: { true }, reader: reader)
        let args = #"{"query":"елка","since":"2026-01-02T00:00:02","until":"2026-01-02T00:00:13"}"#
        func page(_ arguments: String) async throws -> VikContextTools.SearchPage {
            let text = try await tools.read("search_notes", arguments: arguments)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(VikContextTools.SearchPage.self, from: Data(text.utf8))
        }
        let first = try await page(args)
        XCTAssertEqual(first.items.count, 10)
        XCTAssertEqual(first.total, 11)
        try "Ёлка".write(to: file(14), atomically: true, encoding: .utf8)
        let second = try await page(String(args.dropLast()) + #","offset":10}"#)
        XCTAssertEqual(second.items.count, 1)
        XCTAssertFalse(first.items.contains { $0.id == second.items.first?.id })
        let all = try await page(#"{"query":"елка"}"#)
        XCTAssertEqual(all.total, 14, "exclude current file and freeze the exchange")
        await api.evict()
        let denied = VikContextTools(document: "", source: source, isAllowed: { false },
                                     reader: api.reader(base: root, excluding: source))
        do { _ = try await denied.read("search_notes", arguments: args); XCTFail("must refuse") }
        catch is CancellationError {}
        let retained = await api.hasCache
        XCTAssertFalse(retained)
    }

    func testRustReadsAndDatesShareSearchSnapshot() async throws {
        let api = try bindings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = dir.appendingPathComponent("Wimm_2026-01-01_12-00-00_AAAAAAAA.md")
        let prior = dir.appendingPathComponent("Wimm_2026-01-02_11-00-00_BBBBBBBB.md")
        let source = dir.appendingPathComponent("Wimm_2026-01-02_12-00-00_CCCCCCCC.md")
        let future = dir.appendingPathComponent("Wimm_2026-01-02_13-00-00_DDDDDDDD.md")
        try ("маяк " + String(repeating: "я", count: 12500) + " финиш").write(to: old, atomically: true, encoding: .utf8)
        try "пристань".write(to: prior, atomically: true, encoding: .utf8)
        for url in [source, future] { try "завтра".write(to: url, atomically: true, encoding: .utf8) }
        let now = try XCTUnwrap(FileStore.recordingDateFromFileName(source))
        let tools = VikContextTools(document: "", source: source, asOf: now, isAllowed: { true },
                                    files: { XCTFail("Swift file listing"); return [] },
                                    load: { _ in XCTFail("Swift subset"); return RecallLibrary([]) },
                                    library: { XCTFail("Swift library"); return nil },
                                    reader: api.reader(base: root, excluding: source), replies: { _ in [] })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func list(_ name: String, _ args: String = "{}") async throws -> [String] {
            let text = try await tools.read(name, arguments: args)
            return try decoder.decode(VikContextTools.SearchPage.self, from: Data(text.utf8)).items.map(\.id)
        }
        let hits = try await list("search_notes", #"{"query":"маяк"}"#)
        let id = try XCTUnwrap(hits.first)
        let extra = dir.appendingPathComponent("Wimm_2026-01-02_11-30-00_EEEEEEEE.md")
        try "лишняя".write(to: extra, atomically: true, encoding: .utf8)
        let period = try await list("search_notes", #"{"since":"2026-01-01","until":"2026-01-01"}"#)
        XCTAssertEqual(period, [id])
        let first = try await tools.read("read_note", arguments: #"{"id":"\#(id.prefix(12))"}"#)
        XCTAssertTrue(first.contains("маяк"))
        let second = try await tools.read("read_note", arguments: #"{"id":"\#(id)","offset":12000}"#)
        XCTAssertTrue(second.contains("финиш"))
        let today = try await list("notes_today")
        let hour = try await list("notes_last_hour")
        XCTAssertEqual(today.count, 1)
        XCTAssertEqual(today, hour)
        let previous = try await tools.read("previous_note", arguments: "{}")
        XCTAssertTrue(previous.contains("пристань"))
        for ref in [source.lastPathComponent, future.lastPathComponent, "unknown", ""] {
            let missing = try await tools.read("read_note", arguments: #"{"id":"\#(ref)"}"#)
            XCTAssertTrue(missing.hasPrefix("not_found"))
        }
        let log = try await tools.sessionLog(since: now.addingTimeInterval(-90000), byteLimit: 100)
        XCTAssertTrue(log.contains("пристань"))
        XCTAssertTrue(log.contains("ещё 1"))
        XCTAssertFalse(log.contains("лишняя"))
    }

    func testSharedSearchCache() async throws {
        let api = try bindings(idleSeconds: 0.2)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("Recordings")
        let other = root.appendingPathComponent("second")
        for folder in [dir, other.appendingPathComponent("Recordings")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let a = dir.appendingPathComponent("alpha.md")
        let b = dir.appendingPathComponent("beta.md")
        try "маяк".write(to: a, atomically: true, encoding: .utf8)
        try "море".write(to: b, atomically: true, encoding: .utf8)
        let old = api.reader(base: root, excluding: b)
        let initial = try await old.search("маяк", nil, .distantFuture, 0, 10)
        XCTAssertEqual(initial.total, 1)
        let cached = await api.hasCache
        XCTAssertTrue(cached)
        try "порт".write(to: a, atomically: true, encoding: .utf8)
        let next = api.reader(base: root, excluding: a)
        let visible = try await next.search("море", nil, .distantFuture, 0, 10)
        XCTAssertEqual(visible.total, 1)
        let changed = api.reader(base: root, excluding: b)
        let current = try await changed.search("порт", nil, .distantFuture, 0, 10)
        XCTAssertEqual(current.total, 1)
        let separate = api.reader(base: other, excluding: b)
        let empty = try await separate.search("порт", nil, .distantFuture, 0, 10)
        XCTAssertEqual(empty.total, 0)
        for _ in 0..<50 {
            if await !api.hasCache { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let retained = await api.hasCache
        XCTAssertFalse(retained)
        let original = try await old.search("маяк", nil, .distantFuture, 0, 10)
        XCTAssertEqual(original.total, 1)
    }

    /// Both cores number their first snapshot alike. Neither exchange may see the other's notes.
    func testSnapshotsOfTwoCoresStayApart() async throws {
        let api = try bindings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let note = dir.appendingPathComponent("alpha.md")
        try "маяк".write(to: note, atomically: true, encoding: .utf8)
        let none = root.appendingPathComponent("question")
        var first: VikContextTools.Reader? = api.reader(base: root, excluding: none)
        let before = try await first?.search("маяк", nil, .distantFuture, 0, 10)
        XCTAssertEqual(before?.total, 1)
        await api.evict()
        try "порт".write(to: note, atomically: true, encoding: .utf8)
        let second = api.reader(base: root, excluding: none)
        let fresh = try await second.search("порт", nil, .distantFuture, 0, 10)
        XCTAssertEqual(fresh.total, 1)
        let kept = try await first?.search("маяк", nil, .distantFuture, 0, 10)
        XCTAssertEqual(kept?.total, 1)
        first = nil
        let still = try await second.search("порт", nil, .distantFuture, 0, 10)
        XCTAssertEqual(still.total, 1)
    }

    func testSearchBenchmark() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let engine = env["WIMM_BENCH_ENGINE"], let cli = env["WIMM_BENCH_CLI"],
              env["WIMM_BASE_DIR"] != nil else { throw XCTSkip("Benchmark only") }
        let root = StoragePaths.baseDirectory()
        let source = root.appendingPathComponent("question.txt")
        let swift = VikLibrary(cli: URL(fileURLWithPath: cli))
        let start = ProcessInfo.processInfo.systemUptime
        let search = engine == "rust" ? try bindings().reader(base: root, excluding: source) : nil
        let tools = VikContextTools(document: "", source: source, asOf: Date.distantFuture,
                                    isAllowed: { true }, library: { await swift.load() }, reader: search)
        var times: [Double] = []
        let queries = ["маяк", "порт журнал", "архив", "парус"]
        var results: [String: [String]] = [:]
        for i in 0...40 {
            let q = queries[i % queries.count]
            let before = i == 0 ? start : ProcessInfo.processInfo.systemUptime
            let text = try await tools.read("search_notes", arguments: "{\"query\":\"\(q)\"}")
            times.append((ProcessInfo.processInfo.systemUptime - before) * 1000)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let page = try decoder.decode(VikContextTools.SearchPage.self, from: Data(text.utf8))
            XCTAssertEqual(page.items.count, 10)
            let signature = [String(page.total)] + page.items.map(\.id)
            if let old = results[q] { XCTAssertEqual(old, signature) }
            results[q] = signature
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let report: [String: Any] = ["first":times[0], "warm":Array(times.dropFirst()),
                                    "rss":usage.ru_maxrss, "results":results]
        try JSONSerialization.data(withJSONObject: report).write(to: root.appendingPathComponent(engine + ".json"))
    }
}
