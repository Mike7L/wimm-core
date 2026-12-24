import Foundation
import WimmDomain

/// A note's text as the iPhone shows and edits it.
///
/// The text of a typed note is its file: a note from the Mac, the phone relay
/// or "Share" may have no copy of it in the sidecar, or only its start. So the
/// file is rewritten only when the editor showed all of it, and never when
/// somebody else changed it meanwhile. Otherwise an edit changes only the card.
public struct NoteBody: Sendable, Equatable {
    public enum SaveError: Error { case changedElsewhere }

    public let file: URL
    /// What the note shows: the card's text, or else `source`.
    public let text: String
    /// What the card's text was made from: the typed file or the transcript.
    public let source: String
    /// `refined_text` as read.
    let refined: String?
    /// The typed file as read; nil for other kinds and when it cannot be read.
    let fileText: String?
    /// The edit is in the card and could not be written to the file. The next
    /// save writes it, whatever its text.
    public let isFileBehind: Bool
    /// `text` for showing: a long one in pieces, or the screen lays all of it
    /// out at once and stands still.
    public let pieces: [String]

    private var isTyped: Bool { NoteContent.kind(of: file) == .text }

    /// A typed note whose file cannot be read must not be edited unseen.
    public var isEditable: Bool { !isTyped || fileText != nil }

    public static func load(_ file: URL) -> NoteBody {
        let sidecarURL = FileStore.metadataURL(forRecordingURL: file)
        if !FileManager.default.fileExists(atPath: sidecarURL.path) {
            // Makes the sidecar of an old note that has only `.metadata.json`.
            _ = try? RecordingMetadata.load(for: file)
        }
        let sidecar = (try? Data(contentsOf: sidecarURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        return NoteBody(file: file, sidecar: sidecar, fileText: typedText(of: file))
    }

    init(file: URL, sidecar: [String: Any], fileText: String?) {
        let run = sidecar["transcription"] as? [String: Any]
        let transcript = sidecar["transcription"] as? String
            ?? run?["transcript"] as? String ?? run?["localTranscript"] as? String
        let card = sidecar["noteCard"] as? [String: Any]
        let refined = Self.refinedText(card)
        let isEdited = card?["refined_edited_at"].map { !($0 is NSNull) } ?? false
        let source = Self.trimmed(fileText ?? transcript ?? "")
        // The card of a long shared file holds only its start.
        let isCopy = fileText != nil && !isEdited && refined.map { source.hasPrefix(Self.trimmed($0)) } ?? false
        self.init(file: file, text: isCopy ? source : refined ?? source, source: source,
                  refined: refined, fileText: fileText)
    }

    private init(file: URL, text: String, source: String, refined: String?, fileText: String?, isFileBehind: Bool = false) {
        self.file = file
        self.text = text
        self.source = source
        self.refined = refined
        self.fileText = fileText
        self.isFileBehind = isFileBehind
        pieces = Self.pieces(of: text)
    }

    /// Whole lines of together some `length` characters; a longer line is cut.
    static func pieces(of text: String, longerThan limit: Int = 20_000, length: Int = 2_000) -> [String] {
        guard text.utf16.count > limit else { return [text] }
        var pieces: [String] = [], piece = "", count = 0
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var rest = line[...]
            repeat {
                let part = rest.prefix(length)
                rest = rest[part.endIndex...]
                if count > 0, count + part.count > length {
                    pieces.append(piece)
                    (piece, count) = ("", 0)
                }
                if count > 0 { piece += "\n" }
                piece.append(contentsOf: part)
                count += part.count + 1
            } while !rest.isEmpty
        }
        pieces.append(piece)
        return pieces
    }

    /// Saves `new` and returns the body to continue from. `title` names a typed
    /// note after its text, and a note that has no card yet.
    public func saving(_ new: String, title: String, now: Date = Date()) throws -> NoteBody {
        guard isEditable else { throw CocoaError(.fileReadUnknown) }
        let rewritesFile = isFileBehind || fileText.map { Self.trimmed($0) == Self.trimmed(text) } ?? false
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { sidecar in
            var card = sidecar["noteCard"] as? [String: Any] ?? [:]
            guard !card.isEmpty || sidecar["noteCard"].map({ $0 is NSNull || $0 is [String: Any] }) ?? true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // The new text may be there already: an earlier try got that far.
            let onDisk = Self.refinedText(card)
            guard onDisk == refined || onDisk == new else { throw SaveError.changedElsewhere }
            if rewritesFile {
                let current = Self.typedText(of: file)
                guard current == fileText || current == new else { throw SaveError.changedElsewhere }
                // A copy of the file, which would become a second text of the note.
                if sidecar["transcription"] is String { sidecar["transcription"] = new }
            } else if sidecar.isEmpty, !FileManager.default.fileExists(atPath: file.path) {
                throw SaveError.changedElsewhere
            }
            let isNew = card.isEmpty
            if isNew {
                card = ["schema": Schemas.noteCard, "note_file": file.lastPathComponent, "processed_at": NSNull()]
            }
            if isTyped || isNew {
                card["title"] = title
                card["summary"] = new
            }
            card["refined_text"] = new
            card["refined_edited_at"] = now.timeIntervalSinceReferenceDate
            sidecar["noteCard"] = card
            return true
        }
        guard rewritesFile, (try? Data(new.utf8).write(to: file, options: .atomic)) != nil else {
            return NoteBody(file: file, text: new, source: source, refined: new, fileText: fileText,
                            isFileBehind: rewritesFile)
        }
        return NoteBody(file: file, text: new, source: Self.trimmed(new), refined: new, fileText: new)
    }

    private static func refinedText(_ card: [String: Any]?) -> String? {
        (card?["refined_text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func typedText(of file: URL) -> String? {
        guard NoteContent.kind(of: file) == .text else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
