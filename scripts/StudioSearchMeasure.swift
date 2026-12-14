// Local, read-only measurement. Never run this as a test or print hits.
import Foundation
import Darwin
import WimmDomain
import WimmInfrastructure
import WimmSecretary

@main
struct StudioSearchMeasure {
    static func main() async {
        guard CommandLine.arguments.count == 3, !StoragePaths.isTestProcess,
              !PrivateMode.isEnabled else { print("unavailable"); exit(1) }
        do { try await measure(CommandLine.arguments[1], CommandLine.arguments[2]) }
        catch { print("measurement failed"); exit(1) }
    }

    static func measure(_ engine: String, _ path: String) async throws {
        let root = StoragePaths.baseDirectory()
        let source = root.appendingPathComponent(UUID().uuidString)
        let until = Date()
        let queries = ["сегодня", "нужно сделать", "документ", "запись"]
        let swift = LibraryRecallSource(cacheDirectory: nil)
        guard let rust = RustStudioSearch(url: URL(fileURLWithPath: path)) else {
            throw CocoaError(.fileReadUnknown)
        }
        if engine == "swift-today" || engine == "rust-today" {
            var times: [Double] = []
            let clock = ProcessInfo.processInfo
            for _ in 0...8 {
                let reader = engine == "rust-today" ? rust.reader(base: root, excluding: source) : nil
                let tools = VikContextTools(document: "", source: source, asOf: until,
                                            isAllowed: { !PrivateMode.isEnabled }, reader: reader)
                let start = clock.systemUptime
                let response = try await tools.read("notes_today", arguments: "{}")
                times.append((clock.systemUptime - start) * 1000)
                guard response.hasPrefix("{") else { throw CocoaError(.fileReadUnknown) }
            }
            let cold = times.removeFirst()
            times.sort()
            print(engine, String(format: "first_ms=%.2f median_ms=%.2f", cold, (times[3] + times[4]) / 2))
            return
        }
        if engine == "flow" {
            try await measureFlow(rust, root: root, source: source, until: until)
            return
        }
        var first: [Double] = [], repeated: [Double] = []
        var stable = 0, compared = 0, nonempty = 0, count = 0
        var signatures: [String: [String]] = [:]
        for round in 0...8 {
            if engine == "fresh" { await rust.evict() }
            let reader = rust.reader(base: root, excluding: source)
            var library: RecallLibrary?
            for step in 0..<4 {
                try PrivateMode.checkCloudEgress(provider: "local comparison")
                let query = queries[(round + step) % queries.count]
                let before = ProcessInfo.processInfo.systemUptime
                let ids: [String], total: Int
                if engine == "swift" {
                    if library == nil { library = await swift.load() }
                    guard let library else { throw CocoaError(.fileReadUnknown) }
                    count = library.count
                    let page = NoteRecall.searchPage(library, query: query, until: until, offset: 0, limit: 10)
                    ids = page.hits.map(\.note.id)
                    total = page.total
                } else {
                    let page = try await reader.search(query, nil, until, 0, 10)
                    ids = page.items.map(\.id)
                    total = page.total
                }
                let ms = (ProcessInfo.processInfo.systemUptime - before) * 1000
                try PrivateMode.checkCloudEgress(provider: "local comparison")
                if step == 0 { first.append(ms) } else { repeated.append(ms) }
                if total > 0 { nonempty += 1 }
                let signature = [String(total)] + ids
                if let previous = signatures[query] {
                    compared += 1
                    if previous == signature { stable += 1 }
                }
                signatures[query] = signature
            }
        }
        guard nonempty > 0 else { throw CocoaError(.fileReadUnknown) }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        // Validate after recording peak RSS. No IDs or text leave this process.
        if engine == "shared" {
            await rust.evict()
            let rebuilt = rust.reader(base: root, excluding: source)
            var identical = 0
            for query in queries {
                let page = try await rebuilt.search(query, nil, until, 0, 10)
                try PrivateMode.checkCloudEgress(provider: "local comparison")
                if signatures[query] == [String(page.total)] + page.items.map(\.id) { identical += 1 }
            }
            print("shared rebuilt_matches=\(identical)/\(queries.count)")
            guard identical == queries.count else { throw CocoaError(.fileReadUnknown) }
        }
        if engine == "swift" { print("swift notes=\(count)") }
        func median(_ times: [Double]) -> Double {
            let sorted = times.sorted()
            return (sorted[(sorted.count-1)/2] + sorted[sorted.count/2]) / 2
        }
        let cold = first.removeFirst()
        print(engine, String(format: "cold_ms=%.2f next_ms=%.2f repeat_ms=%.2f peak_MiB=%.1f",
                             cold, median(first), median(repeated), Double(usage.ru_maxrss) / 1048576),
              "stable=\(stable)/\(compared) nonempty=\(nonempty)/36")
    }

    // Time the tool responses, including page formatting, with one new exchange per round.
    static func measureFlow(_ rust: RustStudioSearch, root: URL, source: URL, until: Date) async throws {
        let clock = ProcessInfo.processInfo
        let date = ISO8601DateFormatter()
        let cutoff = date.string(from: until.addingTimeInterval(-7 * 86400))
        var rows: [[Double]] = []
        for i in 0...8 {
            let tools = VikContextTools(document: "", source: source, asOf: until, isAllowed: { !PrivateMode.isEnabled },
                                        reader: rust.reader(base: root, excluding: source))
            let query = ["сегодня", "нужно сделать", "документ", "запись"][i % 4]
            let t0 = clock.systemUptime
            let listing = try await tools.read("search_notes", arguments: #"{"query":"\#(query)","until":"\#(cutoff)"}"#)
            let t1 = clock.systemUptime
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let hits = try decoder.decode(VikContextTools.SearchPage.self, from: Data(listing.utf8))
            guard let hit = hits.items.first else { throw CocoaError(.fileReadUnknown) }
            let note = try await tools.read("read_note", arguments: #"{"id":"\#(hit.id)"}"#)
            let t2 = clock.systemUptime
            let period = try await tools.read("search_notes", arguments: #"{"until":"\#(cutoff)"}"#)
            let t3 = clock.systemUptime
            let today = try await tools.read("notes_today", arguments: "{}")
            let t4 = clock.systemUptime
            guard let body = try JSONSerialization.jsonObject(with: Data(note.utf8)) as? [String:Any],
                  body["id"] as? String == hit.id, !(body["text"] as? String ?? "").isEmpty,
                  try decoder.decode(VikContextTools.SearchPage.self, from: Data(period.utf8)).total > 0,
                  today.hasPrefix("{") else { throw CocoaError(.fileReadUnknown) }
            rows.append([t1-t0, t2-t1, t3-t2, t4-t3, t4-t0].map { $0 * 1000 })
        }
        let first = rows.removeFirst()
        for (i,key) in ["search","read","period","today","total"].enumerated() {
            let values = rows.map { $0[i] }.sorted()
            print("flow", key, String(format:"first_ms=%.2f median_ms=%.2f", first[i], (values[3]+values[4])/2))
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("flow", String(format:"peak_MiB=%.1f", Double(usage.ru_maxrss)/1048576))
    }
}
