import Foundation
import WimmInfrastructure

/// Open matters as markers on paragraphs of the personal document (user's
/// decision 2026-11-25, `docs/Open_Items_Markers_Plan_2026-11-25.md`).
///
/// A paragraph that ends with `**[D12]**` describes a matter still open; the
/// text of the matter is the paragraph itself. The secretary opens one with the
/// placeholder `**[D]**` and closes one by naming its number and a source; this
/// type numbers placeholders, removes closed markers, lists marked paragraphs
/// and keeps the closed numbers under "## Закрытые дела" in
/// `secretary/review_queue.md`:
///
///     ## Закрытые дела
///
///     - D12 · 2026-11-26 · S57 · Ведомства › Машина
///     - D7 · 2026-11-25 · без источника · Деньги
///
/// Everything that knows the marker's form lives here. Code never decides that
/// a paragraph is a matter, never closes one by its text, date or age, and
/// never extracts deadlines.
public enum SecretaryOpenItems {
    public struct Closing: Sendable, Equatable {
        public let number: Int
        /// The source that shows the matter done or cancelled; nil is written as «без источника».
        public let source: String?
        public init(number: Int, source: String?) { self.number = number; self.source = source }
    }

    public struct Settled: Sendable, Equatable {
        public let document: String
        public let queue: String
        /// Numbers given to placeholders, top down.
        public let opened: [Int]
        /// Markers removed for a `Closing`.
        public let closed: [Int]
        /// Numbers whose marker is gone without a closing; journaled «без источника».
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

    public static let journalHeading = "## Закрытые дела"
    static let withoutSource = "без источника"

    // MARK: - Markers in text

    /// Numbers of the `**[D12]**` markers in `markdown`, in order, each once.
    public static func numbers(in markdown: String) -> [Int] {
        guard markdown.contains("**[D") else { return [] }
        var seen = Set<Int>()
        return captures(marker, in: markdown).filter { seen.insert($0).inserted }
    }

    /// How many `**[D]**` placeholders `markdown` holds.
    public static func placeholders(in markdown: String) -> Int {
        guard markdown.contains("**[D]**") else { return 0 }
        return placeholder.numberOfMatches(in: markdown, range: NSRange(location: 0, length: (markdown as NSString).length))
    }

    /// The text without markers and placeholders, each with the spaces before it.
    /// A marker is not a text change: comparisons and plain reading use this.
    public static func stripping(_ markdown: String) -> String {
        guard markdown.contains("**[D") else { return markdown }
        return anyMarker.stringByReplacingMatches(in: markdown, range: NSRange(location: 0, length: (markdown as NSString).length), withTemplate: "")
    }

    /// Matter numbers a note names: «D12», «Д12», «по дэ 12». The word «дело» is
    /// not a sign: "по делу 19" in the user's text is about something else.
    public static func named(in text: String) -> Set<Int> { Set(captures(namedNumber, in: text)) }

    /// "D12" or "12" → 12.
    public static func number(_ item: String) -> Int? {
        let trimmed = item.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.hasPrefix("D") || trimmed.hasPrefix("d") ? trimmed.dropFirst() : Substring(trimmed)
        guard !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return Int(digits)
    }

    // MARK: - Journal of closed matters

    /// Numbers listed under "## Закрытые дела" of the queue file, top down.
    public static func closedNumbers(in queue: String) -> [Int] {
        guard queue.contains(journalHeading) else { return [] }
        var inJournal = false, found: [Int] = []
        for line in queue.components(separatedBy: "\n") {
            if line.hasPrefix("## ") { inJournal = isJournalHeading(line); continue }
            if inJournal, let number = captures(journalLine, in: line).first { found.append(number) }
        }
        return found
    }

    /// The highest number ever given: markers in the document and the journal; 0 for none.
    public static func lastNumber(document: String, queue: String) -> Int {
        max(numbers(in: document).max() ?? 0, closedNumbers(in: queue).max() ?? 0)
    }

    // MARK: - Settle

    /// Brings markers and journal into step, without a model:
    /// every `**[D]**` placeholder gets the next number, top down; every
    /// `closing` whose marker stands in the document loses it and gets a
    /// journal line; a number up to the last one that is neither in the
    /// document nor in the journal (the marker was erased by hand) is journaled
    /// «без источника». `previous` is the document before the edits being
    /// settled, when the caller has it: its markers count as given numbers and
    /// tell where an erased marker stood. Settling a settled pair changes nothing.
    public static func settle(document: String, queue: String, closing: [Closing] = [], date: String,
                              previous: String? = nil) -> Settled {
        let present = Set(numbers(in: document)), journal = Set(closedNumbers(in: queue))
        let before = previous.map { Set(numbers(in: $0)) } ?? []
        let last = max(present.max() ?? 0, journal.max() ?? 0, before.max() ?? 0)
        var text = document, lines: [String] = [], closed: [Int] = []
        lazy var earlier = previous.map(paths) ?? [:]
        if !closing.isEmpty {
            let places = paths(in: document)
            for item in closing where !closed.contains(item.number) {
                if present.contains(item.number) {
                    text = removing(item.number, from: text)
                    lines.append(journalEntry(item.number, date: date, source: item.source, path: places[item.number]))
                } else if before.contains(item.number), !journal.contains(item.number) {
                    // The settled edit already took the marker out; the closing still names its source.
                    lines.append(journalEntry(item.number, date: date, source: item.source, path: earlier[item.number]))
                } else { continue }
                closed.append(item.number)
            }
        }
        let vanished = last == 0 ? [] : (1...last).filter { !present.contains($0) && !journal.contains($0) && !closed.contains($0) }
        for number in vanished { lines.append(journalEntry(number, date: date, source: nil, path: earlier[number])) }
        var opened: [Int] = []
        if placeholders(in: text) > 0 {
            let ns = NSMutableString(string: text)
            let matches = placeholder.matches(in: text, range: NSRange(location: 0, length: ns.length))
            opened = matches.indices.map { last + 1 + $0 }
            for (index, match) in matches.enumerated().reversed() {
                ns.replaceCharacters(in: match.range, with: "**[D\(opened[index])]**")
            }
            text = ns as String
        }
        return Settled(document: text, queue: lines.isEmpty ? queue : journaling(lines, in: queue),
                       opened: opened, closed: closed, vanished: vanished)
    }

    /// Settles the workspace's document and queue file in place. The caller holds
    /// the run lock (`secretary/runs/.lock`); only changed files are written. Throws before
    /// any write when the queue file is there but is not readable text.
    @discardableResult
    static func settle(workspace: SecretaryWorkspace, closing: [Closing] = [], previous: String? = nil,
                       date: Date = Date(), backUp: Bool = false) throws -> Settled {
        let queueURL = workspace.root.appendingPathComponent("secretary/review_queue.md")
        let document = try String(contentsOf: workspace.document, encoding: .utf8)
        let queue: String
        do { queue = try String(contentsOf: queueURL, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { queue = "" }
        let settled = settle(document: document, queue: queue, closing: closing, date: day(date), previous: previous)
        if settled.document != document {
            if backUp { _ = try SecretaryDispatcher.backUp(workspace.document, at: date) }
            try Data(settled.document.utf8).write(to: workspace.document, options: .atomic)
        }
        if settled.queue != queue { try Data(settled.queue.utf8).write(to: queueURL, options: .atomic) }
        return settled
    }

    /// `wimm-cli secretary items <doc> --settle`: the same under the workspace's run
    /// lock, with the document backed up before it changes. Refuses while a run holds the lock.
    public static func settleLocked(document: URL, now: Date = Date()) throws -> Settled {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: SecretaryClock.runID(now) + "-items")
        defer { lock.release() }
        return try settle(workspace: workspace, date: now, backUp: true)
    }

    /// The local day a pass or command ran, as the journal writes it.
    static func day(_ date: Date) -> String { String(SecretaryClock.stamp(date).prefix(10)) }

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
    private static let placeholder = regex(#"\*\*\[D\]\*\*"#)
    private static let anyMarker = regex(#"[ \t]*\*\*\[D\d*\]\*\*"#)
    private static let journalLine = regex(#"^[ \t]*-[ \t]+D(\d+)\b"#)
    private static let namedNumber = regex(#"(?<![\p{L}\p{N}])(?:D|Д|дэ)\s?(\d+)\b"#, [.caseInsensitive])
    private static let citation = regex(#"\[(S\d+)\]"#)

    private static func captures(_ regex: NSRegularExpression, in text: String) -> [Int] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { Int(ns.substring(with: $0.range(at: 1))) }
    }

    private static func isJournalHeading(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).lowercased() == journalHeading.lowercased()
    }

    private static func removing(_ number: Int, from text: String) -> String {
        regex("[ \\t]*\\*\\*\\[D\(number)\\]\\*\\*")
            .stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
    }

    /// Number → heading path of the paragraph that carries its marker, as the journal writes it:
    /// without the `#` signs and without the document's title (its only level-1 heading).
    private static func paths(in document: String) -> [Int: String] {
        guard document.contains("**[D") else { return [:] }
        let snapshot = SecretaryDocumentReader.Snapshot(document: document)
        let titled = snapshot.outline().filter { $0.depth == 1 }.count == 1
        var result: [Int: String] = [:]
        for item in snapshot.openItems() where result[item.number] == nil {
            var headings = item.path.components(separatedBy: " › ")
            if titled, headings.first?.hasPrefix("# ") == true { headings.removeFirst() }
            result[item.number] = headings.map { String($0.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " › ")
        }
        return result
    }

    private static func journalEntry(_ number: Int, date: String, source: String?, path: String?) -> String {
        "- D\(number) · \(date) · \(source ?? withoutSource) · \(path.flatMap { $0.isEmpty ? nil : $0 } ?? "—")"
    }

    /// New lines go on top of the section; a queue without the section gets it at the end.
    private static func journaling(_ entries: [String], in queue: String) -> String {
        var lines = queue.components(separatedBy: "\n")
        guard let heading = lines.firstIndex(where: { $0.hasPrefix("## ") && isJournalHeading($0) }) else {
            let body = queue.trimmingCharacters(in: .whitespacesAndNewlines)
            return (body.isEmpty ? "" : body + "\n\n") + journalHeading + "\n\n" + entries.joined(separator: "\n") + "\n"
        }
        var first = heading + 1
        while first < lines.count, lines[first].trimmingCharacters(in: .whitespaces).isEmpty { first += 1 }
        // A list directly below continues; anything else (prose, the next section, the end) is set apart.
        let continues = first < lines.count && lines[first].trimmingCharacters(in: .whitespaces).hasPrefix("- ")
        lines.replaceSubrange((heading + 1)..<first, with: [""] + entries + (continues ? [] : [""]))
        return lines.joined(separator: "\n")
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
