import Foundation
import WimmDomain
import WimmInfrastructure

/// One exchange's immutable document and lazily read note evidence. No secretary
/// run, marks, receipts or sidecar writes. IDs cannot drift if the document reloads.
///
/// Tools follow the just-in-time pattern: the model gets small listings and
/// search hits with IDs, then reads the few items it needs in full. Every
/// result is data for the model, never an instruction, and every error says
/// what to do next instead of ending the exchange.
public actor VikContextTools {
    public typealias Files = @Sendable () async -> [URL]
    public typealias Load = @Sendable ([URL]) async -> RecallLibrary
    /// The whole library for search; nil when it cannot be loaded here.
    public typealias Library = @Sendable () async -> RecallLibrary?
    public typealias Replies = @Sendable (Date) async -> [VikReplyLog.Entry]
    private let document: String
    private let source: URL
    private let asOf: Date
    private let calendar: Calendar
    private let isAllowed: @Sendable () async -> Bool
    private let files: Files
    private let load: Load
    /// The exchange owns one snapshot for all note tools.
    public struct Listing: Codable, Sendable {
        public let id: String
        public let date: Date
        public let kind: String
        public let speech: String?
        public let preview: String
    }
    public struct SearchPage: Decodable, Sendable {
        public let items: [Listing]
        public let total: Int
    }
    public typealias Search = @Sendable (String, Date?, Date, Int, Int) async throws -> SearchPage
    public struct SessionNote: Decodable, Sendable {
        let id: String
        let date: Date
        let text: String
    }
    public struct SessionPage: Decodable, Sendable {
        let items: [SessionNote]
        let total: Int
    }
    public struct Reader: Sendable {
        public typealias Read = @Sendable (String?, Date) async throws -> RecallNote?
        public typealias Session = @Sendable (Date, Date, Int) async throws -> SessionPage
        public let search: Search
        public let read: Read
        public let session: Session

        public init(search: @escaping Search, read: @escaping Read, session: @escaping Session) {
            self.search = search
            self.read = read
            self.session = session
        }

        /// For a build without the Rust core: every note read says so.
        public static let unavailable = Reader(
            search: { _, _, _, _, _ in throw NoteReadError(code: "core_missing") },
            read: { _, _ in throw NoteReadError(code: "core_missing") },
            session: { _, _, _ in throw NoteReadError(code: "core_missing") })
    }
    private let reader: Reader?
    private let library: Library
    private let replies: Replies
    private let reviewQueue: @Sendable () -> String?
    private var available: RecallLibrary?
    private var whole: RecallLibrary?
    private var snapshot: SecretaryDocumentReader.Snapshot?
    private var readTexts: [String: String] = [:]
    private var evidence: [String] = []

    public init(document: String, source: URL, asOf: Date = Date(), calendar: Calendar = .current,
         isAllowed: @escaping @Sendable () async -> Bool,
         files: @escaping Files = { await FileRepository().recordings() },
         load: @escaping Load = { await LibraryRecallSource.loadFiles($0) },
         library: @escaping Library = { nil },
         reader: Reader? = nil,
         replies: @escaping Replies = { VikReplyLog.recent(before: $0, limit: 3 * VikReplyLog.memoryLimit) },
         reviewQueue: @escaping @Sendable () -> String? = { nil }) {
        self.document = document; self.source = source; self.asOf = asOf; self.calendar = calendar
        self.isAllowed = isAllowed; self.files = files; self.load = load
        self.reader = reader
        self.library = library; self.replies = replies; self.reviewQueue = reviewQueue
    }

    public nonisolated var tools: [GeminiChatStream.Tool] {
        [
            tool("previous_note", "Read the note recorded immediately before the current one, with all labeled text variants. Use first when the user says «предыдущая запись», «до этого», «как я сказал». Does not skip silent notes. Page with offset (characters).", properties: offset),
            tool("notes_today", "List notes captured today (covering at least the last hour around midnight) before this question, newest first, excluding the current note. Previews only: read the ones you need with read_note. Page with offset (notes).", properties: offset),
            tool("notes_last_hour", "List notes captured in the hour before this question, newest first, excluding the current note. Previews only: read the ones you need with read_note. Page with offset (notes).", properties: offset),
            tool("search_notes", "Search the user's whole note library (voice, text, imports) by words, optionally within dates; or list a period's notes by leaving query empty («что я записал вчера»). Use rare words: names, places, amounts, not whole questions; every word must occur in a note. Russian word endings are matched loosely. Returns IDs, dates and snippets; read evidence with read_note. Page with offset (hits).", properties: "\"query\":{\"type\":\"string\"},\"since\":{\"type\":\"string\",\"description\":\"YYYY-MM-DD or ISO date-time, local time; inclusive\"},\"until\":{\"type\":\"string\",\"description\":\"YYYY-MM-DD (whole day included) or ISO date-time\"}," + offset),
            tool("read_note", "Read one note in full by an ID from notes_today, notes_last_hour, search_notes or previous_note. All text variants have provenance labels; live/local/cloud can disagree. Page with offset (characters).", properties: "\"id\":{\"type\":\"string\"}," + offset, required: ["id"]),
            tool("document_outline", "Read the personal document's headings and block IDs. Page with offset (headings).", properties: offset),
            tool("document_find", "Search the personal document for one or several topics in one call (names, places, amounts, literal phrases). Returns matching blocks with IDs and the heading path above each. Prefer this over guessing a section from the outline.", properties: "\"queries\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":1,\"maxItems\":6}", required: ["queries"]),
            tool("document_section", "Read a section and its subsections using an exact heading ID from document_outline. Page with offset (blocks) and nextOffset.", properties: "\"id\":{\"type\":\"string\"}," + offset, required: ["id"]),
            tool("document_blocks", "Read exact document block IDs returned by section/outline/find/open_items. No guessing IDs.", properties: "\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"maxItems\":20}", required: ["ids"]),
            tool("open_items", "List the open matters of the personal document: every paragraph the secretary marked **[D12]**, in document order. Each item has the number, the block ID, the headings above it and the start of the paragraph; read whole paragraphs with document_blocks. The list is complete but only as fresh as the secretary's last pass: what happened since is in the notes. Use for «что мне делать», «что осталось», «что горит». Page with offset (items).", properties: offset),
            tool("secretary_questions", "List the open questions the secretary is waiting for the user to answer (numbers Q…, text, answer options). Use when the user asks what the secretary asked or what is waiting for an answer. Page with offset (questions).", properties: offset),
        ]
    }

    private nonisolated var offset: String { "\"offset\":{\"type\":\"integer\",\"minimum\":0}" }

    private nonisolated func tool(_ name: String, _ description: String, properties: String,
                                  required: [String] = []) -> GeminiChatStream.Tool {
        let requiredJSON = required.map { "\"\($0)\"" }.joined(separator: ",")
        return .init(name: name, description: description,
                     parametersJSON: "{\"type\":\"object\",\"properties\":{\(properties)},\"required\":[\(requiredJSON)]}") { args in
            try await self.read(name, arguments: args)
        }
    }

    private func checkAccess() async throws {
        try Task.checkCancellation()
        if PrivateMode.isEnabled { throw PrivateModeError.cloudRequestRefused("Vik context") }
        guard await isAllowed() else { throw CancellationError() }
    }

    public func transcript() -> String { evidence.joined(separator: "\n\n") }

    /// First pages of the three reads a question most often starts with, sent with
    /// the first request so the model does not spend a round asking for each.
    /// The note list waits on disk while the document parses once for outline and open items.
    /// `requiringNotes` throws when the notes cannot be read: a read made ahead of the
    /// question must not hand it a failure that may be over by then.
    public func preloaded(requiringNotes: Bool = false) async throws -> String {
        async let listing = try await (requiringNotes ? answer("notes_today", arguments: "{}") : read("notes_today", arguments: "{}"))
        let outline = try await read("document_outline", arguments: "{}")
        let items = try await read("open_items", arguments: "{}")
        let today = try await listing
        return "document_outline:\n\(outline)\n\nopen_items:\n\(items)\n\nnotes_today:\n\(today)"
    }

    /// Notes that cannot be read are an answer, not the end of the exchange:
    /// the document tools still work.
    public func read(_ name: String, arguments: String) async throws -> String {
        do { return try await answer(name, arguments: arguments) } catch let error as NoteReadError {
            try await checkAccess()
            log("[VikContext] tool=\(name) unread=\(error.code)")
            return "error: the user's notes cannot be read right now (\(error.code)); say so and do not guess what they contain; the document tools still work"
        }
    }

    private func answer(_ name: String, arguments: String) async throws -> String {
        try await checkAccess()
        guard let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] else {
            return "error: arguments must be a JSON object"
        }
        let offset = args["offset"] as? Int ?? 0
        guard offset >= 0 else { return "error: offset must be nonnegative" }
        let result: String
        switch name {
        case "document_outline":
            guard !document.isEmpty else { return "not_found: no personal document is open" }
            let headings = documentSnapshot().outline()
            let page = Array(headings.dropFirst(offset).prefix(100))
            result = try encode(Page(items: page, total: headings.count,
                                     nextOffset: offset + page.count < headings.count ? offset + page.count : nil))
        case "document_section":
            guard let id = args["id"] as? String else { return "error: id required (a heading ID from document_outline)" }
            result = try encode(documentSnapshot().section(query: id, offset: offset, byteLimit: 16_000))
        case "document_blocks":
            guard let ids = args["ids"] as? [String], !ids.isEmpty, ids.count <= 20 else { return "error: supply 1–20 block IDs" }
            let blocks = documentSnapshot().blocks(ids: ids)
            guard blocks.reduce(0, { $0 + $1.text.utf8.count }) <= 64_000 else {
                return "error: requested blocks exceed 64000 bytes; request fewer IDs"
            }
            result = try encode(BlockRead(blocks: blocks, missing: ids.filter { id in !blocks.contains { $0.id == id } }))
        case "document_find":
            let queries = (args["queries"] as? [String] ?? (args["query"] as? String).map { [$0] } ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !queries.isEmpty, queries.count <= 6 else { return "error: supply 1–6 non-empty queries" }
            guard !document.isEmpty else { return "not_found: no personal document is open" }
            result = try encode(documentSnapshot().find(queries: queries, byteLimit: 16_000))
        case "open_items":
            guard !document.isEmpty else { return "not_found: no personal document is open" }
            let all = documentSnapshot().openItems()
            guard !all.isEmpty else { return "not_found: the document has no open matters marked [D…]" }
            var page: [OpenItem] = [], bytes = 128
            for item in all.dropFirst(offset).prefix(Self.openItemsPage) {
                let entry = OpenItem(number: item.number, id: item.id, path: item.path,
                                     preview: String(item.text.prefix(Self.openItemPreview)))
                let cost = (try encode(entry)).utf8.count + 1
                if !page.isEmpty && bytes + cost > Self.openItemsByteLimit { break }
                page.append(entry); bytes += cost
            }
            result = try encode(Page(items: page, total: all.count,
                                     nextOffset: offset + page.count < all.count ? offset + page.count : nil))
        case "search_notes":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let since: Date?, until: Date?
            do {
                since = try Self.date(args["since"], endOfDay: false)
                until = try Self.date(args["until"], endOfDay: true)
            } catch { return error.localizedDescription }
            guard !query.isEmpty || since != nil || until != nil else {
                return "error: give query words, or since/until to list a period"
            }
            let end = min(until ?? sourceDate, sourceDate)
            let exclude = source.standardizedFileURL.path
            let pageLimit = query.isEmpty ? Self.periodPageLimit : Self.searchPageLimit
            guard offset <= Int.max - pageLimit - 1 else { return "error: offset is too large" }
            let items: [Listing], total: Int
            if let reader {
                let page = try await reader.search(query, since, end, offset, pageLimit)
                try await checkAccess()
                items = page.items
                total = page.total
            } else {
                guard let library = try await wholeLibrary() else {
                    return "error: library search is unavailable right now; use notes_today, notes_last_hour or previous_note"
                }
                let found = NoteRecall.searchPage(library, query: query, since: since, until: end,
                                                  offset: 0, limit: offset + pageLimit + 1)
                let hits = found.hits.filter { URL(fileURLWithPath: $0.note.filePath).standardizedFileURL.path != exclude }
                total = found.total - (found.hits.count - hits.count)
                items = hits.dropFirst(offset).prefix(pageLimit).map { hit in
                    Listing(id: hit.note.id, date: hit.note.date, kind: hit.note.kind, speech: hit.note.speech,
                            preview: String((query.isEmpty ? hit.note.text : hit.snippet).prefix(240)))
                }
            }
            guard !items.isEmpty || offset > 0 else {
                return "not_found: no note matches \(query.isEmpty ? "this period" : "all of these words"); try fewer or other words, or a wider period"
            }
            result = try encodeListingPage(items, offset: offset, total: total, byteLimit: Self.listingByteLimit)
        case "notes_today", "notes_last_hour":
            let since = name == "notes_today" ? todayWindowStart : asOf.addingTimeInterval(-3600)
            let limit = name == "notes_today" ? Self.periodPageLimit : 20
            let page: SearchPage
            if let reader {
                page = try await reader.search("", since, sourceDate, offset, limit)
                try await checkAccess()
            } else {
                let recent = NoteRecall.recentPage(try await notes(), since: since, until: sourceDate,
                                                   offset: offset, limit: limit)
                page = SearchPage(items: recent.notes.map {
                    Listing(id: $0.id, date: $0.date, kind: $0.kind, speech: $0.speech, preview: String($0.text.prefix(240)))
                }, total: recent.total)
            }
            result = try encodeListingPage(page.items, offset: offset, total: page.total, byteLimit: Self.listingByteLimit)
        case "previous_note", "read_note":
            let id = name == "previous_note" ? nil : args["id"] as? String
            guard name == "previous_note" || id != nil else { return "error: id required" }
            guard let note = try await lookup(id) else {
                return "not_found: no matching prior note; use an ID exactly as notes_today, notes_last_hour or search_notes returned it"
            }
            let text: String
            if let cached = readTexts[note.id] { text = cached }
            else {
                // Render just this file and its evidence using the shared MCP formatter.
                let formatter = MCPRecallServer(library: { RecallLibrary([note]) })
                text = formatter.readNote(note, full: true, format: .secretaryPacket).text
                readTexts[note.id] = text
            }
            let page = String(text.dropFirst(offset).prefix(12_000))
            result = try encode(NotePage(id: note.id, date: note.date, text: page, totalCharacters: text.count,
                                         nextOffset: offset + page.count < text.count ? offset + page.count : nil))
        case "secretary_questions":
            guard let queue = reviewQueue() else { return "not_found: the secretary's question queue is not available" }
            let questions = SecretaryReviewQueue.openQuestions(in: queue)
            let page = Array(questions.dropFirst(offset).prefix(10)).map {
                Question(number: $0.number, text: String($0.text.prefix(600)),
                         options: $0.options?.map { "\($0.key)) \($0.label)" }, recommend: $0.recommend)
            }
            result = try encode(Page(items: page, total: questions.count,
                                     nextOffset: offset + page.count < questions.count ? offset + page.count : nil))
        default: return "error: unavailable read tool"
        }
        try await checkAccess()
        guard result.utf8.count <= 64_000 else { return "error: read exceeds 64000 bytes; request individual blocks or a smaller page" }
        evidence.append("### \(name) \(arguments)\n\n\(result)")
        log("[VikContext] tool=\(name) result_bytes=\(result.utf8.count)")
        return result
    }

    /// Her memory: the last exchanges of the past day (`VikReplyLog.recent`), oldest first,
    /// attached by code to every question, spoken or typed (user's decision 2026-12-03).
    /// A typed line is no note, so this is the only place it survives. Check-ins are left
    /// out, and so is everything from `excludingSince` on: a work session's block has those.
    public func recentExchanges(excludingSince: Date? = nil, calendar: Calendar = .current) async throws -> String? {
        try await checkAccess()
        // More are read than attached, so a run of check-ins cannot crowd the memory out.
        let entries = Array(await replies(asOf).filter { entry in
            !entry.isCheckIn && excludingSince.map { entry.date < $0 } != false
        }.sorted { $0.date > $1.date }.prefix(VikReplyLog.memoryLimit))
        try await checkAccess()
        guard !entries.isEmpty else { return nil }
        let result = Self.exchangeLines(entries, calendar: calendar)
        evidence.append("### recent_exchanges\n\n\(result)")
        log("[VikContext] tool=recent_exchanges result_bytes=\(result.utf8.count) exchanges=\(entries.count)")
        return result
    }

    /// One exchange is clipped, never dropped: a long typed text keeps its start.
    public static let exchangeClip = 1_500

    public nonisolated static func exchangeLines(_ entries: [VikReplyLog.Entry], calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "ru_RU"); format.calendar = calendar; format.timeZone = calendar.timeZone
        format.dateFormat = "d MMMM, HH:mm"
        func clipped(_ text: String) -> String {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count > exchangeClip ? text.prefix(exchangeClip) + "…" : text
        }
        return entries.sorted { $0.date < $1.date }.map { entry in
            "\(format.string(from: entry.date))\(entry.isTyped ? " (набрано текстом, заметки нет)" : "") " +
                "он: «\(clipped(entry.request))» ты: «\(clipped(entry.answer))»"
        }.joined(separator: "\n")
    }

    /// A work session's log (`VikWorkSession`): every note recorded since it began, the
    /// current one excluded, whole texts oldest first, then her own replies in it. Code
    /// attaches it to a question (spoken or typed) and to a check-in (user's decision
    /// 2026-12-02). When the notes outgrow the budget
    /// the newest are kept and the rest are counted, not cut mid-note.
    public func sessionLog(since: Date, byteLimit: Int = 24_000, calendar: Calendar = .current) async throws -> String {
        try await checkAccess()
        var notes: [SessionNote] = [], total = 0
        var unread: String?
        if let reader {
            do {
                let page = try await reader.session(since, sourceDate, max(0, byteLimit))
                notes = page.items
                total = page.total
            } catch let error as NoteReadError { unread = error.code }
            try await checkAccess()
        } else {
            let candidates = await files()
            try await checkAccess()
            let end = sourceDate
            let urls = candidates.filter { url in
                guard url.standardizedFileURL != source.standardizedFileURL,
                      let date = FileStore.recordingDateFromFileName(url) ?? (try? FileStore.fileCreationDate(url))
                else { return false }
                return date >= since && date < end
            }
            let library = await load(urls)
            notes = NoteRecall.recent(library, includeEmpty: false, limit: 500).map {
                SessionNote(id: $0.id, date: $0.date, text: $0.text)
            }
            total = notes.count
        }
        let said = await replies(asOf).filter { $0.date >= since }
        try await checkAccess()
        let format = DateFormatter()
        format.locale = Locale(identifier: "ru_RU"); format.calendar = calendar; format.timeZone = calendar.timeZone
        format.dateFormat = "HH:mm"
        var lines: [String] = [], bytes = 0
        for note in notes {
            let line = "\(format.string(from: note.date)) [N:\(note.id)] \(note.text.trimmingCharacters(in: .whitespacesAndNewlines))"
            guard lines.isEmpty || bytes + line.utf8.count <= byteLimit else { break }
            lines.append(line); bytes += line.utf8.count
        }
        var parts: [String] = []
        if let unread {
            parts.append("(заметки этой работы сейчас не читаются: \(unread); скажи об этом и не догадывайся, что в них)")
        }
        if lines.count < total {
            parts.append("(ещё \(total - lines.count) более ранних записей не поместились: search_notes с since)")
        }
        parts += lines.reversed()
        if !said.isEmpty {
            parts.append("Твои реплики в этой работе, от новых к старым:")
            parts += said.map { "\(format.string(from: $0.date)) он: «\($0.request)» ты: «\($0.answer.trimmingCharacters(in: .whitespacesAndNewlines))»" }
        }
        let result = parts.joined(separator: "\n")
        evidence.append("### work_session_log\n\n\(result)")
        log("[VikContext] tool=work_session_log result_bytes=\(result.utf8.count) notes=\(lines.count)")
        return result
    }

    /// Pages of previews stay well under the 64 KB read limit (Cyrillic is two bytes a letter).
    public static let openItemsPage = 80
    public static let openItemPreview = 200
    public static let openItemsByteLimit = 36_000
    /// Empty-query period listings (`notes_today`, `search_notes` by date) return up to a full
    /// day's previews in one or two reads; keyword searches keep a focused page of 10 hits.
    public static let periodPageLimit = 50
    public static let searchPageLimit = 10
    public static let listingByteLimit = 24_000

    private var sourceDate: Date { FileStore.recordingDateFromFileName(source) ?? asOf }

    /// Local start of the question's day, reaching at least an hour back around midnight.
    private var todayWindowStart: Date {
        min(calendar.startOfDay(for: sourceDate), asOf.addingTimeInterval(-3600))
    }

    private func encodeListingPage(_ items: [Listing], offset: Int, total: Int, byteLimit: Int) throws -> String {
        var page: [Listing] = [], bytes = 128
        for item in items {
            let cost = (try encode(item)).utf8.count + 1
            if !page.isEmpty && bytes + cost > byteLimit { break }
            page.append(item); bytes += cost
        }
        return try encode(Page(items: page, total: total,
                               nextOffset: offset + page.count < total ? offset + page.count : nil))
    }

    /// One parse of the exchange's frozen document serves every document tool.
    private func documentSnapshot() -> SecretaryDocumentReader.Snapshot {
        if let snapshot { return snapshot }
        let built = SecretaryDocumentReader.Snapshot(document: document)
        snapshot = built
        return built
    }

    private func wholeLibrary() async throws -> RecallLibrary? {
        if let whole { return whole }
        let loaded = await library()
        try await checkAccess()
        whole = loaded
        return loaded
    }

    private func lookup(_ id: String?) async throws -> RecallNote? {
        if let reader {
            let note = try await reader.read(id, sourceDate)
            try await checkAccess()
            return note
        }
        let recent = try await notes()
        guard let id else { return NoteRecall.recent(recent, until: sourceDate, limit: 1).first }
        if let note = NoteRecall.find(recent, id: id) { return note }
        guard let whole = try await wholeLibrary(), let note = NoteRecall.find(whole, reference: id),
              URL(fileURLWithPath: note.filePath).standardizedFileURL != source.standardizedFileURL else { return nil }
        return note
    }

    private func notes() async throws -> RecallLibrary {
        if let available { return available }
        let candidates = await files()
        try await checkAccess()
        let dated = candidates.filter { $0.standardizedFileURL != source.standardizedFileURL }.compactMap { url -> (URL, Date)? in
            guard let date = FileStore.recordingDateFromFileName(url) ?? (try? FileStore.fileCreationDate(url)), date < sourceDate else { return nil }
            return (url, date)
        }.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }
        // Build today's notes (at least the last hour around midnight) and the immediately
        // preceding note, even when that note is older. Reuse the secretary/MCP note builder.
        let windowStart = todayWindowStart
        var selected = dated.filter { $0.1 >= windowStart }.map(\.0)
        if let previous = dated.first?.0, !selected.contains(previous) { selected.append(previous) }
        let library = await load(selected)
        try await checkAccess()
        available = library
        return library
    }

    /// `YYYY-MM-DD` (local day; `endOfDay` takes the whole day) or an ISO date-time.
    public static func date(_ value: Any?, endOfDay: Bool, calendar: Calendar = .current) throws -> Date? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let day = DateFormatter()
        day.calendar = calendar; day.timeZone = calendar.timeZone
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        if let start = day.date(from: text) {
            return endOfDay ? calendar.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001) : start
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let iso = ISO8601DateFormatter(); iso.formatOptions = options
            if let date = iso.date(from: text) { return date }
        }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] {
            day.dateFormat = format
            if let date = day.date(from: text) { return date }
        }
        throw DateError(text: text)
    }

    public struct DateError: LocalizedError {
        public let text: String
        public var errorDescription: String? { "error: cannot read date \(text); use YYYY-MM-DD" }
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private struct Page<Item: Encodable>: Encodable { let items: [Item]; let total: Int; let nextOffset: Int? }
    private struct NotePage: Encodable { let id: String; let date: Date; let text: String; let totalCharacters: Int; let nextOffset: Int? }
    private struct OpenItem: Encodable { let number: Int; let id: String; let path: String; let preview: String }
    private struct BlockRead: Encodable { let blocks: [SecretaryDocumentReader.Block]; let missing: [String] }
    private struct Question: Encodable { let number: Int; let text: String; let options: [String]?; let recommend: String? }
}
