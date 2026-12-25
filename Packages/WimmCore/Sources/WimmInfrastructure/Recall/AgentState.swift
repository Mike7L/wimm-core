import Foundation
import WimmDomain

/// What an outside agent (the knowledge-base secretary) keeps in Wimm about
/// notes it has processed: a status mark per note and the boundary of its
/// last pass. Lives in `<base>/AgentState/`, **outside** the sidecars on
/// purpose — a mark must not move a note's modification time or sha256 (it
/// would show up in `changed_notes` as a change of the note), and it is the
/// agent's bookkeeping, not note content: it is not part of note sync and not
/// shown in the Reader. Losing the folder loses no note. One copy does travel:
/// a phone that runs secretary passes itself starts from the Mac's marks and
/// hands back the ones it set (docs/Secretary_On_iPhone.md).
public struct AgentMarkStore: Sendable {
    public let directory: URL

    public init(directory: URL = StoragePaths.baseDirectory().appendingPathComponent("AgentState")) {
        self.directory = directory
    }

    public struct Mark: Codable, Sendable, Equatable {
        public enum Status: String, Codable, Sendable, CaseIterable {
            /// Built into the knowledge base.
            case applied
            /// Seen, not built in yet.
            case pending
            /// Nothing worth keeping (silence, pocket recording, test).
            case noise
            /// Could not be processed (unreadable, broken transcript).
            case failed
        }

        public var status: Status
        /// The agent's own reference, e.g. a registry id like `S1157`.
        public var source: String?
        public var comment: String?
        public var markedAt: Date
        public var noteId: String
        /// sha256 of the `.meta.json` when the mark was set.
        public var sidecarSHA256: String?
        /// Hashes of the text and of the analysis when the mark was set (`fingerprint.rs`): what lets
        /// a later listing say "unchanged since your mark" even though a sync bumped the sidecar.
        public var text: String
        public var analysis: String
        /// The hash of the words alone; nil for marks set before it existed.
        public var wording: String?

        public init(status: Status, source: String?, comment: String? = nil, markedAt: Date, noteId: String,
                    sidecarSHA256: String? = nil, text: String, analysis: String, wording: String? = nil) {
            self.wording = wording
            self.status = status
            self.source = source
            self.comment = comment
            self.markedAt = markedAt
            self.noteId = noteId
            self.sidecarSHA256 = sidecarSHA256
            self.text = text
            self.analysis = analysis
        }
    }

    public struct PassBoundary: Codable, Sendable, Equatable {
        /// `changed_notes` with `since: "last_pass"` starts here.
        public var asOf: Date
        public var cursor: String?
        public var comment: String?
        public var setAt: Date

        public init(asOf: Date, cursor: String?, comment: String?, setAt: Date) {
            self.asOf = asOf
            self.cursor = cursor
            self.comment = comment
            self.setAt = setAt
        }
    }

    struct Document: Codable {
        var schema = "AgentState@v1"
        /// Keyed by the note's file name: the note id is derived from the
        /// full path, the file name is what the agent's registry holds.
        var marks: [String: Mark] = [:]
        var pass: PassBoundary?
    }

    private var url: URL { directory.appendingPathComponent("marks.json") }

    /// The marks file as it is on disk now: nil while there is none. Every write is an
    /// atomic rename, so an equal stamp means the same marks and the same boundary, and a
    /// reader that kept an answer computed from them may keep it without reading anything.
    private struct FileStamp: Sendable, Equatable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    /// The marks file is there but could not be read as marks. An empty answer instead made
    /// the next change write that emptiness over every mark, so whoever writes, trashes or
    /// starts a pass after reading the marks stops here.
    public struct Unreadable: LocalizedError, Equatable {
        public let reason: String
        public var errorDescription: String? {
            "AgentState/marks.json cannot be read (\(reason)), so the secretary's marks are unknown and the file is left as it is. "
                + "Restore it from a backup. Only if there is none, move it aside: every note then counts as unmarked."
        }
    }

    /// Empty while there is no marks file; throws `Unreadable` when there is one that cannot be read.
    public func marks() throws -> [String: Mark] { try load().marks }

    /// The marks for showing only: an unreadable file looks like no marks.
    /// Nothing may be written, trashed or spent on the strength of this answer.
    public func marksForDisplay() -> [String: Mark] { (try? marks()) ?? [:] }

    /// Clears each mark only while it still equals the expected one (no other
    /// process re-marked it since it was read); returns the files cleared.
    @discardableResult
    public func clear(ifUnchanged expected: [String: Mark]) throws -> [String] {
        var cleared: [String] = []
        try mutate { doc in
            for (file, mark) in expected where doc.marks[file] == mark {
                doc.marks[file] = nil
                cleared.append(file)
            }
        }
        return cleared.sorted()
    }

    /// Decoded document, reused while the file is unchanged: decoding all marks
    /// (MBs of JSON) costs ~20 ms. Writes are atomic renames, so another process's
    /// write changes the inode/size/mtime stamp and invalidates this: the file
    /// is decoded again only when its stamp moved, never on a timer.
    private final class DocumentCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stamp: FileStamp, document: Document)] = [:]
        func get(_ path: String, _ stamp: FileStamp) -> Document? {
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[path], entry.stamp == stamp else { return nil }
            return entry.document
        }
        func set(_ path: String, _ stamp: FileStamp, _ document: Document) {
            lock.lock(); defer { lock.unlock() }
            entries[path] = (stamp, document)
        }
    }
    private static let cache = DocumentCache()

    private static func stamp(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return .init(inode: UInt64(info.st_ino), size: Int64(info.st_size),
                     seconds: Int(info.st_mtimespec.tv_sec), nanoseconds: Int(info.st_mtimespec.tv_nsec))
    }

    func load() throws -> Document {
        let path = url.path
        // Stamp first: a write between stat and read is then re-read next time.
        let before = Self.stamp(path)
        if let before, let cached = Self.cache.get(path, before) { return cached }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return Document() }
        catch { throw Unreadable(reason: error.localizedDescription) }
        let document: Document
        do { document = try Self.decoder.decode(Document.self, from: data) }
        catch { throw Unreadable(reason: "it is not a valid marks file, \(data.count) bytes") }
        if let before { Self.cache.set(path, before, document) }
        return document
    }

    func mutate(_ change: (inout Document) -> Void) throws {
        try AgentStateLock.withLock(in: directory, name: "marks") {
            var doc = try load()
            change(&doc)
            try Self.encoder.encode(doc).write(to: url, options: .atomic)
        }
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        // `.iso8601`, with the encoder's own `yyyy-MM-ddTHH:mm:ssZ` parsed directly:
        // a formatter call per mark was most of reading ~8k marks.
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = MarkDate.parseUTC(string) ?? MarkDate.formatter.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected date string to be ISO8601-formatted.")
        }
        return decoder
    }()

    enum MarkDate {
        nonisolated(unsafe) static let formatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = .withInternetDateTime
            return formatter
        }()

        /// Exactly `yyyy-MM-ddTHH:mm:ssZ` with in-range fields; anything else is nil.
        static func parseUTC(_ string: String) -> Date? {
            let b = Array(string.utf8)
            guard b.count == 20, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58, b[19] == 90 else { return nil }
            func number(_ range: Range<Int>) -> Int? {
                var value = 0
                for i in range { guard (48...57).contains(b[i]) else { return nil }; value = value * 10 + Int(b[i] - 48) }
                return value
            }
            guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
                  let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
                  year >= 1, (1...12).contains(month), (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard (1...lengths[month - 1]).contains(day) else { return nil }
            // Days from 1970-01-01 in the proleptic Gregorian calendar.
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            return Date(timeIntervalSince1970: TimeInterval(days * 86_400 + hour * 3_600 + minute * 60 + second))
        }
    }
}

/// Cross-process lock for the `AgentState` files: the MCP server and the
/// retranscription worker are separate processes writing the same JSON.
public enum AgentStateLock {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        public init(description: String) { self.description = description }
    }

    public static func withLock<T>(in directory: URL, name: String, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent(".\(name).lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure(description: "cannot open the \(name) lock in \(directory.path)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure(description: "cannot lock \(name)") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
