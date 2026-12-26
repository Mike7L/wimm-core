import Foundation
import WimmDomain

/// What a list draws of a note. The core (`library_view.rs`) finds the notes, their dates and which text is shown;
/// every word on the screen that is not the note's own is the app's.
public struct LibraryRow: Decodable, Sendable, Equatable, Identifiable {
    /// The name in the view's folder: a note's one key.
    public let file: String
    public let id: UUID
    public let date: Date
    public let kind: NoteContent.Kind
    public let sidecar: LibraryNote.Sidecar?
    /// The first words of the shown text on one line; nil when there is nothing to show.
    public let preview: String?
    /// How many characters of `preview` are a Markdown heading.
    public let head: Int
    /// The width on a timeline, heard or read.
    public let minutes: Double
    /// In seconds.
    public let duration: Double?
    public let trashedAt: Date?
    private let chat: Bool?
    private let needsFileRun: Bool?
    private let otherState: LibraryNote.State?

    /// A saved AI session.
    public var isChat: Bool { chat == true }
    /// A recording that no file run has read yet.
    public var needsRun: Bool { needsFileRun == true }
    public var state: LibraryNote.State { otherState ?? .text }

    private enum CodingKeys: String, CodingKey {
        case file, id, date, kind, sidecar, preview, head, minutes, duration, chat
        case trashedAt = "trashed_at", needsFileRun = "needs_run", otherState = "state"
    }

    public init(file: String, id: UUID = UUID(), date: Date, kind: NoteContent.Kind, sidecar: LibraryNote.Sidecar? = nil,
                preview: String? = nil, head: Int = 0, minutes: Double = 1.0 / 6, duration: Double? = nil, trashedAt: Date? = nil,
                isChat: Bool = false, needsRun: Bool = false, state: LibraryNote.State = .text) {
        self.file = file; self.id = id; self.date = date; self.kind = kind; self.sidecar = sidecar
        self.preview = preview; self.head = head; self.minutes = minutes; self.duration = duration; self.trashedAt = trashedAt
        chat = isChat; needsFileRun = needsRun; otherState = state
    }
}

extension NoteReadError {
    /// A view tells each row once. After these errors an answer of it is lost, or the core no longer has it: only a new one tells everything.
    public var endsView: Bool { ["unknown_view", "bad_reply", "internal"].contains(code) }
}

/// One window's view of a folder of notes, which stays open in the core and tells only what is new since its last answer.
/// Its calls run one after another on a queue of its own: the core works on the thread that calls it, and a listing takes
/// longer than a thread of Swift's own pool may wait. A failed call throws; it never means that there are no notes.
public final class LibraryView: Sendable {
    public enum Folder: String, Sendable { case recordings, trash }
    /// `newest`: no rows, only the newest notes in full, for a window without a list.
    public enum Keep: String, Sendable { case all, newest }

    public enum Ask: Sendable, Equatable {
        /// When the window comes to the front: lists the folder only if it moved or was last listed long ago.
        case moved
        case all
        /// The next notes that are not read yet, while `left` is above 0.
        case step
        /// More of them at once, by several threads, while a window on the screen waits for the whole list.
        case hurry
        /// Names of files that were written, added or removed.
        case files([String])
    }

    /// At least so many of the newest notes, and all since a moment.
    public struct Newest: Sendable, Equatable {
        public let least: Int
        public let since: Date?
        public init(least: Int, since: Date?) { self.least = least; self.since = since }
    }

    public enum Only: String, Sendable { case all, voice, photo, scan, text, chat, untranscribed }

    public struct Answer: Decodable, Sendable {
        /// Rises when `rows`, `gone` or `newest` say something.
        public let revision: UInt64
        /// This call listed the folder.
        public let moved: Bool
        /// New or changed rows, by `file`.
        public let rows: [LibraryRow]
        public let gone: [String]
        /// Newest first and complete; nil when nothing in it changed since the last answer.
        public let newest: [LibraryNote]?
        /// Whether a note older than `newest` exists; nil when that was not asked for.
        public let hasOlder: Bool?
        /// Notes still to read for what was asked.
        public let left: Int
        public let total: Int

        private enum CodingKeys: String, CodingKey {
            case revision, moved, rows, gone, newest, left, total
            case hasOlder = "has_older"
        }
    }

    public struct Found: Decodable, Sendable {
        /// Newest first.
        public let files: [String]
        /// Notes not read yet: ask again when there are none.
        public let left: Int
    }

    private struct Opened: Decodable { let view: UInt64 }

    private let core: RustCore
    private let number: UInt64
    private let queue = DispatchQueue(label: "com.wimm.library", qos: .utility, autoreleaseFrequency: .workItem)

    /// Reads nothing yet. `isSearched` keeps the texts that `find` looks through. `isKept`, for a list of all recordings,
    /// starts with the rows that the last such view left on the disk and reads only the notes that changed since.
    public init(core: RustCore? = .current, folder: Folder = .recordings, keep: Keep = .all, isSearched: Bool = false,
                isKept: Bool = false) throws {
        guard let core else { throw NoteReadError(code: "no_core") }
        let opened: Opened = try core.ask("library_open", ["folder": folder.rawValue, "keep": keep.rawValue, "search": isSearched,
                                                           "kept": isKept])
        self.core = core
        number = opened.view
    }

    deinit { let _: Empty? = try? core.ask("library_close", ["view": number]) }

    /// `newest`, `rows` (how many to read) and `only` (what counts as one of them) hold for this call.
    public func look(_ ask: Ask, newest: Newest? = nil, rows: Int? = nil, only: Only? = nil) async throws -> Answer {
        var request: [String: Any] = ["view": number]
        switch ask {
        case .moved: request["ask"] = "moved"
        case .all: request["ask"] = "all"
        case .step: request["ask"] = "step"
        case .hurry: request["ask"] = "hurry"
        case .files(let names): request["ask"] = ["files": names]
        }
        if let newest {
            request["newest"] = ["least": newest.least, "since": newest.since.map { $0.syncMillis as Any } ?? NSNull()]
        }
        if let rows { request["rows"] = rows }
        if let only { request["only"] = only.rawValue }
        // Reading the whole library gives way to everything else on the device.
        return try await call("library_view", request, qos: ask == .step ? .utility : .userInitiated)
    }

    /// The notes that hold `query` as typed; an empty one finds nothing. Only for a view opened with `isSearched`.
    public func find(_ query: String) async throws -> Found {
        try await call("library_find", ["view": number, "query": query], qos: .userInitiated)
    }

    private func call<Answer: Decodable & Sendable>(_ op: String, _ request: [String: Any], qos: DispatchQoS) async throws -> Answer {
        nonisolated(unsafe) let request = request
        return try await withCheckedThrowingContinuation { continuation in
            queue.async(qos: qos, flags: .enforceQoS) {
                continuation.resume(with: Result { try self.core.ask(op, request) })
            }
        }
    }
}
