import Foundation
import WimmDomain

/// The notification extension reads one immutable mapping. Neither the file list
/// nor the two text buffers are copied, even for a very large library.
public enum VoiceNoteSearch {
    public struct Request: Decodable, Sendable {
        public var query: String
        public var since: String?
        public var until: String?
        public var limit: Int?
        public init(query: String, since: String? = nil, until: String? = nil, limit: Int? = nil) {
            self.query = query
            self.since = since
            self.until = until
            self.limit = limit
        }
    }

    public struct RecentRequest: Decodable, Sendable {
        public var days: Int?
        public var since: String?
        public var until: String?
        public var limit: Int?
        public init(days: Int? = nil, since: String? = nil, until: String? = nil, limit: Int? = nil) {
            self.days = days
            self.since = since
            self.until = until
            self.limit = limit
        }
    }

    public struct NoteRequest: Decodable, Sendable {
        public var id: String
        public init(id: String) { self.id = id }
    }

    public struct Fragment: Encodable, Sendable, Equatable {
        public let id: String
        public let date: Date
        public let text: String
    }

    public struct NoteDetail: Encodable, Sendable, Equatable {
        public let id: String
        public let date: Date
        public let text: String
        public let truncated: Bool
    }

    private struct MappedRow {
        let row: RecallLibrary.Layout
        let id: UnsafeRawBufferPointer
        let path: UnsafeRawBufferPointer
        let title: UnsafeRawBufferPointer
        let summary: UnsafeRawBufferPointer
        let body: UnsafeRawBufferPointer
        let foldedTitle: UnsafeBufferPointer<UInt8>
        let foldedSummary: UnsafeBufferPointer<UInt8>
        let foldedBody: UnsafeBufferPointer<UInt8>
    }

    public static var directory: URL {
        StoragePaths.baseDirectory().appendingPathComponent("Cache/VoiceSearch")
    }

    public static func search(_ request: Request) throws -> [Fragment] {
        try search(request, in: directory, isPrivate: { PrivateMode.isEnabled })
    }

    public static func recent(_ request: RecentRequest) throws -> [Fragment] {
        try recent(request, in: directory, isPrivate: { PrivateMode.isEnabled })
    }

    public static func note(_ request: NoteRequest) throws -> NoteDetail? {
        if PrivateMode.isEnabled { throw PrivateModeError.cloudRequestRefused("voice search") }
        // A note saved through the relay is not in the snapshot until the app is opened.
        if let saved = VoiceNoteCreate.note(id: request.id) { return saved }
        return try note(request, in: directory, isPrivate: { PrivateMode.isEnabled })
    }

    static func search(_ request: Request, in directory: URL, isPrivate: () -> Bool) throws -> [Fragment] {
        let invalid = RecallCacheReader.Invalid()
        guard request.query.utf8.count <= 512 else { throw invalid }
        let terms = NoteRecall.terms(of: request.query).sorted { $0.count > $1.count }
        guard terms.count <= 12, (terms.first?.count ?? 0) >= 2 else { throw invalid }
        let needles = terms.map { Array($0.utf8) }
        let limit = min(8, max(1, request.limit ?? 5))
        let parser = MCPRecallServer { RecallLibrary([]) }
        let since = try parser.date(request.since, name: "since")
        let until = try parser.date(request.until, name: "until")

        var best: [(score: Int, hit: Fragment)] = []
        try scanMappedCache(in: directory, isPrivate: isPrivate) { item in
            guard NoteRecall.inRange(item.row.date, since: since, until: until),
                  let stamps = item.row.fingerprintSnapshot?.inputs else { return true }
            var score = 0
            for term in needles {
                let bodyHits = NoteRecall.occurrences(of: term, in: item.foldedBody, item.foldedBody.indices, cap: 10)
                let titleHits = NoteRecall.occurrences(of: term, in: item.foldedTitle, item.foldedTitle.indices, cap: 5)
                let summaryHits = NoteRecall.occurrences(of: term, in: item.foldedSummary, item.foldedSummary.indices, cap: 5)
                let n = bodyHits + titleHits + summaryHits
                if n == 0 { score = 0; break }
                score += n
            }
            guard score > 0 else { return true }
            if best.count == limit, let last = best.last,
               score < last.score || (score == last.score && item.row.date < last.hit.date) { return true }
            let url = URL(fileURLWithPath: String(decoding: item.path, as: UTF8.self))
            guard NoteFingerprintSnapshot.stamps(for: url) == stamps,
                  let excerpt = excerpt(item, needles: needles, terms: terms) else { return true }
            let hit = Fragment(id: String(decoding: item.id, as: UTF8.self), date: item.row.date, text: excerpt)
            best.append((score, hit))
            best.sort { $0.score == $1.score ? $0.hit.date > $1.hit.date : $0.score > $1.score }
            if best.count > limit { best.removeLast() }
            return true
        }
        return best.map(\.hit)
    }

    static func recent(_ request: RecentRequest, in directory: URL, isPrivate: () -> Bool, now: () -> Date = Date.init) throws -> [Fragment] {
        let limit = min(15, max(1, request.limit ?? 8))
        let parser = MCPRecallServer { RecallLibrary([]) }
        var since = try parser.date(request.since, name: "since")
        let until = try parser.date(request.until, name: "until")
        if since == nil, let days = request.days {
            let clampedDays = max(1, min(365, days))
            since = now().addingTimeInterval(-Double(clampedDays) * 86_400)
        }

        var best: [Fragment] = []
        try scanMappedCache(in: directory, isPrivate: isPrivate) { item in
            guard item.row.text > 0,
                  NoteRecall.inRange(item.row.date, since: since, until: until),
                  let stamps = item.row.fingerprintSnapshot?.inputs else { return true }
            if best.count == limit, let last = best.last, item.row.date <= last.date { return true }
            let url = URL(fileURLWithPath: String(decoding: item.path, as: UTF8.self))
            guard NoteFingerprintSnapshot.stamps(for: url) == stamps else { return true }
            let preview = recentPreview(item.body)
            guard !preview.isEmpty else { return true }
            let hit = Fragment(id: String(decoding: item.id, as: UTF8.self), date: item.row.date, text: preview)
            best.append(hit)
            best.sort { $0.date > $1.date }
            if best.count > limit { best.removeLast() }
            return true
        }
        return best
    }

    static func note(_ request: NoteRequest, in directory: URL, isPrivate: () -> Bool) throws -> NoteDetail? {
        let target = request.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, target.utf8.count <= 128 else { throw RecallCacheReader.Invalid() }

        var exactMatch: NoteDetail?
        var prefixMatch: NoteDetail?
        var prefixCount = 0

        try scanMappedCache(in: directory, isPrivate: isPrivate) { item in
            let noteID = String(decoding: item.id, as: UTF8.self)
            let foldedID = noteID.lowercased()
            let isExact = foldedID == target
            let isPrefix = !isExact && foldedID.hasPrefix(target)
            guard isExact || isPrefix else { return true }
            guard let stamps = item.row.fingerprintSnapshot?.inputs else { return true }
            let url = URL(fileURLWithPath: String(decoding: item.path, as: UTF8.self))
            guard NoteFingerprintSnapshot.stamps(for: url) == stamps else { return true }

            let (text, truncated) = utf8Prefix(item.body, maxBytes: 12_000)
            let detail = NoteDetail(id: noteID, date: item.row.date, text: text, truncated: truncated)
            if isExact {
                exactMatch = detail
                return false
            }
            prefixCount += 1
            if prefixCount == 1 {
                prefixMatch = detail
            } else {
                prefixMatch = nil
            }
            return true
        }
        return exactMatch ?? (prefixCount == 1 ? prefixMatch : nil)
    }

    private static func scanMappedCache(
        in directory: URL,
        isPrivate: () -> Bool,
        visit: (MappedRow) throws -> Bool
    ) throws {
        func check() throws {
            try Task.checkCancellation()
            if isPrivate() { throw PrivateModeError.cloudRequestRefused("voice search") }
        }
        try check()
        let invalid = RecallCacheReader.Invalid()
        let file = directory.appendingPathComponent(LibraryRecallSource.cacheFileName)
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        guard let newline = data.prefix(4096).firstIndex(of: 10) else { throw invalid }
        let header = try JSONDecoder().decode(LibraryRecallSource.CacheHeader.self, from: data.prefix(newline))
        guard header.base == StoragePaths.baseDirectory().path, header.fingerprints,
              header.version == LibraryRecallSource.cacheVersion,
              header.builder == LibraryRecallSource.cacheBuilderVersion else { throw invalid }

        try data.withUnsafeBytes { bytes in
            var input = RecallCacheReader(bytes, offset: newline + 1)
            // Skip KnownFiles without allocating its path table or stamps.
            _ = try input.raw(input.count())
            let files = try input.count(elementSize: 25)
            for _ in 0..<files {
                _ = try input.raw(16)
                for _ in 0..<2 where try input.bool() { _ = try input.raw(8) }
                if try input.bool() { _ = try input.raw(input.count(elementSize: 48) * 48) }
                _ = try input.int()
            }
            let count = try input.count(), raw = try input.count(), folded = try input.count()
            guard count <= files, raw <= input.remaining, folded <= input.remaining - raw else { throw invalid }
            let split = bytes.count - folded
            var original = RecallCacheReader(bytes, offset: split - raw)
            var lower = RecallCacheReader(bytes, offset: split)
            var completed = true
            for index in 0..<count {
                if index.isMultiple(of: 128) { try check() }
                let row = try RecallLibrary.Layout.read(&input)
                guard row.isValid, row.id <= 128, row.path <= 4096 else { throw invalid }
                let id = try original.raw(row.id), path = try original.raw(row.path)
                let title = try original.raw(row.title ?? 0)
                let summary = try original.raw(row.summary ?? 0)
                let body = try original.raw(row.text)
                _ = try lower.raw(row.foldedID)
                let foldedTitle = try lower.raw(row.foldedTitle).bindMemory(to: UInt8.self)
                let foldedSummary = try lower.raw(row.foldedSummary).bindMemory(to: UInt8.self)
                let foldedBody = try lower.raw(row.foldedBody).bindMemory(to: UInt8.self)
                let keepGoing = try visit(MappedRow(
                    row: row, id: id, path: path, title: title, summary: summary, body: body,
                    foldedTitle: foldedTitle, foldedSummary: foldedSummary, foldedBody: foldedBody
                ))
                if !keepGoing {
                    completed = false
                    break
                }
            }
            if completed {
                guard input.offset == split - raw, original.offset == split, lower.remaining == 0 else { throw invalid }
            }
        }
        try check()
    }

    /// Lowercasing can change UTF-8 length. Verify the match in the original
    /// window and fall back cleanly when needed; handle title/summary-only matches too.
    private static func excerpt(_ item: MappedRow, needles: [[UInt8]], terms: [String]) -> String? {
        if let base = item.foldedBody.baseAddress {
            for (term, word) in zip(needles, terms) {
                guard let match = term.withUnsafeBufferPointer({
                    memmem(base, item.foldedBody.count, $0.baseAddress!, $0.count)
                }) else { continue }
                let offset = UnsafeRawPointer(match) - UnsafeRawPointer(base)
                let start = max(0, offset - 256), end = min(item.body.count, offset + 512)
                if start < end {
                    let window = String(decoding: item.body[start..<end], as: UTF8.self)
                    if window.lowercased().contains(word) {
                        let text = NoteRecall.snippet(window, terms: [word])
                        return capUTF8(text, maxBytes: 1024)
                    }
                }
                if item.body.count <= 200_000 {
                    let full = String(decoding: item.body, as: UTF8.self)
                    if full.lowercased().contains(word) {
                        let text = NoteRecall.snippet(full, terms: [word])
                        return capUTF8(text, maxBytes: 1024)
                    }
                }
            }
        }

        // Fallback when the match occurred in title or summary only.
        var parts: [String] = []
        if item.title.count > 0 {
            parts.append(String(decoding: item.title, as: UTF8.self))
        }
        if item.summary.count > 0 {
            parts.append(String(decoding: item.summary, as: UTF8.self))
        }
        if item.body.count > 0 {
            let (opening, truncated) = utf8Prefix(item.body, maxBytes: 600)
            let flat = opening.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !flat.isEmpty {
                parts.append(truncated ? flat + "…" : flat)
            }
        }
        let combined = parts.joined(separator: " · ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { return nil }
        return capUTF8(combined, maxBytes: 600)
    }

    private static func recentPreview(_ raw: UnsafeRawBufferPointer) -> String {
        let (prefix, truncatedByBytes) = utf8Prefix(raw, maxBytes: 1200)
        let flat = prefix.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return "" }
        if flat.count > 300 {
            return String(flat.prefix(300)) + "…"
        }
        return truncatedByBytes ? flat + "…" : flat
    }

    private static func utf8Prefix(_ raw: UnsafeRawBufferPointer, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard raw.count > maxBytes else {
            return (String(decoding: raw, as: UTF8.self), false)
        }
        var end = maxBytes
        // If the first excluded byte is a UTF-8 continuation byte, back up to the
        // start of that split character so we never emit a trailing U+FFFD.
        while end > 0 && (raw[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return (String(decoding: raw[..<end], as: UTF8.self), true)
    }

    private static func capUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var result = ""
        var bytes = 0
        for ch in text {
            let cost = ch.utf8.count
            if bytes + cost + 3 > maxBytes {
                result.append("…")
                return result
            }
            result.append(ch)
            bytes += cost
        }
        return result
    }
}
