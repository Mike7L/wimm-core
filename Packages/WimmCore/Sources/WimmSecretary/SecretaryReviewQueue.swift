import Foundation

/// Questions to the user in `secretary/review_queue.md`: list items under
/// "## Открытые вопросы", each with a permanent `Q<n>`.
///
/// A question may carry answer options as a sub-list, so the owner can answer
/// with one tap (format: `docs/Secretary_Question_Options_Proposal_2026-11-20.md`):
///
///     - **Q58. Работа.** Куда поставить абзац про клуб? [S12]
///       - a) Оставить в «Работе»
///         - плюс: рядом с датами
///         - минус: глава уже длинная
///       - b) Перенести в «Друзья»
///       - Рекомендую: b — там уже есть вся история клуба.
///
/// A question without a valid sub-list is plain text. The core reads the file
/// (`document_changes/questions.rs`); the web feed has a parser of its own
/// (`Apps/WimmStudioWeb/server/inboxApi.ts`, `parseQuestions`): keep both in step.
public enum SecretaryReviewQueue {
    public struct Option: Codable, Sendable, Equatable {
        /// Short key the answer names: `a`, `b`, `1`… (lowercased).
        public let key: String
        public let label: String
        public var pros: [String]?
        public var cons: [String]?

        public init(key: String, label: String, pros: [String]? = nil, cons: [String]? = nil) {
            self.key = key; self.label = label; self.pros = pros; self.cons = cons
        }
    }

    public struct Question: Identifiable, Codable, Sendable, Equatable {
        public let number: Int
        public let text: String
        public let sources: [String]
        /// At least two options with distinct keys, or nil for a free-text question.
        public var options: [Option]?
        /// Key of the option the secretary recommends, with its reason.
        public var recommend: String?
        public var why: String?
        public var id: Int { number }

        public init(number: Int, text: String, sources: [String], options: [Option]? = nil,
                    recommend: String? = nil, why: String? = nil) {
            self.number = number; self.text = text; self.sources = sources
            self.options = options; self.recommend = recommend; self.why = why
        }
    }

    /// What a one-tap answer says; the note is "По Q<n> — " + this, the same
    /// route as a typed answer.
    public static func answerText(for option: Option) -> String {
        "вариант \(option.key): \(option.label)"
    }

    /// The highest `Q…` number anywhere in the queue file, resolved questions included; 0 for none.
    /// A new question takes the next one, and the pass summary reads the same count back.
    public static func lastNumber(in markdown: String) -> Int {
        let ns = markdown as NSString
        return try! NSRegularExpression(pattern: #"\bQ([0-9]+)\b"#, options: [.caseInsensitive])
            .matches(in: markdown, range: NSRange(location: 0, length: ns.length))
            .compactMap { Int(ns.substring(with: $0.range(at: 1))) }.max() ?? 0
    }
}
