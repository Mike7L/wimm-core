import CryptoKit
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// Shared by Studio and the iPhone feed (screen 9).
/// What the secretary and agents left behind, read straight from the files
/// they already write: paragraphs changed since a baseline copy of the
/// document, open questions in `secretary/review_queue.md`, and the pass
/// journal in `secretary/change_log.md`. Nothing here writes the workspace.
public enum StudioInbox {
    // MARK: - Paragraph changes

    public struct Change: Identifiable, Sendable, Equatable {
        public enum Kind: Sendable, Equatable { case added, edited }
        public let blockID: Int
        public let kind: Kind
        /// The baseline paragraph this one most likely replaced (edited only).
        public let previous: String?
        public let section: String?
        public let text: String
        /// `StudioInbox.hash(text)`, the key a read tick is stored under.
        public let hash: String
        public var id: Int { blockID }

        public init(blockID: Int, kind: Kind, previous: String?, section: String?, text: String) {
            self.blockID = blockID; self.kind = kind; self.previous = previous
            self.section = section; self.text = text; hash = StudioInbox.hash(text)
        }
    }

    public struct Removal: Identifiable, Sendable, Equatable {
        public let text: String
        /// Block of the current document closest to where the text used to be
        /// (its section heading when that survived).
        public let nearBlockID: Int?
        public let section: String?
        public let id: String

        public init(text: String, nearBlockID: Int?, section: String?) {
            self.text = text; self.nearBlockID = nearBlockID; self.section = section; id = StudioInbox.hash(text)
        }
    }

    public struct Diff: Sendable, Equatable {
        public var changes: [Change] = []
        public var removals: [Removal] = []
        public static let empty = Diff()
        public init(changes: [Change] = [], removals: [Removal] = []) { self.changes = changes; self.removals = removals }
    }

    /// Block-level comparison. A block counts as unchanged when the same
    /// Markdown exists anywhere in the baseline, so moved paragraphs are quiet;
    /// a new block is "edited" when a vanished baseline block of the same
    /// section shares enough words with it.
    public static func diff(baseline: String, current: PersonalDocument) -> Diff {
        let old = PersonalDocument(text: baseline)
        let visibleOld = old.blocks.filter { !isHidden($0) }
        let oldTexts = Set(visibleOld.map { comparable($0.markdown) })
        let newTexts = Set(current.blocks.filter { !isHidden($0) }.map { comparable($0.markdown) })
        var vanished = visibleOld.filter { !newTexts.contains(comparable($0.markdown)) }
            .map { (block: $0, section: old.section(of: $0)?.heading, words: words($0.markdown)) }

        var result = Diff()
        for block in current.blocks where !isHidden(block) && !oldTexts.contains(comparable(block.markdown)) {
            let section = current.section(of: block)?.heading
            let own = words(block.markdown)
            var best: (index: Int, score: Double)?
            for (index, candidate) in vanished.enumerated() where candidate.section == section || isHeading(block) {
                let score = similarity(own, candidate.words)
                if score >= 0.35, score > (best?.score ?? 0) { best = (index, score) }
            }
            let previous = best.map { vanished.remove(at: $0.index).block.markdown }
            result.changes.append(Change(blockID: block.id, kind: previous == nil ? .added : .edited,
                                         previous: previous, section: section, text: block.markdown))
        }
        let headings = Dictionary(current.blocks.filter(isHeading).map { (title($0), $0.id) }, uniquingKeysWith: { a, _ in a })
        result.removals = vanished.map { item in
            Removal(text: item.block.markdown, nearBlockID: item.section.flatMap { headings[$0] }, section: item.section)
        }
        return result
    }

    /// Every heading that encloses one of `blockIDs` (the heading itself included).
    public static func ancestorHeadings(of blockIDs: [Int], in document: PersonalDocument) -> Set<Int> {
        var result: Set<Int> = []
        var stack: [(level: Int, id: Int)] = []
        let targets = Set(blockIDs)
        for block in document.blocks {
            if case .heading(let level) = block.kind {
                while let last = stack.last, last.level >= level { stack.removeLast() }
                stack.append((level, block.id))
            }
            if targets.contains(block.id) { result.formUnion(stack.map(\.id)) }
        }
        return result
    }

    public static func isHidden(_ block: PersonalDocument.Block) -> Bool {
        if case .hidden = block.kind { return true }
        return false
    }

    public static func isHeading(_ block: PersonalDocument.Block) -> Bool {
        if case .heading = block.kind { return true }
        return false
    }

    public static func title(_ block: PersonalDocument.Block) -> String {
        block.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
    }

    public static func normalized(_ markdown: String) -> String {
        markdown.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A question marker (`**[Q58]**`, legacy `**[?3]**`) points at the queue, and
    /// an open-matter marker (`**[D12]**`, placeholder `**[D]**`) is the host's
    /// bookkeeping: adding or removing one is not a text change. The web feed's
    /// `comparable` (`Apps/WimmStudioWeb/server/inboxApi.ts`) is the same; keep both in step.
    public static func comparable(_ markdown: String) -> String {
        normalized(SecretaryOpenItems.stripping(markdown)
            .replacingOccurrences(of: #"\s*\*\*\[(?:\?|Q)\d+\]\*\*"#, with: "", options: .regularExpression))
    }

    public static func hash(_ markdown: String) -> String {
        SHA256.hash(data: Data(normalized(markdown).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func words(_ text: String) -> Set<Substring> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count > 2 })
    }

    private static func similarity(_ a: Set<Substring>, _ b: Set<Substring>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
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

    /// Copies Wimm makes before every secretary run (`docs/.backups/<stem>.*before-secretary*`),
    /// newest first. The name's timestamp is the run start; the file date is older.
    public static func backups(for document: URL) -> [Baseline] {
        let folder = document.deletingLastPathComponent().appendingPathComponent(".backups", isDirectory: true)
        let stem = document.deletingPathExtension().lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(stem + ".") && name.contains("before-secretary") && !name.contains(".sources.")
        }.compactMap { url in
            guard let date = backupDate(url.lastPathComponent)
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
            return Baseline(kind: .backup, url: url, date: date)
        }.sorted { ($0.date, $0.url.lastPathComponent) > ($1.date, $1.url.lastPathComponent) } // `…_2` is the later one of a second.
    }

    public static func backupDate(_ name: String) -> Date? {
        // "2026-11-01-221705-before-secretary" or "20261030-manual-codex-1743-before-secretary".
        let patterns: [(String, String)] = [
            ("\\d{4}-\\d{2}-\\d{2}-\\d{6}", "yyyy-MM-dd-HHmmss"),
            ("\\d{8}-(?:[a-z]+-)*\\d{4}(?!\\d)", "yyyyMMddHHmm"),
        ]
        for (pattern, format) in patterns {
            guard let range = name.range(of: pattern, options: .regularExpression) else { continue }
            var stamp = String(name[range])
            if !format.contains("-") { stamp = stamp.filter(\.isNumber) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: stamp) { return date }
        }
        return nil
    }

    // MARK: - Questions

    /// Parsed by shared code, so the CLI and the apps read one format.
    public typealias Question = SecretaryReviewQueue.Question

    /// Open questions: list items under "## Открытые вопросы" (until the next
    /// level-2 heading), each carrying a permanent `Q<n>` and, optionally,
    /// answer options.
    public static func openQuestions(in markdown: String) -> [Question] {
        SecretaryReviewQueue.openQuestions(in: markdown)
    }

    /// Only place a question when all of its document citations point to
    /// one paragraph. The discussion section itself is not evidence of placement.
    public static func questionSourceBlocks(in document: PersonalDocument) -> [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        var discussionLevel: Int?
        for block in document.blocks {
            if case .heading(let level) = block.kind {
                if let current = discussionLevel, level <= current { discussionLevel = nil }
                if title(block).hasPrefix("Вопросы и наблюдения") { discussionLevel = level }
            }
            guard discussionLevel == nil, case .body = block.kind else { continue }
            for source in document.sources(in: block) {
                result[source.id, default: []].insert(block.id)
            }
        }
        return result
    }

    /// Question number → the one body paragraph that carries its `[Q58]` marker.
    public static func questionMarkerBlocks(in document: PersonalDocument) -> [Int: Int] {
        let pattern = try! NSRegularExpression(pattern: #"\[Q(\d+)\]"#)
        var found: [Int: Set<Int>] = [:]
        for block in document.blocks {
            guard case .body = block.kind else { continue }
            let ns = block.markdown as NSString
            for match in pattern.matches(in: block.markdown, range: NSRange(location: 0, length: ns.length)) {
                if let number = Int(ns.substring(with: match.range(at: 1))) { found[number, default: []].insert(block.id) }
            }
        }
        return found.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    /// The marker wins; without one, the question's citations must point to one paragraph.
    public static func questionBlock(_ question: Question, sourceBlocks: [String: Set<Int>], markerBlocks: [Int: Int] = [:]) -> Int? {
        if let marked = markerBlocks[question.number] { return marked }
        let matches = Set(question.sources.flatMap { sourceBlocks[$0] ?? [] })
        return matches.count == 1 ? matches.first : nil
    }

    public static func sourceIDs(in text: String) -> [String] { SecretaryReviewQueue.sourceIDs(in: text) }

    // MARK: - Pass journal

    public struct Pass: Identifiable, Sendable, Equatable {
        public let date: String
        public let label: String
        public let summary: String
        /// `secretary/runs/<id>` when the entry names a dispatcher run.
        public let runID: String?
        public var id: String { date + label + String(summary.prefix(40)) }

        public init(date: String, label: String, summary: String, runID: String?) {
            self.date = date; self.label = label; self.summary = summary; self.runID = runID
        }
    }

    /// `change_log.md` entries — one paragraph each, "date · what · [sources ·] summary" —
    /// newest first.
    public static func passes(in markdown: String, limit: Int = 30) -> [Pass] {
        markdown.components(separatedBy: "\n\n").compactMap { paragraph in
            let text = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.range(of: "^\\d{4}-\\d{2}-\\d{2}", options: .regularExpression) != nil else { return nil }
            let parts = text.components(separatedBy: " · ")
            guard parts.count >= 2 else { return nil }
            let runID = text.range(of: "\\d{8}-\\d{6}-[0-9a-f]{4}", options: .regularExpression).map { String(text[$0]) }
            // Third field is often a long S… list; the reader wants the prose.
            let rest = Array(parts.dropFirst(2))
            let prose = rest.count > 1 && rest[0].range(of: "^[S0-9, –—-]+$", options: .regularExpression) != nil
                ? rest.dropFirst().joined(separator: " · ") : rest.joined(separator: " · ")
            // "date · what happened" alone: the second field is the whole story.
            return Pass(date: String(parts[0].prefix(16)).replacingOccurrences(of: "T", with: " "),
                        label: prose.isEmpty ? "" : parts[1], summary: prose.isEmpty ? parts[1] : prose, runID: runID)
        }.reversed().prefix(limit).map { $0 }
    }
}

