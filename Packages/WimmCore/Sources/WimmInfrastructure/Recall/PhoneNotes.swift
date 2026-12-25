import Foundation
import WimmDomain

/// The iPhone's notes and personal document for its notification extension,
/// through the Rust core (`phone.rs`, `phone_document.rs` and `phone_create.rs`
/// in `Rust/crates/wimm-core/src`). Of the notes the app writes one file, which the
/// extension maps and searches within its little memory.
public struct PhoneNotes: Sendable {
    /// What the relay gets, and what the notification shows of it.
    public struct Answer: Equatable, Sendable {
        /// JSON for the assistant, nil when no note or several match an ID, or
        /// when the document is not on this iPhone.
        public let text: String?
        public let count: Int
        public let snippets: [String]

        init(text: String?, count: Int, snippets: [String]) {
            self.text = text
            self.count = count
            self.snippets = snippets
        }
    }

    public struct SearchRequest: Decodable, Sendable {
        public var query: String
        public var since: String?
        public var until: String?
        public var limit: Int?
        public init(query: String, since: String? = nil, until: String? = nil, limit: Int? = nil) {
            self.query = query
            self.since = since
            self.until = until
            self.limit = limit
        }
    }

    public struct RecentRequest: Decodable, Sendable {
        public var days: Int?
        public var since: String?
        public var until: String?
        public var limit: Int?
        public init(days: Int? = nil, since: String? = nil, until: String? = nil, limit: Int? = nil) {
            self.days = days
            self.since = since
            self.until = until
            self.limit = limit
        }
    }

    public struct NoteRequest: Decodable, Sendable {
        public var id: String
        public init(id: String) { self.id = id }
    }

    /// A note that the assistant asks to save.
    public struct CreateRequest: Codable, Sendable {
        public var title: String
        var markdown: String
        public init(title: String, markdown: String) {
            self.title = title
            self.markdown = markdown
        }
    }

    /// A saved note or task draft.
    public struct Saved: Decodable, Equatable, Sendable {
        /// JSON for the assistant.
        public let text: String
        public let id: String
        /// An earlier call saved the note or began to.
        public let repeated: Bool
        /// This call finished it.
        let fresh: Bool
        private let name: String

        public var file: URL { FileStore.recordingsDirectory().appendingPathComponent(name) }

        private enum CodingKeys: String, CodingKey { case text, id, repeated, fresh, name = "file" }
    }

    // The document tools' arguments as the relay sends them. Rust checks them.

    public struct OutlineRequest: Codable, Sendable {
        var max_depth: Int?
        var offset: Int?
    }

    public struct SectionRequest: Codable, Sendable {
        public var sections: [String]
        var offset: Int?
        var limit_bytes: Int?
    }

    public struct FindRequest: Codable, Sendable {
        public var queries: [String]
        var limit_bytes: Int?
    }

    public struct OpenItemsRequest: Codable, Sendable {
        var offset: Int?
        var limit_bytes: Int?
    }

    public struct Published: Decodable, Equatable, Sendable {
        public let path: String
        public let notes: Int
        /// Files that could not be read. The next update tries them again.
        public let failed: Int
        /// Files read, the others were unchanged.
        public let read: Int
        public let written: Bool
    }

    private struct Request: RustCoreRequest {
        let op: String
        /// Stated as of the moment it is sent.
        var `private` = PrivateMode.isEnabled
        var query: String? = nil
        var id: String? = nil
        var since: Int64? = nil
        var until: Int64? = nil
        var limit: Int? = nil

        init(_ op: String) { self.op = op }
    }

    private struct CreateNote: Encodable {
        let title: String
        let markdown: String
        /// Rust may not find the time zone inside the extension.
        var utc_offset = TimeZone.current.secondsFromGMT()
    }

    private struct CreateDraft: Encodable {
        let text: String
        let client: String?
        let allowed: Bool
        let test: Bool
        var utc_offset = TimeZone.current.secondsFromGMT()
    }

    /// The tool's own arguments beside the operation.
    private struct ToolRequest<Arguments: Encodable>: RustCoreRequest {
        enum CodingKeys: String, CodingKey { case op, `private` }
        let op: String
        let arguments: Arguments

        func encode(to encoder: Encoder) throws {
            try arguments.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(op, forKey: .op)
            try fields.encode(PrivateMode.isEnabled, forKey: .private)
        }
    }

    private struct Found: Decodable {
        let text: String?
        let count: Int
        let snippets: [String]
        /// Matching notes left out because they changed after the app last ran.
        let stale: Int?
    }

    private struct State: Decodable { let ready: Bool }

    private let core: RustCore
    private let isTest: Bool

    static var directory: URL {
        StoragePaths.baseDirectory().appendingPathComponent("Cache/VoiceSearch")
    }

    /// `isTest`: a place outside the library, from which nothing goes to iCloud.
    public init?(functions: RustCore.Functions, base: URL, isTest: Bool = false) {
        guard let core = RustCore(functions, base: base) else { return nil }
        self.core = core
        self.isTest = isTest
    }

    // MARK: The app

    /// Whether the extension has notes to read. Otherwise the next `publish` reads them all.
    public var isReady: Bool {
        let state: State? = try? core.call(Request("phone_state"))
        return state?.ready ?? false
    }

    /// Brings the extension's file up to date, off the calling thread: the first
    /// time it reads the whole library.
    public func publish() async throws -> Published {
        try Self.check()
        // A copy of the notes needs no backup.
        var directory = Self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let done: Published = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try core.call(Request("phone_publish")) })
            }
        }
        // The Swift reader of 1.21 and before left a file as large as this one.
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent("recall-v3.stream"))
        try Self.check()
        return done
    }

    // MARK: The extension

    public func search(_ asked: SearchRequest) throws -> Answer {
        var request = Request("phone_search")
        request.query = asked.query
        request.limit = asked.limit
        (request.since, request.until) = try Self.dates(since: asked.since, until: asked.until)
        return try read(request)
    }

    public func recent(_ asked: RecentRequest, now: Date = Date()) throws -> Answer {
        var request = Request("phone_recent")
        request.limit = asked.limit
        (request.since, request.until) = try Self.dates(since: asked.since, until: asked.until)
        if request.since == nil, let days = asked.days {
            request.since = Self.milliseconds(now.addingTimeInterval(-Double(max(1, min(365, days))) * 86_400))
        }
        return try read(request)
    }

    public func note(_ asked: NoteRequest) throws -> Answer {
        var request = Request("phone_note")
        request.id = asked.id
        return try read(request)
    }

    public func outline(_ asked: OutlineRequest) throws -> Answer {
        try read(ToolRequest(op: "phone_outline", arguments: asked))
    }

    public func section(_ asked: SectionRequest) throws -> Answer {
        try read(ToolRequest(op: "phone_section", arguments: asked))
    }

    public func find(_ asked: FindRequest) throws -> Answer {
        try read(ToolRequest(op: "phone_find", arguments: asked))
    }

    public func openItems(_ asked: OpenItemsRequest) throws -> Answer {
        try read(ToolRequest(op: "phone_open_items", arguments: asked))
    }

    public func create(_ asked: CreateRequest) throws -> Saved {
        try save(ToolRequest(op: "phone_create", arguments: CreateNote(title: asked.title, markdown: asked.markdown)))
    }

    /// A task that Studio offers to start (`PhoneTaskDraft`). `allowed` is the phone's own switch.
    public func createDraft(_ text: String, client: String?, allowed: Bool) throws -> Saved {
        try save(ToolRequest(op: "phone_draft", arguments: CreateDraft(
            text: text, client: client, allowed: allowed, test: isTest)))
    }

    private func save(_ request: some RustCoreRequest) throws -> Saved {
        try Self.check()
        let saved: Saved = try core.call(request)
        // The app's next sync pass sends the note if the extension does not.
        if saved.fresh, !isTest { ShareUploadHandoff.leave(for: saved.file, core: core) }
        return saved
    }

    private func read(_ request: some RustCoreRequest) throws -> Answer {
        try Self.check()
        let found: Found = try core.call(request)
        if let stale = found.stale, stale > 0 { log("[Notes] op=\(request.op) stale=\(stale)") }
        // Turned on during the call: the answer goes nowhere.
        try Self.check()
        return Answer(text: found.text, count: found.count, snippets: found.snippets)
    }

    private static func check() throws {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: "voice search")
    }

    // MARK: Dates

    /// Read here and not in Rust, whose time zone inside the extension is not proven.
    private static func dates(since: String?, until: String?) throws -> (Int64?, Int64?) {
        (try date(since).map(milliseconds), try date(until).map(milliseconds))
    }

    /// `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM[:SS]` or ISO 8601 with a zone; an empty text is no date. Without a
    /// zone it is local: the owner thinks in wall-clock time. A date alone is its midnight.
    static func date(_ text: String?, timeZone: TimeZone = .current) throws -> Date? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let date = ISO8601.parseEither(raw) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            local.dateFormat = format
            if let date = local.date(from: raw) { return date }
        }
        throw NoteReadError(code: "invalid_request")
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64(ceil(date.timeIntervalSince1970 * 1000))
    }
}
