import Foundation
import WimmDomain
import WimmInfrastructure

/// Note reads through the Rust core (`Rust/crates/wimm-core/src/studio.rs`).
public actor RustStudioSearch {
    public typealias Functions = RustCore.Functions

    /// One exchange's frozen view of the notes. Its number means something only
    /// in its own core, so the two stay together.
    private final class Snapshot: Sendable {
        let core: RustCore
        let number: UInt64

        init(core: RustCore, number: UInt64) {
            self.core = core
            self.number = number
        }

        deinit {
            let _: Nothing? = try? core.call(Request(op: "release", snapshot: number))
        }
    }

    private struct Request: RustCoreRequest, Sendable {
        let op: String
        /// Stated for every request that reads notes, as of the moment it is sent.
        var `private`: Bool? = nil
        var snapshot: UInt64? = nil
        var exclude: String? = nil
        var query: String? = nil
        var id: String? = nil
        var since: Int64? = nil
        var until: Int64? = nil
        var offset: Int? = nil
        var limit: Int? = nil
        var bytes: Int? = nil
    }

    private struct Nothing: Decodable {}

    private struct Opened: Decodable {
        let snapshot: UInt64
        let notes: Int
        /// Files that could not be read.
        let failed: Int
    }

    private struct Found: Decodable, Sendable { let note: RecallNote? }

    public nonisolated let functions: Functions
    private let idleSeconds: TimeInterval
    private var cache: RustCore?
    private var root: URL?
    private var timeout: Task<Void, Never>?

    public init(functions: Functions, idleSeconds: TimeInterval = 15 * 60) {
        self.functions = functions
        self.idleSeconds = idleSeconds
    }

    #if os(macOS)
    /// Only the signed app's Frameworks directory is searched in production.
    public static let bundled: RustStudioSearch? = {
        guard let dir = Bundle.main.privateFrameworksURL else {
            log("[Notes] rust_core missing")
            return nil
        }
        do {
            let search = try RustStudioSearch(url: dir.appendingPathComponent("libwimm_core.dylib"))
            log("[Notes] rust_core loaded")
            return search
        } catch {
            log("[Notes] rust_core failed: \(error.localizedDescription)")
            return nil
        }
    }()

    /// Keeps the image loaded for the process lifetime, including Rust thread-local destructors.
    public init(url: URL, idleSeconds: TimeInterval = 15 * 60) throws {
        self.init(functions: try Functions(library: url), idleSeconds: idleSeconds)
    }
    #endif

    deinit { timeout?.cancel() }

    public var hasCache: Bool { cache != nil }

    /// Lets go of the shared cache. An exchange still running keeps its own notes.
    public func evict() {
        timeout?.cancel()
        timeout = nil
        cache = nil
        root = nil
    }

    private func resetTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self, idleSeconds] in
            do { try await Task.sleep(for: .seconds(idleSeconds)) } catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        if !Task.isCancelled { evict() }
    }

    public nonisolated func reader(base: URL, excluding source: URL) -> VikContextTools.Reader {
        let session = Session()
        let excluded = source.lastPathComponent
        @Sendable func ms(_ date: Date) -> Int64 { Int64(ceil(date.timeIntervalSince1970 * 1000)) }
        return VikContextTools.Reader(search: { query, since, until, offset, limit in
            try await self.request(session, base, excluded, Request(
                op: "search", query: query, since: since.map(ms), until: ms(until), offset: offset, limit: limit))
        }, read: { id, until in
            let found: Found = try await self.request(session, base, excluded, Request(op: "read", id: id, until: ms(until)))
            return found.note
        }, session: { since, until, bytes in
            try await self.request(session, base, excluded, Request(
                op: "session", since: ms(since), until: ms(until), bytes: bytes))
        })
    }

    /// One exchange's snapshot, opened at its first read. Only the owning actor
    /// touches it; the reader's closures keep it until the last page is released.
    private final class Session: @unchecked Sendable {
        var snapshot: Snapshot?
    }

    private func request<Answer: Decodable & Sendable>(
        _ session: Session, _ base: URL, _ excluded: String, _ request: Request
    ) throws -> Answer {
        if session.snapshot == nil {
            try checkAccess()
            session.snapshot = try open(base, excluding: excluded)
        }
        if root == base { resetTimeout() }
        guard let snapshot = session.snapshot else { throw NoteReadError(code: "internal") }
        try checkAccess()
        var request = request
        request.snapshot = snapshot.number
        request.private = PrivateMode.isEnabled
        let answer: Answer = try snapshot.core.call(request)
        // Turned on during the call: the answer goes nowhere.
        try checkAccess()
        return answer
    }

    private func checkAccess() throws {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: "Vik search")
    }

    private func open(_ base: URL, excluding excluded: String) throws -> Snapshot {
        if root != base { evict() }
        if cache == nil {
            cache = RustCore(functions, base: base)
            root = base
        }
        guard let cache else { throw NoteReadError(code: "internal") }
        // Also when the notes cannot be listed: the core must not stay for good.
        resetTimeout()
        let started = ProcessInfo.processInfo.systemUptime
        let opened: Opened = try cache.call(Request(op: "snapshot", private: PrivateMode.isEnabled, exclude: excluded))
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        log("[Notes] rust_snapshot notes=\(opened.notes) failed=\(opened.failed) open_ms=\(ms)")
        return Snapshot(core: cache, number: opened.snapshot)
    }
}
