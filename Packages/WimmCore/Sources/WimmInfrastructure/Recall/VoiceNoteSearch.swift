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
        public init(query: String) { self.query = query }
    }

    public struct Fragment: Encodable, Sendable, Equatable {
        public let id: String
        public let date: Date
        public let text: String
    }

    public static var directory: URL {
        StoragePaths.baseDirectory().appendingPathComponent("Cache/VoiceSearch")
    }

    public static func search(_ request: Request) throws -> [Fragment] {
        try search(request, in: directory, isPrivate: { PrivateMode.isEnabled })
    }

    static func search(_ request: Request, in directory: URL, isPrivate: () -> Bool) throws -> [Fragment] {
        func check() throws {
            try Task.checkCancellation()
            if isPrivate() { throw PrivateModeError.cloudRequestRefused("voice search") }
        }
        try check()
        let invalid = RecallCacheReader.Invalid()
        guard request.query.utf8.count <= 512 else { throw invalid }
        let terms = NoteRecall.terms(of: request.query).sorted { $0.count > $1.count }
        guard terms.count <= 12, (terms.first?.count ?? 0) >= 2 else { throw invalid }
        let needles = terms.map { Array($0.utf8) }
        let limit = min(2, max(1, request.limit ?? 2))
        let parser = MCPRecallServer { RecallLibrary([]) }
        let since = try parser.date(request.since, name: "since")
        let until = try parser.date(request.until, name: "until")
        let file = directory.appendingPathComponent(LibraryRecallSource.cacheFileName)
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        guard let newline = data.prefix(4096).firstIndex(of: 10) else { throw invalid }
        let header = try JSONDecoder().decode(LibraryRecallSource.CacheHeader.self, from: data.prefix(newline))
        guard header.base == StoragePaths.baseDirectory().path, header.fingerprints,
              header.version == LibraryRecallSource.cacheVersion,
              header.builder == LibraryRecallSource.cacheBuilderVersion else { throw invalid }

        let results = try data.withUnsafeBytes { bytes -> [Fragment] in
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
            var best: [(score: Int, hit: Fragment)] = []
            for index in 0..<count {
                if index.isMultiple(of: 128) { try check() }
                let row = try RecallLibrary.Layout.read(&input)
                guard row.isValid, row.id <= 128, row.path <= 4096 else { throw invalid }
                let id = try original.raw(row.id), path = try original.raw(row.path)
                _ = try original.raw(row.title ?? 0)
                _ = try original.raw(row.summary ?? 0)
                let body = try original.raw(row.text)
                _ = try lower.raw(row.foldedID)
                _ = try lower.raw(row.foldedTitle)
                _ = try lower.raw(row.foldedSummary)
                let text = try lower.raw(row.foldedBody).bindMemory(to: UInt8.self)
                guard NoteRecall.inRange(row.date, since: since, until: until),
                      let stamps = row.fingerprintSnapshot?.inputs else { continue }
                var score = 0
                for term in needles {
                    let n = NoteRecall.occurrences(of: term, in: text, text.indices, cap: 10)
                    if n == 0 { score = 0; break }
                    score += n
                }
                guard score > 0 else { continue }
                if best.count == limit, let last = best.last,
                   score < last.score || (score == last.score && row.date < last.hit.date) { continue }
                let url = URL(fileURLWithPath: String(decoding: path, as: UTF8.self))
                guard NoteFingerprintSnapshot.stamps(for: url) == stamps,
                      let excerpt = excerpt(body, folded: text, term: needles[0], word: terms[0]) else { continue }
                let hit = Fragment(id: String(decoding: id, as: UTF8.self), date: row.date, text: excerpt)
                best.append((score, hit))
                best.sort { $0.score == $1.score ? $0.hit.date > $1.hit.date : $0.score > $1.score }
                if best.count > limit { best.removeLast() }
            }
            guard input.offset == split - raw, original.offset == split, lower.remaining == 0 else { throw invalid }
            return best.map(\.hit)
        }
        try check()
        return results
    }

    /// Lowercasing can change UTF-8 length. Verify the match in the original
    /// window and never substitute an unrelated opening for a miss.
    private static func excerpt(_ raw: UnsafeRawBufferPointer, folded: UnsafeBufferPointer<UInt8>,
                                term: [UInt8], word: String) -> String? {
        guard let base = folded.baseAddress,
              let match = term.withUnsafeBufferPointer({ memmem(base, folded.count, $0.baseAddress!, $0.count) })
        else { return nil }
        let offset = UnsafeRawPointer(match) - UnsafeRawPointer(base)
        let start = max(0, offset - 256), end = min(raw.count, offset + 512)
        guard start < end else { return nil }
        let window = String(decoding: raw[start..<end], as: UTF8.self)
        guard window.lowercased().contains(word) else { return nil }
        let text = NoteRecall.snippet(window, terms: [word])
        return text.utf8.count <= 1024 ? text : nil
    }
}
