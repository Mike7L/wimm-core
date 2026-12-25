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
        /// Open matters that the reply closes.
        let closings: [Closing]
        /// Nothing to write.
        var isEmpty: Bool { sourceDecisions.isEmpty && edits.isEmpty && questions.isEmpty }
    }
    struct Closing: Decodable, Equatable { let number: Int, source: String }
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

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
    /// Format-2 triage previews of sources above the solo limit, by source id. Never in `selected`:
    /// their only outcome is "not a note" (noise), never an edit or a read.
    var previewReceipts: [String: SecretaryReadReceipt] = [:]

    var hostQueues: SecretaryHostQueues {
        SecretaryHostQueues(waitingForText: (payload["no_text_sources"] as? [Any])?.count ?? 0,
                            waitingForViewing: (payload["viewing_sources"] as? [Any])?.count ?? 0,
                            skipped: (payload["skipped_sources"] as? [Any])?.count ?? 0,
                            unfinished: (payload["unfinished_sources"] as? [Any])?.count ?? 0)
    }

    // Compiled once: a 700 KB document has ~8k blocks, and each call compiled its pattern again.
    private static let blockRegex = try! NSRegularExpression(pattern: #"(?s).+?(?:\n[ \t]*\n|\z)"#)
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

    struct ContextMatch {
        let request: String
        let status: String
        let omittedForBudget: [String]
        let unmatchedTerms: [String]
    }
    struct ContextSelection {
        let blocks: [Block]
        let reports: [ContextMatch]
    }

    /// Local document retrieval only. Round-robin across clauses prevents one large topic
    /// from consuming every byte; a heading and its first body block are admitted together.
    static func contextSelection(blocks: [Block], requests: [String], limit: Int) -> ContextSelection {
        contextSelection(index: BlockIndex(blocks), requests: requests, limit: limit)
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

    static func contextSelection(index: BlockIndex, requests: [String], limit: Int) -> ContextSelection {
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
                let fresh = unit.filter { !chosen.contains($0) }
                let cost = fresh.reduce(0) { $0 + blocks[$1].text.utf8.count }
                if bytes + cost <= limit { chosen.formUnion(fresh); bytes += cost }
            }
        }
        let reports = requests.enumerated().map { index, request -> ContextMatch in
            let all = matched[index].sorted()
            let omitted = all.filter { !chosen.contains($0) }
            return ContextMatch(request: request, status: all.isEmpty ? "not_found" : (omitted.isEmpty ? "matched" : "partial"),
                omittedForBudget: omitted.map { blocks[$0].id },
                unmatchedTerms: terms(request).filter { $0.contains(where: \.isLetter) && matching(queryStem($0)).isEmpty }.sorted())
        }
        return ContextSelection(blocks: chosen.sorted().map { blocks[$0] }, reports: reports)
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
}
