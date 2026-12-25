import Foundation
import WimmDomain
import WimmInfrastructure

/// Open matters as markers on paragraphs of the personal document (user's
/// decision 2026-11-25, `docs/Open_Items_Markers_Plan_2026-11-25.md`).
///
/// A paragraph that ends with `**[D12]**` describes a matter still open; the
/// text of the matter is the paragraph itself. The secretary opens one with the
/// placeholder `**[D]**` and closes one by naming its number and a source. The
/// Rust core (`src/open_items.rs`) gives the numbers, takes closed markers out
/// and keeps the closed ones in `secretary/review_queue.md`:
///
///     ## Закрытые дела
///
///     - D12 · 2026-11-26 · S57 · Ведомства › Машина
///     - D7 · 2026-11-25 · без источника · Деньги
///
/// Code never decides that
/// a paragraph is a matter, never closes one by its text, date or age, and
/// never extracts deadlines.
public enum SecretaryOpenItems {
    public struct Numbered: Decodable, Sendable, Equatable {
        /// Numbers given to placeholders, top down.
        public let opened: [Int]
        /// Numbers whose marker was erased; journaled «без источника».
        public let vanished: [Int]
    }

    public struct Item: Codable, Sendable, Equatable {
        public let number: Int
        /// Block ID of the paragraph in this document version ("b12").
        public let id: String
        /// Headings above the paragraph, outermost first, as `SecretaryDocumentReader` gives them.
        public let path: String
        public let text: String
        public let sources: [String]
    }

    // MARK: - Markers in text

    /// Numbers of the `**[D12]**` markers in `markdown`, in order, each once.
    public static func numbers(in markdown: String) -> [Int] {
        guard markdown.contains("**[D") else { return [] }
        var seen = Set<Int>()
        return captures(marker, in: markdown).filter { seen.insert($0).inserted }
    }

    /// The text without markers and placeholders, each with the spaces before it.
    /// A marker is not a text change: comparisons and plain reading use this.
    public static func stripping(_ markdown: String) -> String {
        guard markdown.contains("**[D") else { return markdown }
        return anyMarker.stringByReplacingMatches(in: markdown, range: NSRange(location: 0, length: (markdown as NSString).length), withTemplate: "")
    }

    /// "D12" or "12" → 12.
    public static func number(_ item: String) -> Int? {
        let trimmed = item.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.hasPrefix("D") || trimmed.hasPrefix("d") ? trimmed.dropFirst() : Substring(trimmed)
        guard !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return Int(digits)
    }

    // MARK: - Numbering

    private struct Question: RustCoreRequest {
        let op = "secretary_items", `private` = PrivateMode.isEnabled
        let document: String, previous: String?, run: String?, utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, document, previous, run, utcOffset = "utc_offset" }
    }

    private struct Answer: Decodable { let numbered: Numbered?, refused: String? }

    /// Brings markers and journal into step, without a model: every `**[D]**` placeholder gets the next number, and a
    /// number whose marker was erased by hand is journaled. `previous` is the document before the run and tells where
    /// an erased marker stood. `run` names the run whose lock the caller holds; without one the core takes the lock
    /// and copies the document first.
    @discardableResult
    public static func number(document: URL, previous: String? = nil, run: String? = nil, core: RustCore) throws -> Numbered {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let answer: Answer = try core.call(Question(document: document.path, previous: previous, run: run))
        guard let numbered = answer.numbered else { throw SecretaryCore.Failure.refused(answer.refused ?? "The core gave no numbers.") }
        return numbered
    }

    // MARK: - List

    /// Marked paragraphs in document order; a paragraph with two markers is listed twice.
    public static func items(in document: String) -> [Item] {
        guard document.contains("**[D") else { return [] }
        return SecretaryDocumentReader.Snapshot(document: document).openItems()
    }

    static func sources(in text: String) -> [String] {
        var seen = Set<String>()
        let ns = text as NSString
        return citation.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }.filter { seen.insert($0).inserted }
    }

    // MARK: - Private

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let marker = regex(#"\*\*\[D(\d+)\]\*\*"#)
    private static let anyMarker = regex(#"[ \t]*\*\*\[D\d*\]\*\*"#)
    private static let citation = regex(#"\[(S\d+)\]"#)

    private static func captures(_ regex: NSRegularExpression, in text: String) -> [Int] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { Int(ns.substring(with: $0.range(at: 1))) }
    }
}

extension SecretaryDocumentReader.Snapshot {
    /// Paragraphs that carry a `**[D12]**` marker, with the same block IDs and paths as every other read.
    public func openItems() -> [SecretaryOpenItems.Item] { markedBlocks().flatMap { block in
        SecretaryOpenItems.numbers(in: block.text).map { number in
            SecretaryOpenItems.Item(number: number, id: block.id, path: block.path ?? "",
                                    text: block.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                    sources: SecretaryOpenItems.sources(in: block.text))
        }
    } }
}
