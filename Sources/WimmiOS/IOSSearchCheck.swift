#if os(iOS)
import Darwin
import Foundation
import WimmDomain
import WimmInfrastructure

/// Read-only check of note search on a physical iPhone, started from the Mac:
/// `devicectl device process launch --console … com.micha.wimm --search-check rust|phone <query>…`
/// Prints times, memory and totals, never a note, an ID or a query. `rust` searches
/// as Алёна does. `phone` writes the notification extension's file, a cache, and
/// searches it. It first waits a minute and prints what the app's own start takes.
enum IOSSearchCheck {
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
        say("\(mode) start footprint_mib=\(footprint())")
        switch mode {
        case "rust":
            try rust(queries)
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

    /// The first line's time includes opening the library.
    private static func rust(_ queries: [String]) throws {
        let reader = try IOSRustSearch.reader()
        // Notes of today may still arrive between two launches.
        let calendar = Calendar.current, today = calendar.startOfDay(for: Date())
        func day(_ back: Int) -> String {
            ISO8601DateFormatter.string(from: calendar.date(byAdding: .day, value: -back, to: today) ?? today,
                                        timeZone: calendar.timeZone, formatOptions: [.withFullDate])
        }
        let until = day(1)
        let cases = [["since": day(7), "until": until], ["until": until]] + queries.map { ["query": $0, "until": until] }
        for round in 1...3 {
            for (index, item) in cases.enumerated() {
                let arguments = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
                let started = ProcessInfo.processInfo.systemUptime
                let text = try reader.read("search_notes", arguments: arguments).text
                let ms = elapsed(started)
                let total = ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["total"] as? Int
                guard total != nil || text.hasPrefix("not_found:") else { throw NoteReadError(code: "read_failed") }
                say("rust round=\(round) case=\(index) total=\(total ?? 0) ms=\(String(format: "%.1f", ms)) footprint_mib=\(footprint())")
            }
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
