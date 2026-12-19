import Foundation

/// Human-readable local presentation only. This never changes the authenticated
/// relay response or the APNs payload; iOS applies the user's preview settings.
public enum VoiceRelayNotificationPreview {
    public static func make(
        action: String,
        request: String? = nil,
        outcome: String,
        snippets: [String] = []
    ) -> String {
        let requestText = request.map { compact($0, limit: 54) } ?? ""
        let first = requestText.isEmpty ? action : "\(action): \(requestText)"
        let excerptLimit = snippets.count > 1 ? 64 : 105
        let excerpts = snippets.prefix(2).map { compact($0, limit: excerptLimit) }.filter { !$0.isEmpty }
        let second = "Ответ: " + ([outcome] + excerpts).joined(separator: " · ")
        return first + "\n" + second
    }

    /// The personal-document relay already encoded these results. Pick selected
    /// human-readable fields and never fall back to displaying its raw JSON.
    public static func documentSnippets(_ text: String) -> [String] {
        let payload = try? JSONDecoder().decode(DocumentPayload.self, from: Data(text.utf8))
        guard let payload else { return [] }
        if let blocks = payload.blocks { return Array(blocks.prefix(2).map(\.text)) }
        if let items = payload.items { return Array(items.prefix(2).map(\.text)) }
        if let headings = payload.headings { return Array(headings.prefix(2).map(\.title)) }
        if let sections = payload.sections {
            return Array(sections.lazy.flatMap { $0.read.blocks }.prefix(2).map(\.text))
        }
        return []
    }

    private struct DocumentPayload: Decodable {
        struct Excerpt: Decodable { let text: String }
        struct Heading: Decodable { let title: String }
        struct Section: Decodable {
            struct Read: Decodable { let blocks: [Excerpt] }
            let read: Read
        }
        let blocks: [Excerpt]?
        let items: [Excerpt]?
        let headings: [Heading]?
        let sections: [Section]?
    }

    // Collapse whitespace to keep text from masquerading as UI labels. Cap
    // both visible length and bytes, without breaking composed Unicode characters.
    private static func compact(_ value: String, limit: Int) -> String {
        var result = ""
        var length = 0
        var bytes = 0
        var separator = false
        let byteLimit = limit * 4
        for character in value {
            if character.isWhitespace {
                separator = !result.isEmpty
                continue
            }
            if character.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && $0.value != 0x200D ||
                    (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
            }) { continue }
            let nextLength = 1 + (separator ? 1 : 0)
            let nextBytes = character.utf8.count + (separator ? 1 : 0)
            guard length + nextLength <= limit, bytes + nextBytes <= byteLimit else { return result + "…" }
            if separator { result.append(" ") }
            result.append(character)
            length += nextLength
            bytes += nextBytes
            separator = false
        }
        return result
    }
}
