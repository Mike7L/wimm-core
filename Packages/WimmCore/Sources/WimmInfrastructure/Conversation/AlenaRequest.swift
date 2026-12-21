import Foundation

public enum AlenaRequest {
    /// A deliberate address, not any occurrence of the name in a note.
    /// Just the name, «Эй» optional; live ASR writes «Алёна», «Алена», «Эйалёна».
    /// Other case forms («Алёной», «Алёну») and «Алёнка» are not an address.
    public static func extract(from text: String) -> String? {
        guard let range = address(in: text) else { return nil }
        return String(text[range.upperBound...])
            .replacingOccurrences(of: #"^[\s,.!?:;—–-]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A separate closing word, never «на приём» or a mention inside the sentence.
    public static func endsWithOver(_ query: String) -> Bool {
        query.range(of: #"\S[.!?,…]\s+при[её]м[.!?,…]*$"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The thought spoken in the same note before the address.
    public static func preface(from text: String) -> String {
        guard let range = address(in: text) else { return "" }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Only an explicit past weekday. A bare «в четверг» could be a future appointment.
    /// Live speech sometimes gives «в прошлой четверг», so allow disagreement in the ending.
    public static func pastWeekday(in text: String, now: Date, calendar: Calendar) -> Date? {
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
    public static func isStop(_ text: String) -> Bool {
        text.range(of: #"(?iu)(?<![\p{L}\p{N}])(?:стоп|хватит|замолчи)(?![\p{L}\p{N}])"#, options: .regularExpression) != nil
    }

    /// A typed request needs no name, but «Алёна, запусти секретаря» is typed too:
    /// a leading address is dropped before the fixed phrases are matched.
    public static func typedCommand(_ text: String) -> String {
        guard preface(from: text).isEmpty, let rest = extract(from: text) else { return text }
        return rest
    }

    /// What the listener actually heard of a spoken reply stopped mid-way.
    /// `utf16Offset` is where the synthesizer had got to, the word under way counted as heard.
    public static func heardPart(of reply: String, utf16Offset: Int) -> String {
        let text = reply as NSString
        return text.substring(to: max(0, min(utf16Offset, text.length)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Put before the next question so the model neither repeats what was heard
    /// nor takes the unheard rest as said.
    public static func interruptionNote(heard: String) -> String {
        heard.isEmpty
            ? "[Пользователь остановил твой прошлый ответ до первых слов и его не слышал.]"
            : "[Пользователь остановил твой прошлый ответ. Он услышал только: «\(heard)». Остальное до него не дошло.]"
    }

    private static func address(in text: String) -> Range<String.Index>? {
        text.range(of: #"(?iu)(?<![\p{L}\p{N}])(?:эй[\s,!.:—–-]*)?ал[её]на(?![\p{L}\p{N}])"#, options: .regularExpression)
    }

}
