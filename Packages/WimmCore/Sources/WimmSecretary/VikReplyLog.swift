import Foundation
import WimmDomain
import WimmInfrastructure

/// Alyona's saved exchanges (`Conversation/vik/<UUID>.md`): one writer, and the
/// reader of her memory. Code attaches the last exchanges of the past day to every
/// question (`VikContextTools.recentExchanges`, user's decision 2026-12-03): a typed
/// line is no note, so without them what the user told her was lost by the next question.
enum VikReplyLog {
    struct Entry: Encodable, Equatable, Sendable {
        let date: Date
        let request: String
        let answer: String
        /// Typed in the panel: the request is no note and exists nowhere but here.
        var isTyped = false
        /// A work session's check-in: nobody asked, `request` is only the silence label.
        var isCheckIn = false
    }

    /// One saved exchange for the panel's feed (display only, never sent to a model).
    struct Saved: Identifiable, Equatable, Sendable {
        let url: URL
        let entry: Entry
        /// Asked in the panel's text field, not by voice.
        let isTyped: Bool
        var id: URL { url }
    }

    /// The `Источник:` of a typed question, and its note section.
    static let typedSource = "текст"
    static let noTypedNote = "(нет: вопрос набран текстом)"

    static var directory: URL { StoragePaths.baseDirectory().appendingPathComponent("Conversation/vik", isDirectory: true) }

    static func text(date: Date, source: String, request: String, answer: String, note: String, context: String) -> String {
        "# Алёна\n\(ISO8601DateFormatter().string(from: date))\nИсточник: \(source)\n\n" +
            "**Запрос:** \(request)\n\n**Алёна:** \(answer)\n\n## Текущая заметка\n\n\(note)\n\n## Прочитанный контекст\n\n\(context)\n"
    }

    /// The question and answer of one saved exchange; nil for a file of another shape.
    static func parse(_ text: String) -> Entry? {
        let lines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard lines.count >= 2, lines[0] == "# Алёна",
              let date = ISO8601DateFormatter().date(from: String(lines[1])),
              let ask = text.range(of: "\n**Запрос:** "),
              let said = text.range(of: "\n\n**Алёна:** ", range: ask.upperBound..<text.endIndex) else { return nil }
        let end = text.range(of: "\n\n## Текущая заметка", range: said.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        let origin = source(of: text)
        return Entry(date: date, request: String(text[ask.upperBound..<said.lowerBound]),
                     answer: String(text[said.upperBound..<end]),
                     isTyped: origin == typedSource, isCheckIn: origin == VikWorkSession.checkInSource)
    }

    /// The `Источник:` line of a saved exchange.
    static func source(of text: String) -> String? {
        let lines = text.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        guard lines.count >= 3, lines[2].hasPrefix("Источник: ") else { return nil }
        return String(lines[2].dropFirst("Источник: ".count))
    }

    /// The exchanges saved on `day` (local calendar), oldest first: the panel's feed.
    static func saved(on day: Date, calendar: Calendar = .current, directory: URL = directory) -> [Saved] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? day
        return files.filter { url in
            guard url.pathExtension == "md",
                  let modified = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate else { return false }
            return modified >= start
        }.compactMap { url -> Saved? in
            guard let text = try? String(contentsOf: url, encoding: .utf8), let entry = parse(text),
                  entry.date >= start, entry.date < end else { return nil }
            return Saved(url: url, entry: entry, isTyped: entry.isTyped)
        }.sorted { $0.entry.date == $1.entry.date ? $0.url.path < $1.url.path : $0.entry.date < $1.entry.date }
    }

    /// How far back and how many exchanges her memory reaches.
    static let memoryWindow: TimeInterval = 24 * 3600
    static let memoryLimit = 5

    /// Exchanges saved in `window` before `asOf`, newest first by their own date. Files
    /// are picked by modification date before any is opened.
    static func recent(before asOf: Date, window: TimeInterval = memoryWindow, limit: Int = memoryLimit,
                       directory: URL = directory) -> [Entry] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let since = asOf.addingTimeInterval(-window)
        let candidates = files.filter { url in
            guard url.pathExtension == "md",
                  let modified = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate else { return false }
            return modified >= since
        }
        return Array(candidates.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .compactMap(parse).filter { $0.date >= since && $0.date <= asOf }
            .sorted { $0.date > $1.date }.prefix(limit))
    }
}
