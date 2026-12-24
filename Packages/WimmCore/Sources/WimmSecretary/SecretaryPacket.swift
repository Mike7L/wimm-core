import Foundation
import WimmDomain
import WimmInfrastructure

/// Ephemeral input/output for a tool-free secretary. No semantic index or note writes.
struct SecretaryPacket {
    struct Block: Codable {
        let id: String
        let section: String
        let text: String
        let start: Int
        let length: Int
    }
    struct Edit: Codable {
        let block: String
        let text: String
        var operation: String? = nil
        var match: String? = nil
    }
    struct Plan {
        let summary: String
        let sourceDecisions: [SecretaryResult.SourceDecision]
        let edits: [Edit]
        let questions: [String]
        /// Open matters the host accepted for closing (`resolveEdits`): a closing
        /// reaches `apply` only through validation.
        var closedItems: [SecretaryOpenItems.Closing]? = nil
    }
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct DecisionIssue: Codable {
        let source: String
        let message: String
    }
    struct InvalidDecisions: LocalizedError {
        let issues: [DecisionIssue]
        var errorDescription: String? { issues.map(\.message).joined(separator: "\n") }
    }

    static let changeLogPath = "secretary/change_log.md"

    let task: SecretaryTask
    let documentData: Data
    let registryData: Data
    let queueData: Data
    let blocks: [Block]
    let selected: [String]
    let receipts: [SecretaryReadReceipt]
    let newSources: [[String: Any]]
    let fullSourcesByID: [String: String]
    let payload: [String: Any]
    let system: String
    /// Format-2 heading insertions: blocks the host chose as anchors although the model never saw them.
    var hostAnchors: Set<String> = []
    /// Format-2 triage previews of sources above the solo limit, by source id. Never in `selected`:
    /// their only outcome is "not a note" (noise), never an edit or a read.
    var previewReceipts: [String: SecretaryReadReceipt] = [:]
    /// Everything that waited for a pass when this packet was prepared, for the boundary: with
    /// the journals still waiting for quiet, without user holds. nil in a restored packet.
    var waiting: [SecretaryWaitingNote]? = nil

    var hostQueues: SecretaryHostQueues {
        SecretaryHostQueues(waitingForText: (payload["no_text_sources"] as? [Any])?.count ?? 0,
                            waitingForViewing: (payload["viewing_sources"] as? [Any])?.count ?? 0,
                            skipped: (payload["skipped_sources"] as? [Any])?.count ?? 0,
                            unfinished: (payload["unfinished_sources"] as? [Any])?.count ?? 0)
    }

    // Compiled once: a 700 KB document has ~8k blocks, and each call compiled its pattern again.
    private static let blockRegex = try! NSRegularExpression(pattern: #"(?s).+?(?:\n[ \t]*\n|\z)"#)
    private static let openQuestionsRegex = try! NSRegularExpression(pattern: #"^## Открытые вопросы[^\n]*\n.*?(?=^## |\z)"#, options: [.anchorsMatchLines, .dotMatchesLineSeparators])
    private static let questionMarkerRegex = try! NSRegularExpression(pattern: #"\[Q(\d+)\]"#)
    private static let questionItemRegex = try! NSRegularExpression(pattern: #"^[ \t]*-[ \t]+(?:\*\*)?Q(\d+)\."#)
    /// A question number as a note names it: «Q58», «по ку 58», «вопрос номер 58».
    private static let namedQuestionRegex = try! NSRegularExpression(
        pattern: #"(?:\bQ|\bку|\bкью|\bвопрос\p{L}*\s+(?:номер\s+|№\s*)?)\s?(\d+)\b"#, options: [.caseInsensitive])
    private static let headingRegex = try! NSRegularExpression(pattern: #"\A(?:[ \t]*<a\b[^\n]*</a>[ \t]*\n)*[ \t]*(#{1,6})[ \t]+([^\n]+)"#)
    private static let definitionRegex = try! NSRegularExpression(pattern: #"(?m)^\[[SUW][0-9]+\]:"#)
    private static let contextIDRegex = try! NSRegularExpression(pattern: #"\b[SUW][0-9]+\b"#)
    private static let stopTerms: Set<String> = ["только", "потом", "который", "которые", "потому", "сейчас", "запись", "заметка", "transcript", "source", "document", "refined", "current", "fallback"]

    /// The last document parsed: one prepare splits the same document 3–4 times
    /// (packet build, export pages, manifest). Pure function of `text`, never stored.
    private final class LastBlocks: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        private var blocks: [Block] = []
        func get(_ key: String) -> [Block]? { lock.lock(); defer { lock.unlock() }; return text == key ? blocks : nil }
        func set(_ key: String, _ value: [Block]) { lock.lock(); defer { lock.unlock() }; text = key; blocks = value }
    }
    private static let lastBlocks = LastBlocks()

    static func blocks(_ text: String) -> [Block] {
        if let cached = lastBlocks.get(text) { return cached }
        let parsed = parseBlocks(text)
        lastBlocks.set(text, parsed)
        return parsed
    }

    private static func parseBlocks(_ text: String) -> [Block] {
        let regex = blockRegex
        let ns = text as NSString
        var section = ""
        // Blocks are cut from the Swift string, not from `ns`: an NSString substring is
        // UTF-16 behind a message send per character, and every later scan of the block
        // (terms, lowercasing, search) is several times slower on it. Matches come in
        // order, so the UTF-16 position is advanced, never recomputed from the start.
        let units = text.utf16
        var position = units.startIndex, offset = 0
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).enumerated().map { index, match in
            let start = units.index(position, offsetBy: match.range.location - offset)
            let end = units.index(start, offsetBy: match.range.length)
            position = end; offset = match.range.location + match.range.length
            let value: String
            if let lower = start.samePosition(in: text), let upper = end.samePosition(in: text) {
                value = String(text[lower..<upper])
            } else {
                value = ns.substring(with: match.range)
            }
            if let heading = Self.heading(value) { section = String(heading.line.prefix(200)) }
            return Block(id: "b\(index)", section: section, text: value, start: match.range.location, length: match.range.length)
        }
    }
    static func openQuestions(_ queue: String) -> String {
        let regex = openQuestionsRegex
        let ns = queue as NSString
        return regex.firstMatch(in: queue, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) } ?? queue
    }
    /// The open questions one packet carries. A question whose `[Q58]` marker stands in the
    /// document belongs to that paragraph and travels with it: it is supplied when its block is
    /// among `supplied`, or when a source names its number («по Q58 — …»). A question without a
    /// marker has no place yet and comes too. The secretary asks about paragraphs it sees, so
    /// the questions already asked there are beside them; the rest of the queue is only counted.
    ///
    /// Questions are context, not evidence, so a long queue never stops the pass: over `limit`
    /// the ones that fit come in this order — paragraph in the packet, number named by a source,
    /// no marker — each group top down as the queue lists them, and the rest are counted.
    static func packetQuestions(_ queue: String, blocks: [Block], supplied: Set<String>, sources: [String],
                                limit: Int = 24_000) -> String {
        let open = openQuestions(queue)
        func numbers(_ regex: NSRegularExpression, in text: String) -> Set<Int> {
            let ns = text as NSString
            return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
                Int(ns.substring(with: $0.range(at: 1)))
            })
        }
        var placed: Set<Int> = [], present: Set<Int> = [], named: Set<Int> = []
        for block in blocks where block.text.contains("[Q") {
            let found = numbers(questionMarkerRegex, in: block.text)
            placed.formUnion(found)
            if supplied.contains(block.id) { present.formUnion(found) }
        }
        for source in sources { named.formUnion(numbers(namedQuestionRegex, in: source)) }

        // Queue lines: a question with its deeper lines (continuation, answer options), or one other line.
        var items: [(number: Int?, lines: [Substring])] = []
        var owner: (index: Int, indent: Int)?
        for line in open.split(separator: "\n", omittingEmptySubsequences: false) {
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            let blank = line.count == indent
            if !blank, let current = owner {
                if indent > current.indent { items[current.index].lines.append(line); continue }
                owner = nil
            }
            let number = numbers(questionItemRegex, in: String(line)).first
            items.append((number, [blank ? "" : line]))
            if number != nil { owner = (items.count - 1, indent) }
        }
        func size(_ index: Int) -> Int { items[index].lines.reduce(0) { $0 + $1.utf8.count + 1 } }
        /// 0 its paragraph is here, 1 a source names it, 2 not placed anywhere; nil waits for its paragraph.
        func rank(_ number: Int) -> Int? {
            present.contains(number) ? 0 : named.contains(number) ? 1 : placed.contains(number) ? nil : 2
        }
        var used = items.indices.filter { items[$0].number == nil }.reduce(0) { $0 + size($1) }
        var shown: Set<Int> = [], waiting = 0, unfit = 0
        let ranked = items.indices.compactMap { index in items[index].number.map { (index, rank($0)) } }
        waiting = ranked.filter { $0.1 == nil }.count
        for (index, _) in ranked.filter({ $0.1 != nil }).sorted(by: { ($0.1!, $0.0) < ($1.1!, $1.0) }) {
            if used + size(index) <= limit { used += size(index); shown.insert(index) } else { unfit += 1 }
        }
        guard waiting + unfit > 0 else { return open }
        var kept: [Substring] = []
        for index in items.indices where items[index].number == nil || shown.contains(index) {
            for line in items[index].lines where !(line.isEmpty && kept.last?.isEmpty == true) { kept.append(line) }
        }
        var note: [String] = []
        if waiting > 0 {
            note.append("Не показано вопросов: \(waiting). Каждый стоит пометкой `**[Q…]**` у абзаца, которого нет в этом пакете, и придёт вместе с ним.")
        }
        if unfit > 0 { note.append("Не поместилось в пакет вопросов: \(unfit).") }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + note.joined(separator: " ") + "\n"
    }
    static func terms(_ text: String) -> Set<String> {
        if let terms = simpleTerms(text) { return terms }
        let stop = stopTerms
        return Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 && !stop.contains($0) })
    }

    /// Scalars that are always a character of their own (none extends or joins a
    /// neighbour) and whose lower-case form is one scalar of the same kind: ASCII,
    /// Latin-1, Cyrillic letters and common punctuation. A text made only of these
    /// splits into the same terms scalar by scalar, without grapheme breaking.
    private static func isSimpleScalar(_ value: UInt32) -> Bool {
        value < 0x80 || (0xA0...0xFF).contains(value) && value != 0xAD
            || (0x400...0x482).contains(value) || (0x48A...0x4FF).contains(value)
            || (0x2010...0x2027).contains(value) || (0x2030...0x205E).contains(value) || value == 0x2116
    }

    /// `Character.isLetter || isNumber` per simple scalar, computed by those same properties.
    private static let wordScalars: [Bool] = (0...0x2116).map { value in
        guard isSimpleScalar(UInt32(value)), let scalar = Unicode.Scalar(UInt32(value)) else { return false }
        let character = Character(scalar)
        return character.isLetter || character.isNumber
    }

    /// `terms(text)` for a text of simple scalars only; nil otherwise.
    private static func simpleTerms(_ text: String) -> Set<String>? {
        let scalars = text.unicodeScalars, word = wordScalars, stop = stopTerms
        var out = Set<String>()
        var start: String.Index?, length = 0
        func finish(_ end: String.Index) {
            if let begin = start, length >= 4 {
                let term = String(text[begin..<end]).lowercased()
                if !stop.contains(term) { out.insert(term) }
            }
            start = nil; length = 0
        }
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let value = scalars[index].value
            guard isSimpleScalar(value) else { return nil }
            if word[Int(value)] {
                if start == nil { start = index }
                length += 1
            } else { finish(index) }
            index = scalars.index(after: index)
        }
        finish(scalars.endIndex)
        return out
    }

    /// Default document context for a packet (user decision 2026-10-31: 50 KB). 24 KB left most
    /// voice notes without their topic once the start (≈11 KB) and required sections were in.
    static let documentBudget = 50_000
    static func heading(_ text: String) -> (line: String, title: String, depth: Int)? {
        // The pattern is anchored: after leading spaces/tabs a heading starts with `#` or an `<a` anchor.
        guard let first = text.utf8.first(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") }),
              first == UInt8(ascii: "#") || first == UInt8(ascii: "<") else { return nil }
        // Personal Markdown may put an HTML anchor immediately before an ATX heading.
        let regex = headingRegex
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let hashes = ns.substring(with: match.range(at: 1))
        let title = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (hashes + " " + title, title.lowercased(), hashes.count)
    }

    static func isDefinition(_ text: String) -> Bool {
        // Cheap precheck: every match contains the bytes "]:".
        containsBytes(text, [0x5D, 0x3A]) && definitionRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func contextIDs(_ text: String) -> Set<String> {
        let regex = contextIDRegex
        let ns = text as NSString
        return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) })
    }

    struct ContextClause: Codable {
        let query: String
        let status: String
        let exactMatches: [String]
        let suppliedExactMatches: [String]
    }
    struct ContextMatch: Codable {
        let request: String
        let status: String
        let matchedBlocks: [String]
        let suppliedBlocks: [String]
        let omittedForBudget: [String]
        let referencedSources: [String]
        let unmatchedTerms: [String]
        var clauses: [ContextClause]? = nil
    }
    struct ContextSelection {
        let blocks: [Block]
        let reports: [ContextMatch]
    }

    /// Local document retrieval only. Round-robin across clauses prevents one large topic
    /// from consuming every byte; a heading and its first body block are admitted together.
    static func contextSelection(blocks: [Block], requests: [String], existing: Set<String>, limit: Int) -> ContextSelection {
        contextSelection(index: BlockIndex(blocks), requests: requests, existing: existing, limit: limit)
    }

    /// What the context search needs from every block, independent of the query. A
    /// long-lived reader (the MCP server) builds it once per document version.
    struct BlockIndex: Sendable {
        typealias Heading = (line: String, title: String, depth: Int)
        let blocks: [Block]
        let headings: [Heading?]
        let definitions: [Bool]
        let citations: [Set<String>]
        let lowered: [String]
        /// Blocks whose literal checks can run on the bytes of `lowered` (`isPlain`).
        let plain: [Bool]
        /// Word → blocks (citation definitions excluded) that contain it, and its words.
        let postings: [String: [Int]]
        let vocabulary: [String]
        /// Words of the headings above each block (its chapter, topic, period), not of
        /// the block's own heading line. A diary entry says "**Март.**" and leaves the
        /// year and the person to its headings; these words let it rank for them.
        let pathTerms: [Set<String>]
        /// Blocks that can match a query: every block but citation definitions.
        let searchable: Int

        init(_ blocks: [Block], headings: [Heading?]? = nil, definitions: [Bool]? = nil) {
            self.blocks = blocks
            let headings = headings ?? blocks.map { SecretaryPacket.heading($0.text) }
            self.headings = headings
            let definitions = definitions ?? blocks.map { SecretaryPacket.isDefinition($0.text) }
            self.definitions = definitions
            citations = blocks.map { SecretaryPacket.contextIDs($0.text) }
            lowered = blocks.map { $0.text.lowercased() }
            plain = blocks.map { SecretaryPacket.isPlain($0.text) }
            var postings: [String: [Int]] = [:]
            for (i, block) in blocks.enumerated() where !definitions[i] {
                for word in SecretaryPacket.terms(block.text) { postings[word, default: []].append(i) }
            }
            self.postings = postings
            vocabulary = Array(postings.keys)
            searchable = definitions.filter { !$0 }.count
            var chain: [(depth: Int, terms: Set<String>)] = [], above = Set<String>()
            pathTerms = headings.map { heading in
                guard let heading else { return above }
                while let last = chain.last, last.depth >= heading.depth { chain.removeLast() }
                let path = chain.reduce(into: Set<String>()) { $0.formUnion($1.terms) }
                chain.append((heading.depth, SecretaryPacket.terms(heading.title)))
                above = chain.reduce(into: Set<String>()) { $0.formUnion($1.terms) }
                return path
            }
        }

        /// How much a query word tells: rare words more than common ones (IDF).
        func weight(matchingBlocks count: Int) -> Double { log(1 + Double(searchable) / Double(1 + count)) }

        /// Blocks with `word` as a whole word. For three-letter query words ("CTO", "бар"),
        /// which `terms` leaves out of the postings: matched literally, not as a stem.
        func blocks(withWord word: String) -> Set<Int> {
            func isWord(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
            var out = Set<Int>()
            for (i, text) in lowered.enumerated() where !definitions[i] {
                var rest = text.startIndex..<text.endIndex
                while let r = text.range(of: word, range: rest) {
                    let before = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
                    let after = r.upperBound == text.endIndex ? nil : text[r.upperBound]
                    if !isWord(before) && !isWord(after) { out.insert(i); break }
                    rest = r.upperBound..<text.endIndex
                }
            }
            return out
        }

        /// Blocks with a word that starts with `stem`.
        func blocks(startingWith stem: String) -> Set<Int> {
            var out = Set<Int>()
            for word in vocabulary where word.hasPrefix(stem) { out.formUnion(postings[word]!) }
            return out
        }
    }

    /// A query word without its last two letters (at least four left): "налоговая" finds
    /// "налоговой", "страховка" finds "страховку" but not "страх".
    static func queryStem(_ word: String) -> String { String(word.prefix(max(4, word.count - 2))) }

    /// Text in which a literal search may compare bytes: every scalar is a character
    /// of its own, and lowercasing equals case folding and stays in the set — ASCII
    /// without CR (CR LF is one character), Latin-1 without µ and ß (they fold to
    /// other scalars), basic Cyrillic, common punctuation. For two such texts
    /// `a.lowercased().contains(b.lowercased())` and `a.range(of: b, options:
    /// .caseInsensitive) != nil` are both "the lowercased bytes of b occur in a's".
    static func isPlain(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x80 { if value == 0x0D { return false }; continue }
            guard (0xA0...0xFF).contains(value) && value != 0xAD && value != 0xB5 && value != 0xDF
                || (0x400...0x45F).contains(value)
                || (0x2010...0x2027).contains(value) || (0x2030...0x205E).contains(value) || value == 0x2116 else { return false }
        }
        return true
    }

    /// The lowercased bytes of a non-empty plain needle; nil sends the caller to the string path.
    static func plainNeedle(_ text: String) -> [UInt8]? {
        text.isEmpty || !isPlain(text) ? nil : Array(text.lowercased().utf8)
    }

    static func containsBytes(_ text: String, _ needle: [UInt8]) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { hay in
            needle.withUnsafeBufferPointer { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        } ?? Array(text.utf8).withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        }
    }

    static func contextSelection(index: BlockIndex, requests: [String], existing: Set<String>, limit: Int) -> ContextSelection {
        let blocks = index.blocks, headings = index.headings, citations = index.citations
        let definitions = index.definitions
        let lowered = index.lowered, plain = index.plain
        var stemBlocks: [String: Set<Int>] = [:]
        func matching(_ stem: String) -> Set<Int> {
            if let known = stemBlocks[stem] { return known }
            let found = stem.count == 3 ? index.blocks(withWord: stem) : index.blocks(startingWith: stem)
            stemBlocks[stem] = found
            return found
        }
        func covers(_ titleWords: Set<String>, _ stem: String) -> Bool { titleWords.contains { $0.hasPrefix(stem) } }
        struct Lane { let candidates: [Int] }
        var lanes: [Lane] = []
        var matched = Array(repeating: Set<Int>(), count: requests.count)
        for (requestIndex, request) in requests.enumerated() {
            for clause in request.split(separator: ";").map(String.init) {
                let lower = clause.lowercased()
                let ids = contextIDs(clause)
                // A word found in more than a tenth of the blocks names no topic.
                let short = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count == 3 }
                let query = Set(terms(clause).map(queryStem) + short).filter { matching($0).count <= max(3, blocks.count / 10) }
                let prefix = clause.split(separator: ":", maxSplits: 1).first.map(String.init) ?? clause
                let prefixWords = Set(terms(prefix).filter { $0.contains(where: \.isLetter) }.map(queryStem))
                var sections = Set<Int>()
                for (i, h) in headings.enumerated() {
                    guard let h else { continue }
                    let titleWords = terms(h.title).filter { $0.contains(where: \.isLetter) }
                    let overlap = query.filter { covers(titleWords, $0) }.count
                    let prefixMatch = clause.contains(":") && !prefixWords.isEmpty && prefixWords.allSatisfy { covers(titleWords, $0) }
                    guard lower.contains(h.title) || prefixMatch || (overlap >= 2 && overlap * 2 >= titleWords.count) else { continue }
                    sections.insert(i)
                    for j in (i + 1)..<blocks.count {
                        if let next = headings[j], next.depth <= h.depth { break }
                        sections.insert(j)
                    }
                }
                var ranked: [(Int, Int)] = []
                let needle = lower.trimmingCharacters(in: .whitespacesAndNewlines)
                let needleBytes = plainNeedle(needle)
                let stems = query.sorted() // A sum's last bit depends on the order, and it decides ties.
                let queryBlocks = stems.map(matching)
                let weights = queryBlocks.map { index.weight(matchingBlocks: $0.count) }
                let totalWeight = max(weights.reduce(0, +), .leastNonzeroMagnitude)
                for i in blocks.indices where !definitions[i] {
                    let citation = !citations[i].isDisjoint(with: ids)
                    let exact: Bool
                    if let needleBytes, plain[i] { exact = containsBytes(lowered[i], needleBytes) }
                    else { exact = lowered[i].contains(needle) }
                    // The words' share, 1...100, stays under the coarse classes. Rare words count
                    // more; a word found only in the headings above the block counts half, and
                    // only once the block itself matches a word. Measured on a real diary
                    // (owner's `_ME/secretary/eval`): more answers inside a small byte budget.
                    var own = 0.0, inPath = 0.0
                    for (k, found) in queryBlocks.enumerated() {
                        if found.contains(i) { own += weights[k] }
                        else if index.pathTerms[i].contains(where: { $0.hasPrefix(stems[k]) }) { inPath += weights[k] }
                    }
                    let words = own > 0 ? 1 + Int((99 * min(1, (own + inPath / 2) / totalWeight)).rounded()) : 0
                    let score = (citation ? 1200 : 0) + (sections.contains(i) ? 800 : 0) + (exact ? 1000 : 0) + words
                    if score > 0 { ranked.append((i, score)); matched[requestIndex].insert(i) }
                }
                ranked.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
                lanes.append(Lane(candidates: ranked.map(\.0)))
            }
        }
        var chosen = Set<Int>(), bytes = 0
        var positions = Array(repeating: 0, count: lanes.count)
        var progress = true
        while progress {
            progress = false
            for (laneIndex, lane) in lanes.enumerated() {
                guard positions[laneIndex] < lane.candidates.count else { continue }
                let index = lane.candidates[positions[laneIndex]]
                positions[laneIndex] += 1; progress = true
                var unit = Set([index])
                if let heading = headings[index] {
                    for next in (index + 1)..<blocks.count {
                        if definitions[next] { break }
                        if let child = headings[next] {
                            if child.depth <= heading.depth { break }
                            unit.insert(next)
                        } else { unit.insert(next); break }
                    }
                } else if let parent = (0..<index).reversed().first(where: { headings[$0] != nil }) {
                    unit.insert(parent)
                }
                let fresh = unit.filter { !existing.contains(blocks[$0].id) && !chosen.contains($0) }
                let cost = fresh.reduce(0) { $0 + blocks[$1].text.utf8.count }
                if bytes + cost <= limit { chosen.formUnion(fresh); bytes += cost }
            }
        }
        let reports = requests.enumerated().map { index, request -> ContextMatch in
            let all = matched[index].sorted()
            let supplied = all.filter { chosen.contains($0) || existing.contains(blocks[$0].id) }
            let omitted = all.filter { !chosen.contains($0) && !existing.contains(blocks[$0].id) }
            return ContextMatch(request: request, status: all.isEmpty ? "not_found" : (omitted.isEmpty ? "matched" : "partial"),
                matchedBlocks: all.map { blocks[$0].id }, suppliedBlocks: supplied.map { blocks[$0].id },
                omittedForBudget: omitted.map { blocks[$0].id }, referencedSources: contextIDs(request).sorted(),
                unmatchedTerms: terms(request).filter { $0.contains(where: \.isLetter) && matching(queryStem($0)).isEmpty }.sorted(),
                clauses: request.split(separator: ";").map { clause in
                    let query = String(clause).trimmingCharacters(in: .whitespacesAndNewlines)
                    let queryBytes = plainNeedle(query)
                    let exact = blocks.indices.filter { i in
                        guard !definitions[i] else { return false }
                        if let queryBytes, plain[i] { return containsBytes(lowered[i], queryBytes) }
                        return blocks[i].text.range(of: query, options: .caseInsensitive) != nil
                    }
                    return ContextClause(query: query, status: exact.isEmpty ? "no_exact_document_mention" : "exact_document_mention",
                        exactMatches: exact.map { blocks[$0].id },
                        suppliedExactMatches: exact.filter { chosen.contains($0) || existing.contains(blocks[$0].id) }.map { blocks[$0].id })
                })
        }
        return ContextSelection(blocks: chosen.sorted().map { blocks[$0] }, reports: reports)
    }

    /// `section` is given only when it changes from the previous block in this list and the block
    /// is not that heading itself; consecutive blocks of one section would otherwise repeat it.
    static func objects(_ blocks: [Block]) -> [[String: String]] {
        var previous: String?
        return blocks.map { block in
            defer { previous = block.section }
            let isOwnHeading = block.text.split(separator: "\n").contains { $0 == Substring(block.section) }
            guard block.section != previous, !isOwnHeading else { return ["id": block.id, "text": block.text] }
            return ["id": block.id, "section": block.section, "text": block.text]
        }
    }
    func prompt() throws -> String {
        var input = payload
        // Unadmitted sources are host bookkeeping (manifest/report); listing them invited decisions.
        for key in ["blocked_sources", "held_sources", "no_text_sources", "viewing_sources", "skipped_sources", "unfinished_sources", "session_journals_waiting"] { input.removeValue(forKey: key) }
        return String(decoding: try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// Packet sources whose sidecar, text or analysis no longer match their receipt, in packet order.
    func changedSources() -> [String] {
        zip(selected, receipts).compactMap { sourceID, receipt in
            let media = URL(fileURLWithPath: receipt.file)
            let fingerprint = NoteFingerprint.read(forRecordingURL: media)
            guard let current = RecallSidecar.load(forRecordingURL: media), SecretaryBookkeeping.digest(current.data) == receipt.sha256,
                  fingerprint.text == receipt.text, fingerprint.analysis == receipt.analysis else { return sourceID }
            return nil
        }
    }

    func apply(_ plan: Plan, prompt: String, marks: AgentMarkStore = AgentMarkStore(), validateOnly: Bool = false,
               validationBlocks: Set<String>? = nil) throws -> SecretaryResult {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        // What is written here is marked right after, so it is not written while marks cannot be read.
        if !validateOnly { _ = try marks.marks() }
        guard validateOnly || validationBlocks == nil else { throw Failure("Cached validation cannot authorize writes.") }
        guard receipts.allSatisfy(\.allAvailableTextSupplied) else {
            throw Failure("Packet has incomplete text coverage; nothing applied.")
        }
        let ids = plan.sourceDecisions.map(\.source)
        guard Set(ids) == Set(selected), ids.count == selected.count else { throw Failure("Packet decisions must cover exactly the supplied sources.") }
        let allowed = try (validationBlocks ?? Self.blockIDs(prompt: prompt)).union(hostAnchors)
        let edits = try materializedEdits(plan.edits, allowed: allowed)
        guard plan.questions.count <= 20,
              plan.questions.allSatisfy({ !$0.isEmpty && $0.count <= 2000 }), plan.summary.count <= 2000 else { throw Failure("Invalid packet edits/questions.") }
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        let doc = NSMutableString(string: String(decoding: documentData, as: UTF8.self))
        let definition = try NSRegularExpression(pattern: #"^\[[SUW][0-9]+\]:"#, options: .anchorsMatchLines)
        for edit in edits.sorted(by: { byID[$0.block]!.start > byID[$1.block]!.start }) {
            let block = byID[edit.block]!
            guard definition.firstMatch(in: block.text, range: NSRange(block.text.startIndex..., in: block.text)) == nil,
                  definition.firstMatch(in: edit.text, range: NSRange(edit.text.startIndex..., in: edit.text)) == nil,
                  !edit.text.contains("\u{0000}") else { throw Failure("Citation definitions cannot be edited by packet output.") }
            doc.replaceCharacters(in: NSRange(location: block.start, length: block.length), with: edit.text)
        }
        if let sourceID = changedSources().first {
            throw Failure("Packet source changed while model was working (\(sourceID)); nothing applied.")
        }
        let queueURL = task.workspace.root.appendingPathComponent("secretary/review_queue.md")
        let registryURL = task.workspace.document.deletingPathExtension().appendingPathExtension("sources.json")
        guard try Data(contentsOf: task.workspace.document) == documentData, try Data(contentsOf: registryURL) == registryData,
              try (ExistingFile.data(at: queueURL) ?? Data()) == queueData else { throw Failure("Packet workspace changed while model was working; nothing applied.") }
        // Validate statuses/duplicate targets before any workspace mutation.
        let rowByID = try SecretaryRegistry.parse(registryData).indexed(adding: newSources)
        let citation = try NSRegularExpression(pattern: #"\[(S[0-9]+)\]"#)
        for edit in edits {
            let text = edit.text as NSString
            for match in citation.matches(in: edit.text, range: NSRange(location: 0, length: text.length)) {
                guard rowByID[text.substring(with: match.range(at: 1))] != nil else { throw Failure("Packet edit invented an unknown S citation.") }
            }
        }
        var issues: [DecisionIssue] = []
        for (id, receipt) in zip(selected, receipts) {
            do {
                guard let row = rowByID[id] else { throw Failure("\(id): not in registry.") }
                _ = try SecretaryRegistryRevision.revised(row, decision: plan.sourceDecisions.first { $0.source == id }!, receipt: receipt, task: task, known: Set(rowByID.keys))
            } catch {
                issues.append(DecisionIssue(source: id, message: error.localizedDescription))
            }
        }
        if !issues.isEmpty { throw InvalidDecisions(issues: issues) }
        if validateOnly {
            return SecretaryResult(summary: plan.summary, reviewedSources: [], sourceDecisions: plan.sourceDecisions, changedFiles: [], questions: plan.questions)
        }
        let logURL = task.workspace.root.appendingPathComponent(Self.changeLogPath)
        let log = try ExistingFile.data(at: logURL) ?? Data()
        let directory = task.workspace.runDirectory(task.id)
        for receipt in receipts { try receipt.append(to: SecretaryReadReceipt.logURL(runID: task.id, store: marks)) }
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(SecretaryRegistryRevision.snapshotName).path) {
            try SecretaryRegistryRevision.snapshot(registryData, directory: directory)
        }
        try queueData.write(to: directory.appendingPathComponent(Self.queueBeforeName), options: .atomic)
        if !newSources.isEmpty {
            try Self.addingSources(newSources, data: registryData).write(to: registryURL, options: .atomic)
        }
        let queueBefore = String(decoding: queueData, as: UTF8.self)
        var queueAfter = queueBefore
        if !plan.questions.isEmpty {
            let queue = queueBefore
            var number = SecretaryReviewQueue.lastNumber(in: queue)
            let questions = plan.questions.map { question -> String in number += 1; return SecretaryReviewQueue.item(number: number, question: question) }.joined(separator: "\n")
            let marker = "## Открытые вопросы"
            let revised: String
            if let range = queue.range(of: marker) {
                let suffix = String(queue[range.upperBound...])
                let end = suffix.range(of: "\n## ")?.lowerBound ?? suffix.endIndex
                let body = String(suffix[..<end])
                let existing = body.trimmingCharacters(in: .whitespacesAndNewlines) == "Нет." ? "\n\n" : body
                revised = String(queue[..<range.upperBound]) + "\n\n" + questions + "\n" + existing + String(suffix[end...])
            }
            else { revised = queue + "\n\n" + marker + "\n\n" + questions + "\n" }
            queueAfter = revised
        }
        // Open matters: number the placeholders the edits brought, take out the markers of accepted
        // closings and journal them. A document without markers and a reply without closings pass unchanged.
        let before = String(decoding: documentData, as: UTF8.self)
        let items = SecretaryOpenItems.settle(document: doc as String, queue: queueAfter, closing: plan.closedItems ?? [],
                                              date: SecretaryOpenItems.day(task.createdAt), previous: before)
        if items.document != before {
            try Data(items.document.utf8).write(to: task.workspace.document, options: .atomic)
        }
        if items.queue != queueBefore { try Data(items.queue.utf8).write(to: queueURL, options: .atomic) }
        let line = "\n\(SecretaryClock.stamp(task.createdAt)) · \(task.id) · packet · \(selected.joined(separator: ", ")) · \(plan.summary.replacingOccurrences(of: "\n", with: " "))\n"
        try (log + Data(line.utf8)).write(to: logURL, options: .atomic)
        return SecretaryResult(summary: plan.summary, reviewedSources: [], sourceDecisions: plan.sourceDecisions,
            changedFiles: [task.workspace.doc, Self.changeLogPath] + (items.queue == queueBefore ? [] : ["secretary/review_queue.md"]), questions: plan.questions)
    }

    /// Ids of the document blocks in a model input (prompt JSON).
    static func blockIDs(prompt: String) throws -> Set<String> {
        guard let input = try JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: Any],
              let blocks = input["document_blocks"] as? [[String: Any]] else { throw Failure("Packet input has no document blocks.") }
        return Set(blocks.compactMap { $0["id"] as? String })
    }

    static func addingSources(_ added: [[String: Any]], data: Data) throws -> Data {
        let patch = try SecretaryJSONPatch(data), members = try patch.members(0..<data.count)
        let registry = try SecretaryRegistry.parse(data)
        guard let range = members.first(where: { $0.key == "sources" })?.value else { throw Failure("registry: no sources array") }
        let rows = registry.rows
        guard var counts = registry.root["counts"] as? [String: Int] else { throw Failure("registry: counts is not an object of numbers") }
        counts["pending", default: 0] += added.count
        let addition = try added.map { String(decoding: try SecretaryJSONPatch.encode($0, indent: 4), as: UTF8.self) }.joined(separator: ",\n")
        var edits: [(Range<Int>, Data)] = [(range.upperBound - 1..<range.upperBound - 1, Data(((rows.isEmpty ? "" : ",") + "\n" + addition + "\n").utf8))]
        for (key, value) in [("source_count", rows.count + added.count as Any), ("counts", counts as Any)] {
            guard let member = members.first(where: { $0.key == key }) else { throw Failure("registry: no \(key)") }
            edits.append((member.value, try SecretaryJSONPatch.encode(value)))
        }
        return try patch.applying(edits)
    }
}
