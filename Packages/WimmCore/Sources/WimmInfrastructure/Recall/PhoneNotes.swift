import Foundation
import WimmDomain

/// The iPhone's notes for its notification extension, through the Rust core
/// (`Rust/crates/wimm-core/src/phone.rs`). The app writes one file, the extension
/// maps and searches it within its 24 MB.
public struct PhoneNotes: Sendable {
    /// What the relay gets, and what the notification shows of it.
    public struct Answer: Equatable, Sendable {
        /// JSON for the assistant, nil when no note or several match an ID.
        public let text: String?
        public let count: Int
        public let snippets: [String]

        init(text: String?, count: Int, snippets: [String]) {
            self.text = text
            self.count = count
            self.snippets = snippets
        }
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

    private struct Found: Decodable {
        let text: String?
        let count: Int
        let snippets: [String]
        /// Matching notes left out because they changed after the app last ran.
        let stale: Int
    }

    private struct State: Decodable { let ready: Bool }

    private let core: RustCore

    public init?(functions: RustCore.Functions, base: URL) {
        guard let core = RustCore(functions, base: base) else { return nil }
        self.core = core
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
        var directory = VoiceNoteSearch.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let done: Published = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try core.call(Request("phone_publish")) })
            }
        }
        // The file of the Swift reader, which only stood in until this one was there.
        try? FileManager.default.removeItem(
            at: VoiceNoteSearch.directory.appendingPathComponent(LibraryRecallSource.cacheFileName))
        try Self.check()
        return done
    }

    // MARK: The extension

    public func search(_ asked: VoiceNoteSearch.Request) throws -> Answer {
        var request = Request("phone_search")
        request.query = asked.query
        request.limit = asked.limit
        (request.since, request.until) = try Self.dates(since: asked.since, until: asked.until)
        return try read(request) { try Self.list(VoiceNoteSearch.search(asked)) }
    }

    public func recent(_ asked: VoiceNoteSearch.RecentRequest, now: Date = Date()) throws -> Answer {
        var request = Request("phone_recent")
        request.limit = asked.limit
        (request.since, request.until) = try Self.dates(since: asked.since, until: asked.until)
        if request.since == nil, let days = asked.days {
            request.since = Self.milliseconds(now.addingTimeInterval(-Double(max(1, min(365, days))) * 86_400))
        }
        return try read(request) { try Self.list(VoiceNoteSearch.recent(asked)) }
    }

    public func note(_ asked: VoiceNoteSearch.NoteRequest) throws -> Answer {
        try Self.check()
        // A note saved through the relay is not in the file until the app is opened.
        if let saved = VoiceNoteCreate.note(id: asked.id) { return try Self.one(saved) }
        var request = Request("phone_note")
        request.id = asked.id
        return try read(request) { try Self.one(VoiceNoteSearch.note(asked)) }
    }

    /// Until the updated app has run once there is only the Swift reader's file.
    private func read(_ request: Request, before: () throws -> Answer) throws -> Answer {
        try Self.check()
        let answer: Answer
        do {
            let found: Found = try core.call(request)
            if found.stale > 0 { log("[Notes] op=\(request.op) stale=\(found.stale)") }
            answer = Answer(text: found.text, count: found.count, snippets: found.snippets)
        } catch let error as NoteReadError where error.code == "phone_snapshot_missing" {
            answer = try before()
        }
        // Turned on during the call: the answer goes nowhere.
        try Self.check()
        return answer
    }

    private static func check() throws {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: "voice search")
    }

    // MARK: Dates

    /// Read here and not in Rust, whose time zone inside the extension is not proven.
    private static func dates(since: String?, until: String?) throws -> (Int64?, Int64?) {
        let parser = MCPRecallServer { RecallLibrary([]) }
        return (try parser.date(since, name: "since").map(milliseconds), try parser.date(until, name: "until").map(milliseconds))
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64(ceil(date.timeIntervalSince1970 * 1000))
    }

    // MARK: Answers of the Swift reader

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func list(_ hits: [VoiceNoteSearch.Fragment]) throws -> Answer {
        var hits = hits
        var data = try encoder().encode(hits)
        while data.count > 23_500 && hits.count > 1 {
            hits.removeLast()
            data = try encoder().encode(hits)
        }
        return Answer(text: String(decoding: data, as: UTF8.self), count: hits.count, snippets: hits.prefix(2).map(\.text))
    }

    private static func one(_ note: VoiceNoteSearch.NoteDetail?) throws -> Answer {
        guard let note else { return Answer(text: nil, count: 0, snippets: []) }
        return Answer(text: String(decoding: try encoder().encode(note), as: UTF8.self), count: 1, snippets: [note.text])
    }
}
