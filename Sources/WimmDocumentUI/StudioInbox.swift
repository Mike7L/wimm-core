import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// Shared by Studio and the iPhone feed (screen 9).
/// What the secretary and agents left behind, read by the core straight from the files
/// they already write: paragraphs changed since a baseline copy of the
/// document, open questions in `secretary/review_queue.md`, and the pass
/// journal in `secretary/change_log.md`. Nothing here writes the workspace.
public enum StudioInbox {
    // MARK: - Paragraph changes

    public struct Change: Identifiable, Decodable, Sendable, Equatable {
        public enum Kind: String, Decodable, Sendable { case added, edited }
        public let blockID: Int
        public let kind: Kind
        /// The baseline paragraph this one most likely replaced (edited only).
        public let previous: String?
        public let section: String?
        public let text: String
        /// The key a read tick is stored under.
        public let hash: String
        public var id: Int { blockID }

        private enum CodingKeys: String, CodingKey { case blockID = "block", kind, previous, section, text, hash }
    }

    public struct Removal: Identifiable, Decodable, Sendable, Equatable {
        public let text: String
        /// Block of the current document closest to where the text used to be
        /// (its section heading when that survived).
        public let nearBlockID: Int?
        public let section: String?
        public let id: String

        private enum CodingKeys: String, CodingKey { case text, nearBlockID = "near", section, id = "hash" }
    }

    public struct Diff: Decodable, Sendable, Equatable {
        public let changes: [Change]
        public let removals: [Removal]
        public static let empty = Diff(changes: [], removals: [])
    }

    /// A moved paragraph and a new or removed `[Q…]` or `[D…]` marker are no change.
    public static func diff(baseline: URL, current: PersonalDocument) async throws -> Diff {
        try RustCore.document("document_changes", ["document": ["text": current.text], "earlier": ["file": baseline.path]])
    }

    // MARK: - Baselines

    public struct Baseline: Identifiable, Sendable, Equatable {
        public enum Kind: Sendable, Equatable { case seen, backup }
        public let kind: Kind
        public let url: URL
        public let date: Date
        public var id: String { url.path }

        public init(kind: Kind, url: URL, date: Date) { self.kind = kind; self.url = url; self.date = date }
    }

    /// Copies Wimm makes before every secretary run, newest first, each with the start of its run.
    public static func backups(for document: URL) async throws -> [Baseline] {
        struct Answer: Decodable {
            struct Copy: Decodable { let file: String, date: Date }
            let copies: [Copy]
        }
        let answer: Answer = try RustCore.document("document_copies", ["document": document.path])
        return answer.copies.map { Baseline(kind: .backup, url: URL(fileURLWithPath: $0.file), date: $0.date) }
    }

    // MARK: - Questions

    public typealias Question = SecretaryReviewQueue.Question

    public struct Questions: Decodable, Sendable, Equatable {
        /// Open questions of the queue, newest first.
        public let questions: [Question]
        /// Question number → the one paragraph that it is about, for the open and the answered ones that have one.
        public let blocks: [Int: Int]
    }

    /// `answered`: questions that may have left the queue and still want their paragraph.
    public static func questions(queue: String, answered: [Question] = [], in document: PersonalDocument?) async throws -> Questions {
        try RustCore.document("document_questions", [
            "document": ["text": document?.text ?? ""], "queue": ["text": queue],
            "answered": answered.map { ["number": $0.number, "sources": $0.sources] as [String: Any] },
        ])
    }

    // MARK: - Pass journal

    public struct Pass: Identifiable, Decodable, Sendable, Equatable {
        public let date: String
        public let label: String
        public let summary: String
        /// `secretary/runs/<id>` when the entry names a dispatcher run.
        public let runID: String?
        public var id: String { date + label + String(summary.prefix(40)) }

        private enum CodingKeys: String, CodingKey { case date, label, summary, runID = "run" }
    }

    /// The last entries of `change_log.md`, newest first.
    public static func passes(journal: URL) async throws -> [Pass] {
        struct Answer: Decodable { let passes: [Pass] }
        let answer: Answer = try RustCore.document("document_passes", ["journal": ["file": journal.path], "limit": 30])
        return answer.passes
    }
}
