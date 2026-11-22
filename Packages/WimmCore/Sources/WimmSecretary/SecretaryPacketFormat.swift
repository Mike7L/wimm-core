import Foundation

/// How a packet goes to the model. The host always keeps, validates and applies the JSON packet;
/// `.text` only changes what is sent (`SecretaryPacketText`), and the reply contract stays JSON.
/// Measured 2026-11-22 on four real packets: 8–43% fewer input tokens, more sources decided.
public enum SecretaryPacketFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case json
    case text

    public var id: String { rawValue }
    public static let defaultsKey = "Secretary.packetFormat"
    public static let `default`: SecretaryPacketFormat = .json

    public var title: String {
        switch self {
        case .json: return "JSON"
        case .text: return "Текст"
        }
    }

    public var hint: String {
        switch self {
        case .json: return "Пакет уходит модели как JSON: все поля и все копии текста."
        case .text: return "Пакет уходит простым текстом: без JSON-обёртки и служебных полей, без ссылок [[Wimm_…]] и почти дословных fallback-копий. Проверка и учёт те же."
        }
    }

    public static func preferred(defaults: UserDefaults = .standard) -> SecretaryPacketFormat {
        defaults.string(forKey: defaultsKey).flatMap(SecretaryPacketFormat.init(rawValue:)) ?? .default
    }

    /// The system prompt for this format: the text format explains its layout before the policy.
    public func system(_ policy: String) -> String {
        self == .text ? SecretaryPacketText.formatNote + "\n\n" + policy : policy
    }

    /// What is sent for a full packet prompt.
    public func wire(_ json: String) throws -> String {
        self == .text ? try SecretaryPacketText.render(json) : json
    }

    /// What is sent for a read round continuing the first round's session.
    public func wireContinuation(_ json: String) throws -> String {
        self == .text ? try SecretaryPacketText.renderContinuation(json) : json
    }
}

/// Plain-text rendering of a JSON packet. Source text is kept as supplied except: `[[Wimm_…]]` links
/// are dropped, a `refined (fallback copy)` block whose words are less than 20% new against the
/// blocks before it is dropped, and runs of blank lines are collapsed (user decision 2026-11-22).
public enum SecretaryPacketText {
    static let formatNote = """
    Input format: plain text, not JSON. A first line may be a host note. Then the packet date. "=== ОГЛАВЛЕНИЕ" is the outline: one heading per line, its outline id first. "=== БЛОКИ" holds document_blocks: each block starts with "§b<id> " on a new line and runs to the next block. "=== ВОПРОСЫ" is review_queue. "=== ГОЛОСА" is voice_cards. "=== ЗАМЕТКИ" holds the packet sources: each starts with a line "§S<id> <capture date> [kind if not text]", then its service lines, then its full text up to the next "§S" line. The main text comes first; a part starting "~ <label>:" is another text variant or evidence block of the same note with that label (transcripts, OCR, image evidence); "~ ранее:" is an earlier unedited copy of the note's text.
    """

    /// Service lines carried by the marker line or not needed by the model.
    static let droppedHeaderKeys: Set<String> = ["date", "kind", "mark", "updated", "sync_updated", "refined", "text_scope"]
    static let fallbackLabel = "refined (fallback copy)"
    static let fallbackNovelty = 0.2

    public static func render(_ json: String) throws -> String {
        let packet = try object(json)
        var out: [String] = []
        if let note = packet["host_note"] as? String, !note.isEmpty { out += [note, ""] }
        if let asOf = packet["as_of"] as? String { out += ["Пакет на " + minute(asOf), ""] }
        out.append("=== ОГЛАВЛЕНИЕ")
        let outline = packet["outline"] as? [[String: Any]] ?? []
        let headings = Set(outline.compactMap { ($0["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) })
        for entry in outline {
            if let id = entry["id"] as? String, let title = entry["title"] as? String { out.append("\(id) \(title)") }
        }
        if packet["outline_truncated"] as? Bool == true { out.append("(оглавление обрезано)") }
        out.append("\n=== БЛОКИ")
        out += blockLines(packet["document_blocks"] as? [[String: Any]] ?? [], skipping: headings)
        if let queue = packet["review_queue"] as? String {
            out.append("\n=== ВОПРОСЫ\n" + queue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let voices = packet["voice_cards"] as? [String: Any], !voices.isEmpty {
            out.append("\n=== ГОЛОСА")
            out += voices.keys.sorted().map { "\($0): \(voices[$0] ?? "")" }
        }
        if let previews = packet["oversize_previews"] as? [Any], !previews.isEmpty {
            out.append("\n=== ЧАСТИЧНЫЕ ПРОСМОТРЫ (oversize_previews)\n" + (try encoded(previews)))
        }
        out.append("\n=== ЗАМЕТКИ")
        for source in packet["sources"] as? [[String: Any]] ?? [] {
            guard let id = source["source"] as? String, let text = source["full_text"] as? String else { continue }
            out.append(renderSource(id: id, text: text))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// A read round's addition (`SecretaryPacket.continuation`) as text.
    public static func renderContinuation(_ json: String) throws -> String {
        let added = try object(json)
        var out: [String] = []
        if let note = added["continuation"] as? String { out.append(note) }
        if let note = added["host_note"] as? String, !note.isEmpty { out.append(note) }
        let blocks = added["document_blocks"] as? [[String: Any]] ?? []
        if !blocks.isEmpty { out.append("\n=== БЛОКИ (добавлены)"); out += blockLines(blocks, skipping: []) }
        for key in added.keys.sorted() where !["continuation", "host_note", "document_blocks"].contains(key) {
            out.append("\(key): " + (try encoded(added[key] ?? NSNull())))
        }
        return out.joined(separator: "\n") + "\n"
    }

    static func renderSource(id: String, text: String) -> String {
        let (header, sections) = split(text)
        var fields: [String: String] = [:], service: [String] = []
        for line in header.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let key = line.components(separatedBy: ":").first ?? line
            if let range = line.range(of: ": "), fields[String(line[..<range.lowerBound])] == nil {
                fields[String(line[..<range.lowerBound])] = String(line[range.upperBound...])
            }
            if !droppedHeaderKeys.contains(key) { service.append(line) }
        }
        let kind = fields["kind"]?.split(separator: " ").first.map(String.init) ?? "text"
        var marker = "\n§\(id) " + minute(fields["date"] ?? "")
        if kind != "text" { marker += " " + kind }
        var body: [String] = [], seen = Set<String>()
        for section in sections {
            let cleaned = clean(section.text)
            guard !cleaned.isEmpty else { continue }
            let words = Self.words(cleaned)
            if section.label == fallbackLabel {
                let novel = Double(words.subtracting(seen).count) / Double(max(1, words.count))
                if novel < fallbackNovelty { continue }
                body.append("~ ранее:\n" + escape(cleaned))
            } else if section.label == "primary document" {
                body.append(escape(cleaned))
            } else {
                body.append("~ \(section.label):\n" + escape(cleaned))
            }
            seen.formUnion(words)
        }
        return ([marker] + service + body).joined(separator: "\n")
    }

    /// The note header and its `--- label ---` blocks, as `MCPRecallServer` renders them.
    static func split(_ text: String) -> (header: String, sections: [(label: String, text: String)]) {
        let ns = text as NSString
        let matches = sectionPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let first = matches.first else { return (text, []) }
        var sections: [(String, String)] = []
        for (index, match) in matches.enumerated() {
            let start = match.range.location + match.range.length
            let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
            sections.append((ns.substring(with: match.range(at: 1)), ns.substring(with: NSRange(location: start, length: end - start))))
        }
        return (ns.substring(to: first.range.location), sections)
    }

    static func blockLines(_ blocks: [[String: Any]], skipping headings: Set<String>) -> [String] {
        blocks.compactMap { block in
            guard let id = block["id"] as? String, let text = block["text"] as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return headings.contains(trimmed) ? nil : "§\(id) " + escape(trimmed)
        }
    }

    static func clean(_ text: String) -> String {
        var out = replace(linkPattern, in: text, with: "")
        out = replace(trailingSpacePattern, in: out, with: "\n")
        out = replace(blankRunPattern, in: out, with: "\n\n")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A line of user text that looks like a marker gets a leading space, so markers stay unambiguous.
    static func escape(_ text: String) -> String { replace(markerPattern, in: text, with: " $1") }

    static func words(_ text: String) -> Set<String> {
        let ns = text.lowercased() as NSString
        return Set(wordPattern.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) })
    }

    static func minute(_ date: String) -> String {
        String(date.prefix(16)).replacingOccurrences(of: "T", with: " ")
    }

    private static func object(_ json: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw SecretaryPacket.Failure("Packet input is not a JSON object.")
        }
        return object
    }

    private static func encoded(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]), as: UTF8.self)
    }

    private static func replace(_ pattern: NSRegularExpression, in text: String, with template: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }

    private static let sectionPattern = try! NSRegularExpression(pattern: #"\n--- ([^\n]+) ---\n"#)
    private static let linkPattern = try! NSRegularExpression(pattern: #"\[\[Wimm_[^\]]+\]\]"#)
    private static let trailingSpacePattern = try! NSRegularExpression(pattern: #"[ \t]+\n"#)
    private static let blankRunPattern = try! NSRegularExpression(pattern: #"\n{3,}"#)
    private static let markerPattern = try! NSRegularExpression(pattern: #"^(§[SbP]\d+ )"#, options: .anchorsMatchLines)
    private static let wordPattern = try! NSRegularExpression(pattern: #"\w+"#)
}
