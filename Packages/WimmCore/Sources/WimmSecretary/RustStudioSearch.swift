import Darwin
import Foundation
import WimmDomain
import WimmInfrastructure

/// Why notes could not be read through the Rust core. `code` is one of the core's
/// own error codes (`studio.rs`) or `bad_reply`, never note text, a path or an ID.
public struct NoteReadError: LocalizedError, Equatable {
    public let code: String
    public var errorDescription: String? { "Заметки сейчас не читаются (\(code))." }
}

/// Note reads through the Rust core (`Rust/crates/wimm-core/src/studio.rs`).
/// Studio loads the library from its bundle; the iPhone app links it and passes
/// the functions in, so targets without the library still link this package.
public actor RustStudioSearch {
    /// The core's C functions.
    public struct Functions: Sendable {
        public typealias Open = @convention(c) @Sendable (UnsafePointer<CChar>) -> OpaquePointer?
        public typealias Call = @convention(c) @Sendable (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
        public typealias Free = @convention(c) @Sendable (UnsafeMutablePointer<CChar>) -> Void
        public typealias Close = @convention(c) @Sendable (OpaquePointer) -> Void
        let open: Open
        let call: Call
        let free: Free
        let close: Close

        public init(open: @escaping Open, call: @escaping Call, free: @escaping Free, close: @escaping Close) {
            self.open = open
            self.call = call
            self.free = free
            self.close = close
        }
    }

    /// The core opened on one library, closed when its last owner lets go. The
    /// core itself allows calls from several threads.
    private final class Core: @unchecked Sendable {
        private let pointer: OpaquePointer
        private let functions: Functions

        init?(_ functions: Functions, base: URL) {
            guard let pointer = functions.open(base.path) else { return nil }
            self.pointer = pointer
            self.functions = functions
        }

        deinit { functions.close(pointer) }

        /// The answer's `ok` part. An error answer throws and is logged by its code.
        func call<Answer: Decodable>(_ request: Request) throws -> Answer {
            do {
                let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                guard let reply = functions.call(pointer, json) else { throw NoteReadError(code: "internal") }
                defer { functions.free(reply) }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .millisecondsSince1970
                // A decoding error can quote the answer, so only its fact is passed on.
                guard let answer = try? decoder.decode(Reply<Answer>.self, from: Data(bytes: reply, count: strlen(reply))) else {
                    throw NoteReadError(code: "bad_reply")
                }
                if let ok = answer.ok { return ok }
                throw NoteReadError(code: answer.error?.code ?? "bad_reply")
            } catch let error as NoteReadError {
                log("[Notes] rust_failed op=\(request.op) code=\(error.code)")
                if error.code == "private_mode" { throw PrivateModeError.cloudRequestRefused("a Vik search request") }
                throw error
            }
        }
    }

    /// One exchange's frozen view of the notes. Its number means something only
    /// in its own core, so the two stay together.
    private final class Snapshot: Sendable {
        let core: Core
        let number: UInt64

        init(core: Core, number: UInt64) {
            self.core = core
            self.number = number
        }

        deinit {
            let _: Nothing? = try? core.call(Request(op: "release", snapshot: number))
        }
    }

    /// Absent fields are left out: the core refuses a field it does not know.
    private struct Request: Encodable, Sendable {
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

    private struct Reply<Answer: Decodable>: Decodable {
        struct Failure: Decodable { let code: String }
        let ok: Answer?
        let error: Failure?
    }

    private struct Nothing: Decodable {}

    private struct Opened: Decodable {
        let snapshot: UInt64
        let notes: Int
        /// Files that could not be read.
        let failed: Int
    }

    private struct Found: Decodable, Sendable { let note: RecallNote? }

    private let functions: Functions
    private let idleSeconds: TimeInterval
    private var cache: Core?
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

    /// Why the library did not load: the system's reason or the missing function.
    public struct LoadError: LocalizedError {
        public let errorDescription: String?
    }

    /// Keeps the image loaded for the process lifetime, including Rust thread-local destructors.
    public init(url: URL, idleSeconds: TimeInterval = 15 * 60) throws {
        guard let image = dlopen(url.path, RTLD_LOCAL | RTLD_NOW) else {
            throw LoadError(errorDescription: dlerror().map { String(cString: $0) } ?? "dlopen failed")
        }
        func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
            guard let found = dlsym(image, name) else { throw LoadError(errorDescription: "no function \(name)") }
            return found
        }
        let functions: Functions
        do {
            functions = Functions(
                open: unsafeBitCast(try symbol("wimm_core_open_v1"), to: Functions.Open.self),
                call: unsafeBitCast(try symbol("wimm_core_call_v1"), to: Functions.Call.self),
                free: unsafeBitCast(try symbol("wimm_core_free_v1"), to: Functions.Free.self),
                close: unsafeBitCast(try symbol("wimm_core_close_v1"), to: Functions.Close.self))
        } catch {
            dlclose(image)
            throw error
        }
        self.init(functions: functions, idleSeconds: idleSeconds)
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
            cache = Core(functions, base: base)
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
