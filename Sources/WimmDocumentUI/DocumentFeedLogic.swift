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

    public init(block: PersonalDocument.Block, in document: PersonalDocument, docName: String) async throws {
        let selector = try await DocumentNoteWriter.tail(of: Self.plainText(block.shown)).selector()
        source = Self.documentSource
        doc = docName
        let section = document.section(of: block)
        self.section = section?.id
        heading = section?.heading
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
    /// already there.
    public func stamp(_ noteURL: URL) throws {
        try NoteChange.make("fields", ["merge": [NoteOrigin.metadataKey: originFields]], of: noteURL)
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

    /// `StudioInbox.Change.hash` of paragraphs marked read since the baseline.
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
        diff.changes.filter { !current.blocks[$0.blockID].isHeading && !seen.contains($0.hash) }
    }

    /// Screen 8 reads the text alone: a question marker (`**[Q58]**`) points
    /// at the queue, an open-matter marker (`**[D12]**`) is bookkeeping; neither
    /// is part of the text.
    public static func readingMarkdown(_ markdown: String) -> String {
        SecretaryOpenItems.stripping(markdown)
            .replacingOccurrences(of: #"\s*\*\*\[(?:\?|Q)\d+\]\*\*"#, with: "", options: .regularExpression)
    }
}
