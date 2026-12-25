// Local, read-only measurement. Never run this as a test or print hits.
import Foundation
import Darwin
import WimmDomain
import WimmInfrastructure

@main
struct StudioSearchMeasure {
    struct Page: Decodable {
        struct Item: Decodable { let id: String }
        let items: [Item]
        let total: Int
    }

    static let queries = ["сегодня", "нужно сделать", "документ", "запись"]

    static func main() {
        guard CommandLine.arguments.count == 3, !StoragePaths.isTestProcess,
              !PrivateMode.isEnabled else { print("unavailable"); exit(1) }
        do { try measure(CommandLine.arguments[1], CommandLine.arguments[2]) }
        catch { print("measurement failed"); exit(1) }
    }

    static func milliseconds(_ work: () throws -> Void) rethrows -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        try work()
        return (ProcessInfo.processInfo.systemUptime - start) * 1000
    }

    static func median(_ times: [Double]) -> Double {
        let sorted = times.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    static func peak() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1048576
    }

    /// Reads that find nothing or fail are texts, not JSON.
    static func page(_ text: String) throws -> Page {
        if text.hasPrefix("not_found:") { return Page(items: [], total: 0) }
        return try JSONDecoder().decode(Page.self, from: Data(text.utf8))
    }

    static func measure(_ mode: String, _ path: String) throws {
        guard let core = RustCore(try .init(library: URL(fileURLWithPath: path)), base: StoragePaths.baseDirectory()) else {
            throw CocoaError(.fileReadUnknown)
        }
        let until = Date()
        let notes = AlenaNotes(core: core, idleSeconds: 900)
        // A new one for each question, as she is asked.
        func reader() throws -> AlenaReader {
            try AlenaReader(core: core, surface: .studio, document: .text(""), asOf: until, search: false)
        }
        switch mode {
        case "fresh", "shared": try measureSearch(mode, notes: notes, reader: reader)
        case "flow": try measureFlow(until: until, reader: reader)
        default: throw CocoaError(.featureUnsupported)
        }
    }

    /// `fresh` drops the notes before every question, `shared` keeps them for the next one.
    static func measureSearch(_ mode: String, notes: AlenaNotes, reader: () throws -> AlenaReader) throws {
        var first: [Double] = [], repeated: [Double] = []
        var stable = 0, compared = 0, nonempty = 0
        var signatures: [String: [String]] = [:]
        func search(_ query: String, in reader: AlenaReader) throws -> [String] {
            let page = try page(reader.read("search_notes", arguments: #"{"query":"\#(query)"}"#).text)
            return [String(page.total)] + page.items.map(\.id)
        }
        for round in 0...8 {
            if mode == "fresh" { notes.evict() }
            let reader = try reader()
            for step in 0..<4 {
                let query = queries[(round + step) % queries.count]
                var signature: [String] = []
                let ms = try milliseconds { signature = try search(query, in: reader) }
                if step == 0 { first.append(ms) } else { repeated.append(ms) }
                if signature.count > 1 { nonempty += 1 }
                if let previous = signatures[query] {
                    compared += 1
                    if previous == signature { stable += 1 }
                }
                signatures[query] = signature
            }
        }
        guard nonempty > 0 else { throw CocoaError(.fileReadUnknown) }
        let peak = peak()
        // Validate after recording peak RSS. No IDs or text leave this process.
        if mode == "shared" {
            notes.evict()
            let rebuilt = try reader()
            let identical = try queries.filter { try search($0, in: rebuilt) == signatures[$0] }.count
            print("shared rebuilt_matches=\(identical)/\(queries.count)")
            guard identical == queries.count else { throw CocoaError(.fileReadUnknown) }
        }
        let cold = first.removeFirst()
        print(mode, String(format: "cold_ms=%.2f next_ms=%.2f repeat_ms=%.2f peak_MiB=%.1f", cold, median(first), median(repeated), peak),
              "stable=\(stable)/\(compared) nonempty=\(nonempty)/36")
    }

    /// The reads of one question after another, with a new reader per round.
    static func measureFlow(until: Date, reader: () throws -> AlenaReader) throws {
        let cutoff = ISO8601DateFormatter().string(from: until.addingTimeInterval(-7 * 86400))
        var rows: [[Double]] = []
        for i in 0...8 {
            let reader = try reader()
            var listing = "", note = "", period = "", today = ""
            let search = try milliseconds {
                listing = try reader.read("search_notes", arguments: #"{"query":"\#(queries[i % 4])","until":"\#(cutoff)"}"#).text
            }
            guard let id = try page(listing).items.first?.id else { throw CocoaError(.fileReadUnknown) }
            let times = try [
                search,
                milliseconds { note = try reader.read("read_note", arguments: #"{"id":"\#(id)"}"#).text },
                milliseconds { period = try reader.read("search_notes", arguments: #"{"until":"\#(cutoff)"}"#).text },
                milliseconds { today = try reader.read("notes_today", arguments: "{}").text },
            ]
            guard let body = try JSONSerialization.jsonObject(with: Data(note.utf8)) as? [String: Any],
                  body["id"] as? String == id, !(body["text"] as? String ?? "").isEmpty,
                  try page(period).total > 0, today.hasPrefix("{") else { throw CocoaError(.fileReadUnknown) }
            rows.append(times + [times.reduce(0, +)])
        }
        let first = rows.removeFirst()
        for (i, key) in ["search", "read", "period", "today", "total"].enumerated() {
            print("flow", key, String(format: "first_ms=%.2f median_ms=%.2f", first[i], median(rows.map { $0[i] })))
        }
        print("flow", String(format: "peak_MiB=%.1f", peak()))
    }
}
