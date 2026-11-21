import Foundation
import WimmInfrastructure

/// The notes list's search over the personal document: the same literal,
/// case-insensitive scan as the note search, over body blocks.
public enum DocumentSearch {
    public struct Hit: Identifiable, Sendable, Equatable {
        public var id: Int { blockID }
        public let blockID: Int
        /// Headings above the block, outermost first ("Квартира › Ремонт").
        public let path: [String]
        /// The block's text around the match, split at the match.
        public let before: String
        public let match: String
        public let after: String
    }

    /// Same folding as the note search (`RecordingSearchIndex.normalize`).
    public static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().precomposedStringWithCanonicalMapping
    }

    /// Plain text of a block: Markdown markers and source labels stay, a
    /// heading loses its hashes. Literal on purpose.
    static func plain(_ markdown: String) -> String {
        markdown.split(whereSeparator: \.isNewline).map { line in
            String(line.drop(while: { $0 == "#" || $0 == ">" || $0 == " " }))
        }.joined(separator: " ")
    }

    public static func hits(in document: PersonalDocument, query: String, limit: Int = 20,
                            context: Int = 60) -> [Hit] {
        let needle = normalize(query)
        guard !needle.isEmpty else { return [] }
        var path: [(level: Int, title: String)] = []
        var hits: [Hit] = []
        for block in document.blocks {
            switch block.kind {
            case .hidden:
                continue
            case .heading(let level):
                path.removeAll { $0.level >= level }
                path.append((level, plain(block.markdown).trimmingCharacters(in: .whitespaces)))
            case .body:
                let text = plain(block.markdown)
                let folded = text.lowercased().precomposedStringWithCanonicalMapping
                // Folding can change lengths; search the folded text, cut the original only when they agree.
                guard let found = folded.range(of: needle) else { continue }
                let (before, match, after): (String, String, String)
                if folded.count == text.count {
                    let start = folded.distance(from: folded.startIndex, to: found.lowerBound)
                    let length = folded.distance(from: found.lowerBound, to: found.upperBound)
                    let lower = text.index(text.startIndex, offsetBy: start)
                    let upper = text.index(lower, offsetBy: length)
                    before = String(text[..<lower].suffix(context))
                    match = String(text[lower..<upper])
                    after = String(text[upper...].prefix(context * 2))
                } else {
                    (before, match, after) = ("", "", String(text.prefix(context * 3)))
                }
                hits.append(Hit(blockID: block.id, path: path.map(\.title),
                                before: before.count == context ? "…" + before : before,
                                match: match, after: after))
                if hits.count >= limit { return hits }
            }
        }
        return hits
    }
}

/// Photos next to each other in the notes list (no other note between them,
/// same day) share one row. Display only: each photo stays its own note.
public enum PhotoRuns {
    public enum Row<Item> {
        case single(Item)
        case run([Item])
    }

    public static func rows<Item>(_ items: [Item], isPhoto: (Item) -> Bool) -> [Row<Item>] {
        var rows: [Row<Item>] = []
        var run: [Item] = []
        func close() {
            if run.count == 1 { rows.append(.single(run[0])) } else if run.count > 1 { rows.append(.run(run)) }
            run = []
        }
        for item in items {
            if isPhoto(item) {
                run.append(item)
            } else {
                close()
                rows.append(.single(item))
            }
        }
        close()
        return rows
    }

    /// The small tiles under a run's time: the photos after the first, at most
    /// three; a longer rest shows two and "+N".
    public static func smallTiles(count: Int) -> (shown: Int, more: Int) {
        let rest = max(0, count - 1)
        return rest <= 3 ? (rest, 0) : (2, rest - 2)
    }
}

/// "Рядом по времени": other notes that started within ten minutes of this one.
public enum NearbyNotes {
    public static let window: TimeInterval = 10 * 60

    public static func nearby<Item>(_ items: [Item], around start: Date, excluding isSelf: (Item) -> Bool,
                                    date: (Item) -> Date) -> [Item] {
        items.filter { !isSelf($0) && abs(date($0).timeIntervalSince(start)) <= window }
            .sorted { date($0) < date($1) }
    }
}
