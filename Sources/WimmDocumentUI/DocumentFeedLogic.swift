import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

// The iPhone's "Лента" (screen 9) and "Ответ" (screen 10), as plain logic:
// which changed paragraphs are still unread, which questions are still open,
// and the anchor a reply note carries. The phone never edits the document or
// writes `threads.jsonl`; a reply is an ordinary note with a sidecar `origin`.

/// The paragraph (or question) a reply note answers, stored under the
/// sidecar's `origin` with the same keys `DocumentNoteWriter` writes on the
/// Mac. Note reads and secretary packets print it as the note's context.
public struct DocumentReplyAnchor: Sendable, Equatable {
    public static let documentSource = "personal-document"
    public static let questionSource = "review-question"

    public var source: String
    public var doc: String?
    public var section: String?
    public var heading: String?
    public var quote: String?
    /// Context for the secretary in plain words (a question's text, a reaction's meaning).
    public var prompt: String?
    /// A question number when the reply answers `Q<n>`.
    public var question: Int?

    public init(block: PersonalDocument.Block, in document: PersonalDocument, docName: String) {
        source = Self.documentSource
        doc = docName
        let section = document.section(of: block)
        self.section = section?.id
        heading = section?.heading
        let plain = Self.plainText(document.displayMarkdown(for: block))
        let selector = DocumentNoteWriter.tailSelector(of: plain)
        quote = selector.quote.isEmpty ? nil : selector.quote
    }

    public init(question: SecretaryReviewQueue.Question) {
        source = Self.questionSource
        self.question = question.number
        prompt = "Reply to the secretary's question Q\(question.number): \(question.text)"
    }

    /// The same anchor, for a reaction instead of words.
    public func reacting(_ reaction: DocumentReaction) -> DocumentReplyAnchor {
        var copy = self
        copy.prompt = "Owner reaction \(reaction.emoji): \(reaction.instruction)"
        return copy
    }

    public var originFields: [String: String] {
        var fields = ["source": source]
        if let doc { fields["doc"] = doc }
        if let section { fields["section"] = section }
        if let heading { fields["heading"] = heading }
        if let quote { fields["quote"] = quote }
        if let prompt { fields["prompt"] = prompt }
        return fields
    }

    /// Merges the anchor into the note's `origin`, keeping the device keys
    /// already there. Every sidecar write goes through `mutateSidecar`.
    public func stamp(_ noteURL: URL) throws {
        let fields = originFields
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: noteURL)) { metadata in
            var origin = metadata[NoteOrigin.metadataKey] as? [String: Any] ?? [:]
            for (key, value) in fields { origin[key] = value }
            metadata[NoteOrigin.metadataKey] = origin
            return true
        }
    }

    /// Reading text of a block: inline Markdown markers dropped, whitespace folded.
    public static func plainText(_ markdown: String) -> String {
        let attributed = (try? AttributedString(markdown: markdown,
                                                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        let text = attributed.map { String($0.characters) } ?? markdown
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// What the phone has already looked at in the feed. The baseline text lives
/// beside it; both stay on the phone and never sync.
public struct DocumentFeedState: Codable, Equatable, Sendable {
    public struct Answer: Codable, Equatable, Sendable {
        public let text: String
        /// The answer note's file name, for "Отменить".
        public let noteFile: String
        public init(text: String, noteFile: String) { self.text = text; self.noteFile = noteFile }
    }

    /// `StudioInbox.hash` of paragraphs marked read since the baseline.
    public var seenBlocks: Set<String> = []
    /// Questions answered on this phone, until the queue drops them.
    public var answers: [Int: Answer] = [:]

    public init(seenBlocks: Set<String> = [], answers: [Int: Answer] = [:]) {
        self.seenBlocks = seenBlocks; self.answers = answers
    }
}

public enum DocumentFeed {
    /// Changed body paragraphs not yet marked read. Headings alone are not cards.
    public static func unread(_ diff: StudioInbox.Diff, current: PersonalDocument,
                              seen: Set<String>) -> [StudioInbox.Change] {
        let bodies = Set(current.blocks.compactMap { block -> Int? in
            if case .body = block.kind { return block.id }
            return nil
        })
        return diff.changes.filter { bodies.contains($0.blockID) && !seen.contains($0.hash) }
    }

    /// Open questions of the queue that this phone has not answered yet.
    public static func openQuestions(queue: String, answered: [Int: DocumentFeedState.Answer]) -> [SecretaryReviewQueue.Question] {
        SecretaryReviewQueue.openQuestions(in: queue).filter { answered[$0.number] == nil }
    }

    /// Answers whose question has left the queue are done; keep the others.
    public static func pruned(_ answers: [Int: DocumentFeedState.Answer], queue: String) -> [Int: DocumentFeedState.Answer] {
        let open = Set(SecretaryReviewQueue.openQuestions(in: queue).map(\.number))
        return answers.filter { open.contains($0.key) }
    }

    /// Block id → the headings above it, outermost first.
    public static func headingPaths(in document: PersonalDocument) -> [Int: [String]] {
        var path: [(level: Int, title: String)] = []
        var result: [Int: [String]] = [:]
        for block in document.blocks {
            if case .heading(let level) = block.kind {
                path.removeAll { $0.level >= level }
                path.append((level, StudioInbox.title(block)))
                continue
            }
            result[block.id] = path.map(\.title)
        }
        return result
    }

    /// Screen 8 reads the text alone: a question marker (`**[Q58]**`) points
    /// at the queue, an open-matter marker (`**[D12]**`) is bookkeeping; neither
    /// is part of the text.
    public static func readingMarkdown(_ markdown: String) -> String {
        SecretaryOpenItems.stripping(markdown)
            .replacingOccurrences(of: #"\s*\*\*\[(?:\?|Q)\d+\]\*\*"#, with: "", options: .regularExpression)
    }
}
