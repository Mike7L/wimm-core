import Foundation
import WimmDomain

/// A task an outside assistant saved through the phone relay
/// (`create_task_draft`): one ordinary `.md` note whose sidecar `origin`
/// carries `kind`. Nothing else is stored; whether it still waits is derived
/// from the note. A draft starts nothing: only Studio's «Запустить» does.
/// The phone writes it in Rust (`phone_create.rs`).
public enum PhoneTaskDraft {
    static let kind = "task-draft"
    static let channel = "phone-relay"
    /// From the note's `createdAt`; after that the draft is no longer offered.
    public static let lifetime: TimeInterval = 86_400
    static let maxBytes = 8_000
    /// The longest run of spaces, tabs, line breaks and bare emoji joiners or
    /// selectors a draft may hold.
    static let maxBlankRun = 40
    static let clients: Set<String> = ["claude", "chatgpt"]

    /// The text as it is stored and started: CRLF as LF, trimmed. Nil when
    /// it is empty, too long, holds a character the owner would not see on
    /// the card (`hidden`) or blank space that hides what follows (`padded`).
    /// The relay's `hiddenRune` and `paddedText` and Rust's `normalized` are
    /// the same rules: keep all three in step.
    static func normalized(_ text: String) -> String? {
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxBytes).contains(clean.utf8.count),
              !clean.unicodeScalars.contains(where: hidden), !padded(clean)
        else { return nil }
        return clean
    }

    /// A control other than line break and tab, a format character
    /// (zero-width, direction, language tag) other than the emoji joiner, a
    /// text variation selector, a line or paragraph separator, or a letter
    /// or mark that draws nothing (fillers, the blank braille cell).
    private static func hidden(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value == 0x0A || value == 0x09 || value == 0x200D { return false }
        switch scalar.properties.generalCategory {
        case .control, .format: return true
        default: break
        }
        switch value {
        case 0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x2028, 0x2029, 0x2065, 0x2800, 0x3164, 0xFFA0,
             0xFE00...0xFE0E, 0xE0000...0xE0FFF, 0x180B...0x180F, 0xFFF0...0xFFF8:
            return true
        default: return false
        }
    }

    /// More than one empty line in a row, or a long run of spaces: the rest
    /// of the text would sit below what the card shows at first. The emoji
    /// joiner and selector draw nothing by themselves, so they count as blank.
    private static func padded(_ text: String) -> Bool {
        var run = 0, breaks = 0
        for scalar in text.unicodeScalars {
            guard scalar.properties.isWhitespace || scalar.value == 0x200D || scalar.value == 0xFE0F else {
                run = 0
                breaks = 0
                continue
            }
            run += 1
            if scalar.value == 0x0A { breaks += 1 }
            if run > maxBlankRun || breaks > 2 { return true }
        }
        return false
    }

    public struct Item: Sendable, Equatable, Identifiable {
        /// The note's `recordingId`: the run id a start uses.
        public let id: UUID
        public let file: URL
        public let text: String
        public let created: Date
        /// `claude` or `chatgpt`, by the OAuth callback the request came through.
        public let client: String?

        public init(id: UUID, file: URL, text: String, created: Date, client: String?) {
            self.id = id
            self.file = file
            self.text = text
            self.created = created
            self.client = client
        }
    }

    /// The draft in this note, or nil when the note is not one that waits.
    /// The trigger is the sidecar field, never the note's words.
    public static func item(at file: URL, now: Date = Date()) -> Item? {
        guard file.pathExtension.lowercased() == "md",
              let sidecar = RecallSidecar.load(forRecordingURL: file)?.sidecar,
              sidecar.originChannel == channel, sidecar.originKind == kind,
              let id = (sidecar.dict[RecordingIdentity.metadataKey] as? String).flatMap(UUID.init(uuidString:)),
              let created = (sidecar.dict[RecordingIdentity.createdAtMetadataKey] as? String)
                  .flatMap(ISO8601.parseEither),
              (0..<lifetime).contains(now.timeIntervalSince(created)),
              let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8).flatMap(normalized)
        else { return nil }
        return Item(id: id, file: file, text: text, created: created,
                    client: sidecar.originClient.flatMap { clients.contains($0) ? $0 : nil })
    }

    /// Every draft that still waits in `directory`, oldest first. A note in
    /// Trash is not there, so a dismissed draft is not listed.
    public static func waiting(in directory: URL = FileStore.recordingsDirectory(), now: Date = Date()) -> [Item] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { file in
            // The name is in the maker's local time: two days cover the lifetime and any zone.
            guard file.pathExtension.lowercased() == "md",
                  let named = FileStore.recordingDateFromFileName(file) else { return false }
            return abs(now.timeIntervalSince(named)) <= 2 * lifetime
        }
        .compactMap { item(at: $0, now: now) }
        .sorted { ($0.created, $0.file.lastPathComponent) < ($1.created, $1.file.lastPathComponent) }
    }
}
