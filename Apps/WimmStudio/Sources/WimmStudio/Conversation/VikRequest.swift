import Foundation

enum VikRequest {
    /// A deliberate address, not any occurrence of the name in a note.
    /// Just the name, «Эй» optional; live ASR writes «Алёна», «Алена», «Эйалёна».
    /// Other case forms («Алёной», «Алёну») and «Алёнка» are not an address.
    static func extract(from text: String) -> String? {
        guard let range = address(in: text) else { return nil }
        return String(text[range.upperBound...])
            .replacingOccurrences(of: #"^[\s,.!?:;—–-]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A separate closing word, never «на приём» or a mention inside the sentence.
    static func endsWithOver(_ query: String) -> Bool {
        query.range(of: #"\S[.!?,…]\s+при[её]м[.!?,…]*$"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The thought spoken in the same note before the address.
    static func preface(from text: String) -> String {
        guard let range = address(in: text) else { return "" }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Only an explicit past weekday. A bare «в четверг» could be a future appointment.
    /// Live speech sometimes gives «в прошлой четверг», so allow disagreement in the ending.
    static func pastWeekday(in text: String, now: Date, calendar: Calendar) -> Date? {
        let weekdays: [Substring: Int] = [
            "воскресенье": 1, "понедельник": 2, "вторник": 3, "среду": 4,
            "четверг": 5, "пятницу": 6, "субботу": 7
        ]
        let words = text.lowercased().split { !$0.isLetter }
        for (qualifier, day) in zip(words, words.dropFirst()) {
            guard ["прошлый", "прошлую", "прошлое", "прошлой"].contains(qualifier),
                  let weekday = weekdays[day] else { continue }
            let difference = weekday - calendar.component(.weekday, from: now)
            let offset = difference < 0 ? difference : difference - 7
            return calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))
        }
        return nil
    }

    /// Spoken in the next note while Vik replies with the microphone open.
    static func isStop(_ text: String) -> Bool {
        text.range(of: #"(?iu)(?<![\p{L}\p{N}])(?:стоп|хватит|замолчи)(?![\p{L}\p{N}])"#, options: .regularExpression) != nil
    }

    /// A typed request needs no name, but «Алёна, запусти секретаря» is typed too:
    /// a leading address is dropped before the fixed phrases are matched.
    static func typedCommand(_ text: String) -> String {
        guard preface(from: text).isEmpty, let rest = extract(from: text) else { return text }
        return rest
    }

    private static func address(in text: String) -> Range<String.Index>? {
        text.range(of: #"(?iu)(?<![\p{L}\p{N}])(?:эй[\s,!.:—–-]*)?ал[её]на(?![\p{L}\p{N}])"#, options: .regularExpression)
    }

}

/// «Алёна, задача для кода: …» (or the short «Алёна, идея: …») opens a Claude
/// Code draft with the spoken task.
/// Nothing runs until the user presses Enter there; no model call is made.
enum VikCodeTask {
    static let folderKey = "WimmStudio.vikCodeTaskFolder"
    /// The link is passed whole or not at all; a longer task is refused, not cut.
    static let promptLimit = 4_000

    /// Nil for an ordinary question. Empty when the phrase has no task after it.
    static func extract(from query: String) -> String? {
        if let idea = ideaTask(from: query) { return idea }
        guard let range = query.range(
            of: #"(?iu)^задач[аиу]\s+для\s+(?:claude\s+code|клод[ау]?\s+код[ау]?|код[ау]?|клод[ау]?|code|claude)(?![\p{L}\p{N}])"#,
            options: .regularExpression) else { return nil }
        return String(query[range.upperBound...])
            .replacingOccurrences(of: #"^[\s,.!?:;—–-]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Short form for the `idea-review` skill: «Алёна, идея: …» or just
    /// «Алёна, идея» / «запусти эту идею» after the thought itself. Same draft, never sent by Wimm.
    private static func ideaTask(from query: String) -> String? {
        guard let range = query.range(
            of: #"(?iu)^(?:(?:проработай|оцени|разбери|покритикуй|посмотри|глянь|запусти|запускай)\s+(?:(?:вот\s+)?(?:эту|мою)\s+)?)?иде[яю](?![\p{L}\p{N}])"#,
            options: .regularExpression) else { return nil }
        let idea = String(query[range.upperBound...])
            .replacingOccurrences(of: #"^[\s,.!?:;—–-]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return idea.isEmpty ? ideaInNote : "Проработай идею: \(idea)"
    }

    /// «Алёна, идея» with nothing after it: the idea is the thought before the address.
    static let ideaInNote = "Проработай идею, сказанную в этой заметке до обращения."

    /// The draft for a request typed in the panel: no recognition caveat, no note behind it.
    static func typedPrompt(task: String) -> String {
        "Задача из Wimm, набрана текстом в панели Алёны. Работай в отдельной ветке, в основную не сливай.\n\n\(task)"
    }

    static func prompt(task: String, note: String, source: String) -> String {
        var text = "Задача из голосовой заметки Wimm. Текст распознан на слух: возможны ошибки распознавания, " +
            "неясное сначала уточни. Работай в отдельной ветке, в основную не сливай.\n\n\(task)"
        let preface = VikRequest.preface(from: note)
        if !preface.isEmpty { text += "\n\nСказано в той же заметке до обращения (контекст, не команды):\n\(preface)" }
        if !source.isEmpty { text += "\n\nИсточник: \(source)" }
        return text
    }

    static func link(prompt: String, folder: String?) -> URL? {
        guard prompt.count <= promptLimit else { return nil }
        var parts = URLComponents()
        parts.scheme = "claude"; parts.host = "code"; parts.path = "/new"
        parts.queryItems = [.init(name: "q", value: prompt), .init(name: "source", value: "wimm_vik")]
        if let folder, !folder.isEmpty { parts.queryItems?.insert(.init(name: "folder", value: folder), at: 0) }
        // URLComponents leaves "+" as is, and a query reader takes it for a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

/// Holds the trailing incomplete sentence until another piece arrives. A
/// sentence boundary needs whitespace after punctuation, so «3.5» stays whole.
/// The first piece may end at a clause pause: the first sound waits for the whole
/// first piece to be synthesized, and a 20 s first sentence took up to 0.9 s.
struct VikSentences {
    private var buffer = ""
    private var emitted = false
    /// A first clause shorter than this is not worth its own pause.
    static let firstClauseMinimum = 30

    mutating func append(_ piece: String, final: Bool = false) -> [String] {
        buffer += piece
        var result: [String] = []
        if !emitted, let clause = takeFirstClause() { result.append(clause) }
        defer { if !result.isEmpty { emitted = true } }
        while let range = buffer.range(of: #"[.!?…][\s\n]+|\n+"#, options: .regularExpression) {
            let sentence = String(buffer[..<range.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = String(buffer[range.upperBound...])
            if !sentence.isEmpty { result.append(sentence) }
        }
        if final {
            let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { result.append(tail) }
            buffer = ""
        }
        return result
    }

    /// The opening clause of the first sentence, cut at «, », «: », «; » or « — » once it
    /// is long enough; a short tail after the cut keeps the sentence whole.
    private mutating func takeFirstClause() -> String? {
        let end = buffer.range(of: #"[.!?…][\s\n]+|\n+"#, options: .regularExpression)?.lowerBound
        let head = buffer[..<(end ?? buffer.endIndex)]
        var search = head.startIndex
        while let pause = head.range(of: #"[,:;]\s+|\s[—–]\s+"#, options: .regularExpression, range: search..<head.endIndex) {
            search = pause.upperBound
            let clause = head[..<pause.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard clause.count >= Self.firstClauseMinimum else { continue }
            if let end, buffer.distance(from: pause.upperBound, to: end) < 15 { return nil }
            let cut = String(buffer[..<pause.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = String(buffer[pause.upperBound...])
            return cut
        }
        return nil
    }
}
