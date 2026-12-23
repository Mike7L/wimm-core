#if os(iOS)
import Darwin
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// Read-only check of note search on a physical iPhone, started from the Mac:
/// `devicectl device process launch --console … com.micha.wimm --search-check rust|swift|compare|phone <query>…`
/// Prints times, memory, totals and how far both searches agree, never a note,
/// an ID or a query. Measure `rust` and `swift` in separate launches. `phone`
/// writes the notification extension's file, a cache, and searches it. It first
/// waits a minute and prints what the app's own start takes.
enum IOSSearchCheck {
    private struct Page {
        let ids: [String]
        let total: Int
        let ms: Double
    }

    private typealias Search = (_ query: String, _ since: Date?) async throws -> Page

    static func startIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--search-check"), arguments.count > flag + 2 else { return }
        let mode = arguments[flag + 1], queries = Array(arguments[(flag + 2)...])
        Task.detached(priority: .userInitiated) {
            do { try await run(mode, queries) } catch { say("failed: \(error.localizedDescription)") }
            say("done")
        }
    }

    private static func run(_ mode: String, _ queries: [String]) async throws {
        guard !PrivateMode.isEnabled else { say("private mode, nothing read"); return }
        // Notes of today may still arrive between two launches.
        let until = Calendar.current.startOfDay(for: Date())
        let week = until.addingTimeInterval(-7 * 86_400)
        // The first line's time includes opening the library.
        let cases: [(String, Date?)] = [("", week), ("", nil)] + queries.map { ($0, nil) }
        say("\(mode) start footprint_mib=\(footprint())")
        switch mode {
        case "rust", "swift":
            let search = mode == "rust" ? try rust(until) : swift(until)
            for round in 1...3 {
                for (index, item) in cases.enumerated() {
                    let page = try await search(item.0, item.1)
                    say("\(mode) round=\(round) case=\(index) total=\(page.total) ms=\(String(format: "%.1f", page.ms)) footprint_mib=\(footprint())")
                }
            }
        case "compare":
            let (one, two) = (try rust(until), swift(until))
            for (index, item) in cases.enumerated() {
                let (a, b) = (try await one(item.0, item.1), try await two(item.0, item.1))
                say("compare case=\(index) rust_total=\(a.total) swift_total=\(b.total) "
                    + "first=\(a.ids.count)/\(b.ids.count) shared=\(Set(a.ids).intersection(b.ids).count) same_order=\(a.ids == b.ids)")
            }
            try await compareLists()
        case "phone":
            try await phone(queries)
        default:
            say("unknown mode")
        }
    }

    private static func phone(_ queries: [String]) async throws {
        guard let notes = PhoneNotes.shared else { throw CocoaError(.featureUnsupported) }
        say("phone ready=\(notes.isReady)")
        for second in stride(from: 0, through: 60, by: 5) {
            say("phone waiting s=\(second) footprint_mib=\(footprint())")
            try await Task.sleep(for: .seconds(5))
        }
        for round in 1...2 {
            let started = ProcessInfo.processInfo.systemUptime
            let done = try await notes.publish()
            let bytes = try FileManager.default.attributesOfItem(atPath: done.path)[.size] as? Int ?? 0
            say("phone publish round=\(round) notes=\(done.notes) read=\(done.read) failed=\(done.failed) written=\(done.written) "
                + "mib=\(bytes / 1_048_576) ms=\(Int(elapsed(started))) footprint_mib=\(footprint())")
        }
        for (index, query) in queries.enumerated() {
            let started = ProcessInfo.processInfo.systemUptime
            let found = try notes.search(.init(query: query, limit: 8))
            say("phone search case=\(index) count=\(found.count) ms=\(String(format: "%.1f", elapsed(started))) footprint_mib=\(footprint())")
        }
        let started = ProcessInfo.processInfo.systemUptime
        let recent = try notes.recent(.init(limit: 15))
        say("phone recent count=\(recent.count) ms=\(String(format: "%.1f", elapsed(started))) footprint_mib=\(footprint())")
    }

    /// Which notes only one of them lists, and which both list under another
    /// date. Counts by kind only.
    private static func compareLists() async throws {
        let reader = try rustReader(), page = 50, end = Date.distantFuture
        var rust: [String: (kind: String, date: Date)] = [:]
        var offset = 0, total = 0
        var silent: Set<String> = []
        repeat {
            let found = try await reader.search("", nil, end, offset, page)
            total = found.total
            for item in found.items {
                rust[item.id] = (item.kind, item.date)
                if item.preview.isEmpty { silent.insert(item.id) }
            }
            offset += page
        } while offset < total
        let library = await LibraryRecallSource().load()
        var swift: [String: (kind: String, date: Date)] = [:]
        var dated: Set<String> = [] // Swift takes the date from the file's name.
        for index in 0..<library.count {
            let note = library[index]
            swift[note.id] = (note.kind, note.date)
            if FileStore.recordingDateFromFileName(URL(fileURLWithPath: note.filePath)) != nil { dated.insert(note.id) }
        }
        func kinds(_ notes: some Sequence<String>) -> String {
            Dictionary(notes.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value)" }.joined(separator: ",")
        }
        // Rust answers in whole milliseconds.
        let moved = rust.filter { id, note in swift[id].map { abs($0.date.timeIntervalSince(note.date)) >= 1 } ?? false }
        say("compare lists rust=\(rust.count) swift=\(swift.count) "
            + "only_rust=[\(kinds(rust.filter { swift[$0.key] == nil }.map(\.value.kind)))] "
            + "only_rust_without_text=\(silent.filter { swift[$0] == nil }.count) "
            + "only_swift=[\(kinds(swift.filter { rust[$0.key] == nil }.map(\.value.kind)))] "
            + "other_date=[\(kinds(moved.map(\.value.kind)))] "
            + "other_date_in_name=\(moved.keys.filter(dated.contains).count)")
    }

    private static func rustReader() throws -> VikContextTools.Reader {
        guard let shared = IOSRustSearch.shared else { throw CocoaError(.featureUnsupported) }
        return shared.reader(base: StoragePaths.baseDirectory(), excluding: URL(fileURLWithPath: "/search-check"))
    }

    private static func rust(_ until: Date) throws -> Search {
        let reader = try rustReader()
        return { query, since in
            let started = ProcessInfo.processInfo.systemUptime
            let page = try await reader.search(query, since, until, 0, 10)
            return Page(ids: page.items.map(\.id), total: page.total, ms: elapsed(started))
        }
    }

    private static func swift(_ until: Date) -> Search {
        let source = LibraryRecallSource()
        return { query, since in
            let started = ProcessInfo.processInfo.systemUptime
            let library = await source.load()
            if query.isEmpty {
                let page = NoteRecall.recentPage(library, since: since, until: until, limit: 10)
                return Page(ids: page.notes.map(\.id), total: page.total, ms: elapsed(started))
            }
            let page = NoteRecall.searchPage(library, query: query, since: since, until: until, limit: 10)
            return Page(ids: page.hits.map(\.note.id), total: page.total, ms: elapsed(started))
        }
    }

    private static func elapsed(_ started: TimeInterval) -> Double {
        (ProcessInfo.processInfo.systemUptime - started) * 1000
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    private static func say(_ line: String) {
        print("[SearchCheck] \(line)")
        fflush(stdout)
    }
}
#endif
