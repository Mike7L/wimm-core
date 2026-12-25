import Foundation
import WimmDomain

/// A note's text as the iPhone shows and edits it.
///
/// The text of a typed note is its file: a note from the Mac, the phone relay
/// or "Share" may have no copy of it in the sidecar, or only its start. So the
/// file is rewritten only when the editor showed all of it, and never when
/// somebody else changed it meanwhile. Otherwise an edit changes only the card.
public struct NoteBody: Sendable, Equatable {
    public let file: URL
    /// What the note shows: the card's text, or else `source`.
    public let text: String
    /// What the card's text was made from: the typed file or the transcript.
    public let source: String
    /// `refined_text` as read; nil when it is empty.
    public let refined: String?
    /// The typed file as read; nil for other kinds and when it is no text.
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

    /// `note` read with `more`: only then are its texts the bytes an edit has to give back.
    public init(_ note: LibraryNote, file: URL) {
        self.init(file: file, text: note.shownText ?? "", source: note.text ?? note.live ?? "",
                  refined: note.refined.flatMap { $0.isEmpty ? nil : $0 }, fileText: note.typed)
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
    public func saving(_ new: String, title: String, with core: RustCore?, now: Date = Date()) throws -> NoteBody {
        guard isEditable else { throw NoteEdit.Failure.notSaved(code: "note_unreadable") }
        let rewritesFile = isFileBehind || fileText.map { Self.trimmed($0) == Self.trimmed(text) } ?? false
        let saved = try NoteEdit(file: file, text: new, refinedWas: refined, typedWas: rewritesFile ? fileText : nil,
                                 title: title, summary: new, retitle: isTyped, now: now).save(with: core)
        guard rewritesFile, !saved.is_file_behind else {
            return NoteBody(file: file, text: new, source: source, refined: new, fileText: fileText,
                            isFileBehind: rewritesFile)
        }
        return NoteBody(file: file, text: new, source: Self.trimmed(new), refined: new, fileText: new)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
