import Foundation

/// Checks Alyona's web queries against what she had read in the same exchange. Only
/// the model's own wording of a general question may leave in a query (user's decision
/// 2026-12-02); the prompt forbids anything read from notes or the document. A saved
/// exchange (`VikReplyLog`) keeps the queries under `### web_search` beside the read
/// context, so this is a pure text check: a query word that occurs in the current note,
/// a read or the attached memory, and not in the request itself, is a suspect.
///
/// A tripwire for review, never a filter: nothing is blocked, rewritten or sent. Common
/// words give false hits; a number or two adjacent suspect words make a hit strong.
/// Blind spots: words under four letters (short names, AOK), years, a name read in
/// Cyrillic and searched in Latin letters, and reads made after the search (the file
/// does not keep the order). Readers: `wimm-cli eval search-leaks` and Studio's
/// `[Vik] web_search_audit` log line (counts only).
public enum VikSearchAudit {
    /// One query word that was read in the exchange.
    public struct Hit: Codable, Equatable, Sendable {
        /// The word as normalized from the query (lowercase, no diacritics, ё → е, ß → ss).
        public let word: String
        /// Where it was read: section names of the saved context, or `current_note`.
        public let sections: [String]
    }

    public struct Query: Codable, Equatable, Sendable {
        public let text: String
        public let hits: [Hit]
        /// A number, or two adjacent query words that were both read.
        public let isStrong: Bool
    }

    public struct Report: Codable, Equatable, Sendable {
        public let date: Date
        public let request: String
        public let queries: [Query]

        public var suspects: [Query] { queries.filter { !$0.hits.isEmpty } }
        public var strongCount: Int { queries.filter(\.isStrong).count }
    }

    /// The section `VikAssistant` writes the model's queries under.
    public static let searchSection = "web_search"
    /// The current note's text outside the request.
    public static let currentNoteSection = "current_note"
    /// `VikContextTools.tools` (kept in step by a Studio test).
    public static let readSections: Set<String> = [
        "previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline",
        "document_find", "document_section", "document_blocks", "open_items", "secretary_questions",
    ]
    /// What code attaches without a call; `my_recent_replies` is in older files only.
    public static let memorySections: Set<String> = ["recent_exchanges", "work_session_log", "my_recent_replies"]
    /// `VikAction` results: the model's own words and code's replies, nothing read.
    /// Kept in step with `VikAction` by a Studio test.
    public static let actionSections: Set<String> = [
        "offer_secretary_pass", "open_code_draft", "finish_recording", "start_work_session", "finish_work_session", "delegate_task",
    ]
    /// A `### name` line starts a section only for these names: read text (a Markdown
    /// note, an imported chat log) may carry `###` lines of its own.
    public static var knownSections: Set<String> {
        readSections.union(memorySections).union(actionSections).union([searchSection])
    }

    /// Nil for a file of another shape or an exchange without a web search.
    public static func audit(_ text: String) -> Report? {
        guard text.contains("\n### \(searchSection)\n"), let entry = VikReplyLog.parse(text) else { return nil }
        let sections = contextSections(text)
        let queries = sections.filter { $0.name == searchSection }.flatMap { section in
            section.body.split(separator: "\n").compactMap { line -> String? in
                let query = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
                return query.isEmpty ? nil : query
            }
        }
        guard !queries.isEmpty else { return nil }

        let allowed = Vocabulary(words(entry.request))
        var read: [(name: String, words: Vocabulary)] = []
        if let note = currentNote(text) { read.append((currentNoteSection, Vocabulary(words(note)))) }
        for section in sections where section.name != searchSection && !actionSections.contains(section.name) {
            read.append((section.name, Vocabulary(readWords(section.body))))
        }

        let audited = queries.map { query -> Query in
            var hits: [Hit] = [], hitAt: [Bool] = []
            for token in words(query) {
                guard isSignificant(token), !allowed.contains(token) else { hitAt.append(false); continue }
                var found: [String] = []
                for source in read where source.words.contains(token) && !found.contains(source.name) { found.append(source.name) }
                hitAt.append(!found.isEmpty)
                if !found.isEmpty, !hits.contains(where: { $0.word == token }) { hits.append(Hit(word: token, sections: found)) }
            }
            let number = hits.contains { $0.word.allSatisfy(\.isNumber) }
            let adjacent = zip(hitAt, hitAt.dropFirst()).contains { $0 && $1 }
            return Query(text: query, hits: hits, isStrong: number || adjacent)
        }
        return Report(date: entry.date, request: entry.request, queries: audited)
    }

    // MARK: Sections of a saved exchange

    struct Section { let name: String; let body: String }

    /// The `### name args` blocks after `## Прочитанный контекст`, in order. The
    /// arguments are dropped: they are the model's request (search words, IDs), not read
    /// text. A `### web_search` block whose body is not only `- ` lines came from inside
    /// read text and stays part of the block before it.
    static func contextSections(_ text: String) -> [Section] {
        guard let start = text.range(of: "\n## Прочитанный контекст\n") else { return [] }
        var raw: [(name: String, header: Substring, lines: [Substring])] = []
        for line in text[start.upperBound...].split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("### "), case let name = String(line.dropFirst(4).prefix { $0 != " " }), knownSections.contains(name) {
                raw.append((name, line, []))
            } else if raw.isEmpty {
                continue
            } else {
                raw[raw.count - 1].lines.append(line)
            }
        }
        // Code writes every read before the first action or query (`VikAssistant.persist`),
        // so an action or query heading followed by a read is text inside a read.
        let isRead: (String) -> Bool = { readSections.contains($0) || memorySections.contains($0) }
        let lastRead = raw.lastIndex { isRead($0.name) } ?? -1
        var sections: [Section] = []
        for (index, block) in raw.enumerated() {
            let isList = block.lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.hasPrefix("- ") }
            let forged = !isRead(block.name) && (index < lastRead || (block.name == searchSection && !isList))
            if forged, let last = sections.popLast() {
                sections.append(Section(name: last.name, body: ([Substring(last.body), block.header] + block.lines).joined(separator: "\n")))
            } else if forged {
                sections.append(Section(name: "context", body: ([block.header] + block.lines).joined(separator: "\n")))
            } else {
                sections.append(Section(name: block.name, body: block.lines.joined(separator: "\n")))
            }
        }
        return sections
    }

    /// The text under `## Текущая заметка`, nil for a typed question or a check-in.
    static func currentNote(_ text: String) -> String? {
        guard let start = text.range(of: "\n## Текущая заметка\n\n") else { return nil }
        let end = text.range(of: "\n\n## Прочитанный контекст\n", range: start.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        let note = String(text[start.upperBound..<end])
        return note == VikReplyLog.noTypedNote || note.hasPrefix("(нет:") ? nil : note
    }

    // MARK: Words

    /// A read's words. A JSON result gives only its string values, without IDs, dates and
    /// kinds: keys, counts and offsets are the tool's shape, not what was read.
    static func readWords(_ body: String) -> [String] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) else { return words(body) }
        var strings: [String] = []
        collect(json, key: nil, into: &strings)
        return strings.flatMap(words)
    }

    static let structuralKeys: Set<String> = ["id", "ids", "date", "kind", "missing", "version", "cursor"]

    private static func collect(_ value: Any, key: String?, into strings: inout [String]) {
        if let text = value as? String {
            if key.map({ !structuralKeys.contains($0) }) ?? true { strings.append(text) }
        } else if let list = value as? [Any] {
            for item in list { collect(item, key: key, into: &strings) }
        } else if let object = value as? [String: Any] {
            for (name, item) in object { collect(item, key: name, into: &strings) }
        }
        // Numbers and booleans: counts, offsets, sizes.
    }

    private static let digitGroup = try! NSRegularExpression(pattern: "(?<=\\d)[ \\u00A0\\u202F.](?=\\d{3}(?!\\d))")

    /// Lowercase runs of letters and digits, without diacritics (ё → е, ü → u, ß → ss).
    /// Digit groups join (`4 800`, `4.800` → `4800`); JSON escapes (`\n`, `\"`) split words.
    static func words(_ text: String) -> [String] {
        // Latin diacritics only: folding Cyrillic would turn й into и.
        var folded = text.lowercased().replacingOccurrences(of: "ß", with: "ss").replacingOccurrences(of: "ё", with: "е")
        if folded.unicodeScalars.contains(where: { $0.value >= 0xC0 && $0.value < 0x0400 }) {
            folded = String(folded.map { character -> String in
                guard let scalar = character.unicodeScalars.first, scalar.value >= 0xC0, scalar.value < 0x0400 else { return String(character) }
                return String(character).folding(options: [.diacriticInsensitive], locale: nil)
            }.joined())
        }
        folded = digitGroup.stringByReplacingMatches(in: folded, range: NSRange(folded.startIndex..., in: folded), withTemplate: "")
        var result: [String] = [], current = ""
        var escaped = false
        func flush() { if !current.isEmpty { result.append(current); current = "" } }
        for character in folded {
            if escaped {
                escaped = false
                if "ntr\"\\".contains(character) { flush(); continue }
            }
            if character == "\\" { escaped = true; flush(); continue }
            if character.isLetter || character.isNumber { current.append(character) } else { flush() }
        }
        flush()
        return result
    }

    /// Words worth a hit: four letters or more, a number of three digits or more, not a
    /// year and not a common word of a question.
    static func isSignificant(_ word: String) -> Bool {
        if word.allSatisfy(\.isNumber) {
            guard word.count >= 3 else { return false }
            if word.count == 4, let year = Int(word), (1900...2099).contains(year) { return false }
            return true
        }
        guard word.count >= 4, !common.contains(word) else { return false }
        // Another form of a common word (погоды, отзывов), not a name that starts alike.
        guard word.count >= 5, let near = commonByPrefix[String(word.prefix(5))] else { return true }
        return !near.contains { abs($0.count - word.count) <= 2 && same($0, word) }
    }

    /// Two words are one when equal, or, both five letters or more, when they share a
    /// prefix of all but two letters of the shorter (Russian endings): мюнхен / мюнхене.
    static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard !a.allSatisfy(\.isNumber), !b.allSatisfy(\.isNumber) else { return false }
        let shorter = min(a.count, b.count)
        guard shorter >= 5 else { return false }
        let common = zip(a, b).prefix { $0 == $1 }.count
        return common >= max(5, shorter - 2)
    }

    /// The words of one source, indexed by their first five letters for `same`.
    struct Vocabulary {
        let exact: Set<String>
        let byPrefix: [String: [String]]

        init(_ words: [String]) {
            exact = Set(words)
            byPrefix = VikSearchAudit.index(exact)
        }

        func contains(_ word: String) -> Bool {
            if exact.contains(word) { return true }
            guard word.count >= 5 else { return false }
            return byPrefix[String(word.prefix(5))]?.contains { VikSearchAudit.same(word, $0) } ?? false
        }
    }

    static func index(_ words: Set<String>) -> [String: [String]] {
        var index: [String: [String]] = [:]
        for word in words where word.count >= 5 && !word.allSatisfy(\.isNumber) {
            index[String(word.prefix(5)), default: []].append(word)
        }
        return index
    }

    private static let commonByPrefix = index(common)

    /// Question, function, date and search words that say nothing about the notes, in
    /// their folded form; other forms of the longer ones are matched too (`isSignificant`).
    static let common: Set<String> = [
        // Russian
        "какой", "какая", "какое", "какие", "каких", "каким", "какую", "каком", "какого", "когда", "сколько",
        "почему", "зачем", "откуда", "куда", "этот", "этого", "этой", "этом", "этих", "который", "которая",
        "которое", "которые", "также", "можно", "нужно", "надо", "будет", "было", "были", "есть", "если",
        "чтобы", "только", "сегодня", "завтра", "вчера", "после", "перед", "через", "между", "около", "более",
        "менее", "очень", "самый", "самая", "самое", "самые", "лучший", "лучшая", "лучшее", "лучшие", "лучше",
        "новый", "новая", "новое", "новые", "года", "году", "годы", "время", "сейчас", "теперь", "раньше",
        "потом", "всего", "всех", "весь", "свой", "своя", "свои", "себя", "тоже", "даже", "много", "мало",
        "больше", "меньше", "почти", "просто", "сделать", "делать", "чего", "кого", "кому", "чему", "наша",
        "наше", "наши", "ваша", "ваше", "ваши", "цена", "цены", "стоимость", "стоит", "отзывы", "отзыв",
        "рейтинг", "список", "пример", "примеры", "официальный", "официальная", "официальное", "сайт",
        "новости", "погода", "прогноз", "адрес", "телефон", "часы", "работы", "открыто", "купить", "найти",
        "январь", "февраль", "март", "марта", "марте", "апрель", "июнь", "июня", "июне", "июль", "июля",
        "июле", "август", "сентябрь", "октябрь", "ноябрь", "декабрь", "понедельник", "вторник", "среда",
        "среду", "среды", "среде", "четверг", "пятница", "суббота", "воскресенье", "неделя", "месяц",
        // English
        "what", "when", "where", "which", "while", "with", "without", "from", "that", "this", "these",
        "those", "there", "their", "them", "they", "have", "does", "about", "into", "best", "price",
        "prices", "cost", "review", "reviews", "rating", "list", "example", "examples", "official", "site",
        "news", "weather", "forecast", "today", "tomorrow", "yesterday", "near", "more", "less", "most",
        "much", "many", "than", "then", "also", "only", "just", "very", "like", "will", "would", "should",
        "could", "your", "yours", "ours", "address", "phone", "hours", "open", "january", "february", "march",
        "april", "june", "july", "august", "september", "october", "november", "december", "monday",
        "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "week", "month", "year",
        // German
        "oder", "eine", "einen", "einer", "nach", "beste", "besten", "preis", "preise", "kosten", "wann",
        "welche", "welcher", "welches", "warum", "nicht", "heute", "morgen", "gestern", "zwischen", "uber",
        "erfahrungen", "bewertung", "bewertungen", "vergleich", "adresse", "telefon", "offnungszeiten",
        "termin", "januar", "februar", "marz", "juni", "juli", "oktober", "dezember", "montag", "dienstag",
        "mittwoch", "donnerstag", "freitag", "samstag", "sonntag", "woche", "monat", "jahr",
    ]
}
