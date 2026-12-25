import Foundation
import WimmDomain

/// Comments and reactions on a selection of a Markdown document, kept next to
/// the document instead of inside it (`docs/Document_Comments.md`).
///
/// The file is append-only JSON Lines shared by the owner (the Personal
/// document window) and the secretary (`wimm-cli comments`, or any agent that
/// appends the same records). A thread is folded from its records: the root
/// comment or reaction, replies, and status changes. Nothing is ever rewritten.
public struct DocumentCommentRecord: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case comment, reaction, reply, status }

    public let id: String
    public let kind: Kind
    /// Document path relative to the workspace root (or its file name).
    public let doc: String
    public let author: String
    public let at: String
    public let text: String?
    /// Root records: where the selection was.
    public let section: String?
    public let heading: String?
    public let quote: String?
    public let prefix: String?
    public let suffix: String?
    /// Reactions: the emoji and what it asks the secretary to do.
    public let reaction: String?
    public let intent: String?
    /// Replies and status changes: the thread they belong to.
    public let replyTo: String?
    public let status: String?
    /// Where the text came from when it was not typed, e.g.
    /// `voice:Recordings/Wimm_….m4a.meta.json#t=12.0-19.5` for a comment
    /// spoken while the selection was active. Optional; older lines lack it.
    public let via: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, doc, author, at, text, section, heading, quote, prefix, suffix, reaction, intent, status, via
        case replyTo = "reply_to"
    }
}

public enum DocumentCommentAuthor {
    public static let owner = "owner"
    public static let secretary = "secretary"
}

/// `open → answered → applied → resolved`, or `dropped` (withdrawn / "не помню").
public enum DocumentCommentStatus: String, Codable, Sendable {
    case open, answered, applied, resolved, dropped
    public var isClosed: Bool { self == .resolved || self == .dropped }
}

/// The ready-made reactions. Each one names what it asks of the secretary, so
/// an agent never has to guess what an emoji meant.
public enum DocumentReaction: String, CaseIterable, Sendable {
    case agree, wrong, unclear, expand, trim, important

    public var emoji: String {
        switch self {
        case .agree: "👍"
        case .wrong: "❌"
        case .unclear: "❓"
        case .expand: "💡"
        case .trim: "✂️"
        case .important: "⭐"
        }
    }

    /// The instruction the secretary reads (English, stable; UI labels are localized).
    public var instruction: String {
        switch self {
        case .agree: "Owner confirms this text is correct; keep it as is."
        case .wrong: "Owner says this is wrong; ask what is right or fix it from the sources."
        case .unclear: "Owner does not understand this; rewrite it more plainly or explain."
        case .expand: "Owner wants more here; elaborate from the sources or ask."
        case .trim: "Owner finds this unneeded; shorten or remove it."
        case .important: "Owner marks this as important; keep it prominent."
        }
    }

    public init?(emoji: String) {
        guard let match = Self.allCases.first(where: { $0.emoji == emoji }) else { return nil }
        self = match
    }
}

/// A root comment or reaction with its replies and current status, as the core folds the file's records.
public struct DocumentCommentThread: Identifiable, Codable, Sendable, Equatable {
    public let root: DocumentCommentRecord
    public let replies: [DocumentCommentRecord]
    public let status: DocumentCommentStatus
    public var id: String { root.id }
    public var isReaction: Bool { root.kind == .reaction }
    public var selector: TextQuoteSelector {
        TextQuoteSelector(quote: root.quote ?? "", prefix: root.prefix ?? "", suffix: root.suffix ?? "")
    }
}

/// W3C-style text quote anchor: the selected text plus a little context on
/// each side, so it survives edits elsewhere and picks the right occurrence.
public struct TextQuoteSelector: Codable, Sendable, Hashable {
    public let quote: String
    public let prefix: String
    public let suffix: String

    public init(quote: String, prefix: String, suffix: String) {
        self.quote = quote; self.prefix = prefix; self.suffix = suffix
    }

    /// Where the words of each anchor stand in `text`, nil where they are gone. Words taken from the drawn text are
    /// found in its Markdown too.
    public static func ranges(of anchors: [TextQuoteSelector], in text: String) async throws -> [NSRange?] {
        struct Answer: Decodable { let ranges: [[Int]?] }
        let anchors = anchors.map { ["quote": $0.quote, "prefix": $0.prefix, "suffix": $0.suffix] }
        let answer: Answer = try RustCore.document("comments_ranges", ["text": text, "anchors": anchors])
        return answer.ranges.map { $0.map { NSRange(location: $0[0], length: $0[1]) } }
    }
}

/// A part of a drawn text. The text goes with it: until the part becomes an anchor, another one may be drawn.
public struct QuotedText: Sendable, Equatable {
    public let text: String
    public let range: NSRange
    public init(_ range: NSRange, of text: String) { self.range = range; self.text = text }

    public func selector() async throws -> TextQuoteSelector {
        struct Answer: Decodable { let anchor: TextQuoteSelector }
        let answer: Answer = try RustCore.document("comments_anchor", ["text": text, "start": range.location, "length": range.length])
        return answer.anchor
    }
}

/// What a comment points at: the document, its section and the quote.
public struct CommentTarget: Equatable, Sendable {
    public init(documentURL: URL, section: String?, heading: String?, selector: TextQuoteSelector) {
        self.documentURL = documentURL; self.section = section; self.heading = heading; self.selector = selector
    }
    public let documentURL: URL
    public let section: String?
    public let heading: String?
    public let selector: TextQuoteSelector
}

/// The comments of one document: `<root>/secretary/threads.jsonl` when it sits in a workspace with a `secretary/`
/// folder (the `_ME` layout), otherwise `<name>.threads.jsonl` beside it.
public struct DocumentCommentStore: Sendable {
    public let fileURL: URL
    /// The `doc` value of this document's records.
    public let doc: String

    public init(document: URL) throws {
        struct Answer: Decodable { let file: String, doc: String }
        let found: Answer = try RustCore.document("comments_file", ["document": document.standardizedFileURL.path])
        fileURL = URL(fileURLWithPath: found.file)
        doc = found.doc
    }

    public struct Snapshot: Decodable, Sendable {
        public let threads: [DocumentCommentThread]
        /// Lines that are not valid records; kept in the file, skipped here.
        public let skipped: Int
    }

    public func load() async throws -> Snapshot {
        func list(_ file: URL) throws -> Snapshot { try RustCore.document("comments_list", ["file": file.path, "doc": doc]) }
        return FileManager.default.fileExists(atPath: fileURL.path) ? try FileAccess.read.run(fileURL, list) : try list(fileURL)
    }

    /// The owner's comment, or a reaction alone. Any emoji is a reaction: one that is no `DocumentReaction` has the
    /// intent `custom`, and the secretary reads it beside the quote.
    public func add(on target: CommentTarget, text: String?, reaction: String?, via: String? = nil) async throws {
        let isReaction = reaction != nil && (text ?? "").isEmpty
        try append(["kind": isReaction ? "reaction" : "comment", "author": DocumentCommentAuthor.owner, "text": text,
                    "section": target.section, "heading": target.heading, "quote": target.selector.quote,
                    "prefix": target.selector.prefix, "suffix": target.selector.suffix, "reaction": reaction,
                    "intent": reaction.map { DocumentReaction(emoji: $0)?.rawValue ?? "custom" }, "via": via])
    }

    public func reply(to thread: String, text: String, author: String, status: DocumentCommentStatus? = nil) async throws {
        try append(["kind": "reply", "author": author, "text": text, "reply_to": thread, "status": status?.rawValue])
    }

    public func setStatus(_ status: DocumentCommentStatus, of thread: String, author: String) async throws {
        try append(["kind": "status", "author": author, "reply_to": thread, "status": status.rawValue])
    }

    /// The core gives the record its name and time and adds it as one line.
    private func append(_ record: [String: String?]) throws {
        struct Answer: Decodable { let record: DocumentCommentRecord }
        let now = Date()
        let _: Answer = try FileAccess.append.run(fileURL) {
            try RustCore.document("comments_append", [
                "file": $0.path, "doc": doc, "record": record.compactMapValues { $0 },
                "now": Int64(now.timeIntervalSince1970 * 1000), "utc_offset": TimeZone.current.secondsFromGMT(for: now),
            ])
        }
    }
}

extension PersonalDocument {
    /// Thread id → block id for every thread that still lands somewhere: where its words stand, or in the paragraph
    /// that was surely made of them.
    public func place(_ threads: [DocumentCommentThread]) async throws -> [String: Int] {
        struct Answer: Decodable { let blocks: [String: Int] }
        guard !threads.isEmpty else { return [:] }
        let listed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(threads))
        let answer: Answer = try RustCore.document("comments_place", ["document": ["text": text], "threads": listed])
        return answer.blocks
    }
}
