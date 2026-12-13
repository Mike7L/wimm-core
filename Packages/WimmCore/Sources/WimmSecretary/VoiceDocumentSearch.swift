import Foundation
import WimmDomain
import WimmInfrastructure

/// Read-only personal document access for the iOS Notification Service Extension.
/// Shares one parsed snapshot across concurrent pushes in the 24 MB extension
/// budget and enforces a hard 23 KB reply ceiling.
public enum VoiceDocumentSearch {
    public struct OutlineRequest: Decodable, Sendable {
        public var maxDepth: Int?
        public var offset: Int?

        enum CodingKeys: String, CodingKey {
            case maxDepth = "max_depth"
            case offset
        }

        public init(maxDepth: Int? = nil, offset: Int? = nil) {
            self.maxDepth = maxDepth
            self.offset = offset
        }
    }

    public struct SectionRequest: Decodable, Sendable {
        public var sections: [String]
        public var offset: Int?
        public var limitBytes: Int?

        enum CodingKeys: String, CodingKey {
            case sections
            case offset
            case limitBytes = "limit_bytes"
        }

        public init(sections: [String], offset: Int? = nil, limitBytes: Int? = nil) {
            self.sections = sections
            self.offset = offset
            self.limitBytes = limitBytes
        }
    }

    public struct FindRequest: Decodable, Sendable {
        public var queries: [String]
        public var limitBytes: Int?

        enum CodingKeys: String, CodingKey {
            case queries
            case limitBytes = "limit_bytes"
        }

        public init(queries: [String], limitBytes: Int? = nil) {
            self.queries = queries
            self.limitBytes = limitBytes
        }
    }

    public struct OpenItemsRequest: Decodable, Sendable {
        public var offset: Int?
        public var limitBytes: Int?

        enum CodingKeys: String, CodingKey {
            case offset
            case limitBytes = "limit_bytes"
        }

        public init(offset: Int? = nil, limitBytes: Int? = nil) {
            self.offset = offset
            self.limitBytes = limitBytes
        }
    }

    public struct Outcome: Sendable, Equatable {
        public let text: String
        public let count: Int
        public let available: Bool

        public init(text: String, count: Int, available: Bool) {
            self.text = text
            self.count = count
            self.available = available
        }
    }

    private struct Loaded: Sendable {
        let version: String
        let snapshot: SecretaryDocumentReader.Snapshot
    }

    private final class SnapshotCache: @unchecked Sendable {
        static let shared = SnapshotCache()
        private let lock = NSLock()
        private var cached: (sha256: String, snapshot: SecretaryDocumentReader.Snapshot)?

        func clear() {
            lock.withLock { cached = nil }
        }

        func snapshot(for info: PersonalDocumentSnapshotInfo, text: @autoclosure () -> String) -> SecretaryDocumentReader.Snapshot {
            lock.withLock {
                if let cached, cached.sha256 == info.sha256 {
                    return cached.snapshot
                }
                let built = SecretaryDocumentReader.Snapshot(document: text())
                cached = (info.sha256, built)
                return built
            }
        }
    }

    private struct OutlinePayload: Encodable {
        let version: String
        let headings: [SecretaryDocumentReader.Heading]
        let total: Int
        let nextOffset: Int?
    }

    private struct SectionPayload: Encodable {
        let version: String
        let sections: [SecretaryDocumentReader.MultiSectionRead.Entry]
        let notRead: [String]
    }

    private struct FindPayload: Encodable {
        let version: String
        let blocks: [SecretaryDocumentReader.Block]
        let reports: [SecretaryDocumentReader.MultiFindRead.Report]
    }

    private struct OpenItemEntry: Encodable {
        let number: Int
        let id: String
        let path: String?
        let text: String
    }

    private struct OpenItemsPayload: Encodable {
        let version: String
        let items: [OpenItemEntry]
        let total: Int
        let nextOffset: Int?
    }

    private static let maxEncodedBytes = 23_000
    private static let missingMessage =
        "Личный документ на iPhone ещё не синхронизирован. Откройте Wimm на iPhone и дождитесь синхронизации."

    public static func outline(_ request: OutlineRequest) throws -> Outcome {
        try outline(request, cache: PersonalDocumentSnapshotCache(), isPrivate: { PrivateMode.isEnabled })
    }

    public static func section(_ request: SectionRequest) throws -> Outcome {
        try section(request, cache: PersonalDocumentSnapshotCache(), isPrivate: { PrivateMode.isEnabled })
    }

    public static func find(_ request: FindRequest) throws -> Outcome {
        try find(request, cache: PersonalDocumentSnapshotCache(), isPrivate: { PrivateMode.isEnabled })
    }

    public static func openItems(_ request: OpenItemsRequest) throws -> Outcome {
        try openItems(request, cache: PersonalDocumentSnapshotCache(), isPrivate: { PrivateMode.isEnabled })
    }

    static func outline(
        _ request: OutlineRequest,
        cache: PersonalDocumentSnapshotCache,
        isPrivate: () -> Bool
    ) throws -> Outcome {
        guard let loaded = try load(cache: cache, isPrivate: isPrivate) else {
            return Outcome(text: missingMessage, count: 0, available: false)
        }
        let maxDepth = min(6, max(1, request.maxDepth ?? 3))
        let headings = loaded.snapshot.outline().filter { $0.depth <= maxDepth }
        let offset = min(max(0, request.offset ?? 0), headings.count)

        var page: [SecretaryDocumentReader.Heading] = []
        var usedBytes = 120
        for heading in headings.dropFirst(offset) {
            let cost = try encode(heading).count + 1
            if !page.isEmpty && usedBytes + cost > 18_000 { break }
            page.append(heading)
            usedBytes += cost
        }
        while page.count > 1 {
            let next = offset + page.count < headings.count ? offset + page.count : nil
            let candidate = OutlinePayload(version: loaded.version, headings: page, total: headings.count, nextOffset: next)
            if try encode(candidate).count <= maxEncodedBytes {
                return Outcome(text: try encodeString(candidate), count: page.count, available: true)
            }
            page.removeLast()
        }
        let next = offset + page.count < headings.count ? offset + page.count : nil
        let payload = OutlinePayload(version: loaded.version, headings: page, total: headings.count, nextOffset: next)
        return Outcome(text: try encodeString(payload), count: page.count, available: true)
    }

    static func section(
        _ request: SectionRequest,
        cache: PersonalDocumentSnapshotCache,
        isPrivate: () -> Bool
    ) throws -> Outcome {
        let queries = request.sections.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard (1...5).contains(queries.count), queries.allSatisfy({ $0.utf8.count <= 200 }) else {
            throw NSError(domain: "VoiceDocumentSearch", code: 1)
        }
        let offset = max(0, request.offset ?? 0)
        guard offset == 0 || queries.count == 1 else {
            throw NSError(domain: "VoiceDocumentSearch", code: 2)
        }
        guard let loaded = try load(cache: cache, isPrivate: isPrivate) else {
            return Outcome(text: missingMessage, count: 0, available: false)
        }

        var budget = min(16_000, max(1_000, request.limitBytes ?? 14_000))
        while true {
            let multi = loaded.snapshot.sections(queries: queries, offset: offset, byteLimit: budget)
            let payload = SectionPayload(version: loaded.version, sections: multi.sections, notRead: multi.notRead)
            let data = try encode(payload)
            if data.count <= maxEncodedBytes {
                let count = multi.sections.reduce(0) { $0 + $1.read.blocks.count }
                return Outcome(text: String(decoding: data, as: UTF8.self), count: count, available: true)
            }
            if budget <= 2_000 {
                let fitted = fitSectionPayload(version: loaded.version, multi: multi)
                let count = fitted.sections.reduce(0) { $0 + $1.read.blocks.count }
                return Outcome(text: try encodeString(fitted), count: count, available: true)
            }
            budget = max(2_000, budget / 2)
        }
    }

    static func find(
        _ request: FindRequest,
        cache: PersonalDocumentSnapshotCache,
        isPrivate: () -> Bool
    ) throws -> Outcome {
        let queries = request.queries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard (1...5).contains(queries.count), queries.allSatisfy({ $0.utf8.count <= 200 }) else {
            throw NSError(domain: "VoiceDocumentSearch", code: 3)
        }
        guard let loaded = try load(cache: cache, isPrivate: isPrivate) else {
            return Outcome(text: missingMessage, count: 0, available: false)
        }

        var budget = min(16_000, max(1_000, request.limitBytes ?? 14_000))
        while true {
            let multi = loaded.snapshot.find(queries: queries, byteLimit: budget)
            let payload = FindPayload(version: loaded.version, blocks: multi.blocks, reports: multi.reports)
            let data = try encode(payload)
            if data.count <= maxEncodedBytes {
                return Outcome(text: String(decoding: data, as: UTF8.self), count: multi.blocks.count, available: true)
            }
            if budget <= 2_000 {
                let fitted = fitFindPayload(version: loaded.version, multi: multi)
                return Outcome(text: try encodeString(fitted), count: fitted.blocks.count, available: true)
            }
            budget = max(2_000, budget / 2)
        }
    }

    static func openItems(
        _ request: OpenItemsRequest,
        cache: PersonalDocumentSnapshotCache,
        isPrivate: () -> Bool
    ) throws -> Outcome {
        guard let loaded = try load(cache: cache, isPrivate: isPrivate) else {
            return Outcome(text: missingMessage, count: 0, available: false)
        }
        let all = loaded.snapshot.openItems()
        let offset = min(max(0, request.offset ?? 0), all.count)
        let limit = min(18_000, max(1_000, request.limitBytes ?? 14_000))

        var page: [OpenItemEntry] = []
        var usedBytes = 160
        for item in all.dropFirst(offset) {
            let entry = OpenItemEntry(
                number: item.number,
                id: item.id,
                path: item.path.isEmpty ? nil : item.path,
                text: capUTF8(item.text, maxBytes: 12_000)
            )
            let cost = try encode(entry).count + 1
            if !page.isEmpty && usedBytes + cost > limit { break }
            page.append(entry)
            usedBytes += cost
        }
        while page.count > 1 {
            let next = offset + page.count < all.count ? offset + page.count : nil
            let candidate = OpenItemsPayload(version: loaded.version, items: page, total: all.count, nextOffset: next)
            if try encode(candidate).count <= maxEncodedBytes {
                return Outcome(text: try encodeString(candidate), count: page.count, available: true)
            }
            page.removeLast()
        }
        let next = offset + page.count < all.count ? offset + page.count : nil
        let payload = OpenItemsPayload(version: loaded.version, items: page, total: all.count, nextOffset: next)
        return Outcome(text: try encodeString(payload), count: page.count, available: true)
    }

    private static func load(cache: PersonalDocumentSnapshotCache, isPrivate: () -> Bool) throws -> Loaded? {
        try Task.checkCancellation()
        if isPrivate() {
            SnapshotCache.shared.clear()
            throw PrivateModeError.cloudRequestRefused("voice document search")
        }
        guard let copy = cache.load() else { return nil }
        let snapshot = SnapshotCache.shared.snapshot(for: copy.info, text: copy.text)
        try Task.checkCancellation()
        if isPrivate() {
            SnapshotCache.shared.clear()
            throw PrivateModeError.cloudRequestRefused("voice document search")
        }
        return Loaded(version: String(copy.info.sha256.prefix(12)), snapshot: snapshot)
    }

    private static func fitSectionPayload(
        version: String,
        multi: SecretaryDocumentReader.MultiSectionRead
    ) -> SectionPayload {
        var sections = multi.sections
        while !sections.isEmpty {
            let candidate = SectionPayload(version: version, sections: sections, notRead: multi.notRead)
            if let data = try? encode(candidate), data.count <= maxEncodedBytes {
                return candidate
            }
            if sections.count > 1 {
                sections.removeLast()
                continue
            }
            let first = sections[0]
            var blocks = first.read.blocks
            if blocks.count > 1 {
                blocks.removeLast()
            } else if blocks.count == 1 {
                blocks[0] = SecretaryDocumentReader.Block(
                    id: blocks[0].id,
                    section: blocks[0].section,
                    text: capUTF8(blocks[0].text, maxBytes: 12_000),
                    path: blocks[0].path
                )
                let read = SecretaryDocumentReader.SectionRead(
                    status: "partial",
                    heading: first.read.heading,
                    blocks: blocks,
                    totalBlocks: first.read.totalBlocks,
                    nextOffset: first.read.nextOffset,
                    matches: first.read.matches
                )
                return SectionPayload(version: version, sections: [.init(query: first.query, read: read)], notRead: multi.notRead)
            } else {
                break
            }
            let read = SecretaryDocumentReader.SectionRead(
                status: "partial",
                heading: first.read.heading,
                blocks: blocks,
                totalBlocks: first.read.totalBlocks,
                nextOffset: first.read.nextOffset,
                matches: first.read.matches
            )
            sections[0] = .init(query: first.query, read: read)
        }
        return SectionPayload(version: version, sections: sections, notRead: multi.notRead)
    }

    private static func fitFindPayload(
        version: String,
        multi: SecretaryDocumentReader.MultiFindRead
    ) -> FindPayload {
        var blocks = multi.blocks
        while blocks.count > 1 {
            let candidate = FindPayload(version: version, blocks: blocks, reports: multi.reports)
            if let data = try? encode(candidate), data.count <= maxEncodedBytes {
                return candidate
            }
            blocks.removeLast()
        }
        if blocks.count == 1 {
            let candidate = FindPayload(version: version, blocks: blocks, reports: multi.reports)
            if (try? encode(candidate).count) ?? Int.max > maxEncodedBytes {
                blocks[0] = SecretaryDocumentReader.Block(
                    id: blocks[0].id,
                    section: blocks[0].section,
                    text: capUTF8(blocks[0].text, maxBytes: 12_000),
                    path: blocks[0].path
                )
            }
        }
        return FindPayload(version: version, blocks: blocks, reports: multi.reports)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func encodeString<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encode(value), as: UTF8.self)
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
