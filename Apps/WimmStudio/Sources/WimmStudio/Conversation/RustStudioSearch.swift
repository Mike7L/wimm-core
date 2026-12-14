import Darwin
import Foundation
import WimmInfrastructure
import WimmSecretary

/// Only the signed app's Frameworks directory is searched in production.
/// Keep the image loaded for the process lifetime, including Rust thread-local destructors.
actor RustStudioSearch {
    typealias Create = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
    typealias Open = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> OpaquePointer?
    typealias Search = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias Free = @convention(c) (UnsafeMutablePointer<CChar>) -> Void
    typealias Close = @convention(c) (OpaquePointer) -> Void
    let create: Create
    let release: Close
    let open: Open
    nonisolated let search, read, sessionLog: Search
    let free: Free
    nonisolated let close: Close

    static let bundled: RustStudioSearch? = {
        guard ProcessInfo.processInfo.environment["WIMM_STUDIO_RUST_SEARCH"] != "0",
              let dir = Bundle.main.privateFrameworksURL else { return nil }
        return RustStudioSearch(url: dir.appendingPathComponent("libwimm_core.dylib"))
    }()

    private let idleSeconds: TimeInterval
    private var cache: OpaquePointer?
    private var root: URL?
    private var timeout: Task<Void, Never>?

    init?(url: URL, idleSeconds: TimeInterval = 15 * 60) {
        self.idleSeconds = idleSeconds
        guard let image = dlopen(url.path, RTLD_LOCAL | RTLD_NOW) else { return nil }
        guard let create = dlsym(image, "wimm_studio_cache_v1"),
              let release = dlsym(image, "wimm_studio_release_v1"),
              let open = dlsym(image, "wimm_studio_snapshot_v1"),
              let search = dlsym(image, "wimm_studio_search_v1"),
              let read = dlsym(image, "wimm_studio_read_v1"),
              let sessionLog = dlsym(image, "wimm_studio_session_v1"),
              let free = dlsym(image, "wimm_studio_free_v1"),
              let close = dlsym(image, "wimm_studio_close_v1") else {
            dlclose(image)
            return nil
        }
        self.create = unsafeBitCast(create, to: Create.self)
        self.release = unsafeBitCast(release, to: Close.self)
        self.open = unsafeBitCast(open, to: Open.self)
        self.search = unsafeBitCast(search, to: Search.self)
        self.read = unsafeBitCast(read, to: Search.self)
        self.sessionLog = unsafeBitCast(sessionLog, to: Search.self)
        self.free = unsafeBitCast(free, to: Free.self)
        self.close = unsafeBitCast(close, to: Close.self)
    }

    deinit {
        timeout?.cancel()
        if let cache { release(cache) }
    }

    var hasCache: Bool { cache != nil }

    func evict() {
        timeout?.cancel()
        timeout = nil
        if let cache { release(cache) }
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

    nonisolated func reader(base: URL, excluding source: URL) -> VikContextTools.Reader {
        let session = Session(close: close)
        let excluded = source.lastPathComponent
        @Sendable func ms(_ date: Date) -> Int64 { Int64(ceil(date.timeIntervalSince1970 * 1000)) }
        return VikContextTools.Reader(search: { query, since, until, offset, limit in
            let body = Request(query: query, since: since.map(ms), until: ms(until), offset: offset, limit: limit)
            return try await self.request(session, base, excluded, self.search, body)
        }, read: { id, until in
            try await self.request(session, base, excluded, self.read, ReadRequest(id: id, until: ms(until)))
        }, session: { since, until, bytes in
            let body = SessionRequest(since: ms(since), until: ms(until), bytes: bytes)
            return try await self.request(session, base, excluded, self.sessionLog, body)
        })
    }

    private struct ReadRequest: Encodable {
        let id: String?
        let until: Int64
    }

    private struct SessionRequest: Encodable {
        let since: Int64
        let until: Int64
        let bytes: Int
    }

    private struct Request: Encodable {
        let query: String
        let since: Int64?
        let until: Int64
        let offset: Int
        let limit: Int
    }

    // Only the owning RustStudioSearch actor accesses this handle. The
    // closure retains it until the last page of this exchange is released.
    private final class Session: @unchecked Sendable {
        let close: Close
        var handle: OpaquePointer?
        init(close: @escaping Close) { self.close = close }
        deinit { if let handle { close(handle) } }
    }

    private func request<Body: Encodable & Sendable, Response: Decodable & Sendable>(
        _ session: Session, _ base: URL, _ excluded: String, _ call: Search, _ body: Body
    ) throws -> Response {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: "Vik search")
        if session.handle == nil {
            if root != base { evict() }
            if cache == nil {
                root = base
                cache = create(base.path)
            }
            guard let cache else { throw CocoaError(.fileReadUnknown) }
            session.handle = open(cache, excluded)
        }
        if root == base { resetTimeout() }
        guard let handle = session.handle else { throw CocoaError(.fileReadUnknown) }
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: "Vik search")
        let json = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        guard let response = call(handle, json) else { throw CocoaError(.fileReadCorruptFile) }
        defer { free(response) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(Response.self, from: Data(bytes: response, count: strlen(response)))
    }
}
