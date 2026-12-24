import Foundation
import WimmDomain

/// The user's edit of a note's text, saved by the Rust core
/// (`Rust/crates/wimm-core/src/note_edit.rs`). It works in private mode too:
/// nothing is sent and no note is given out.
public struct NoteEdit: RustCoreRequest, Sendable {
    public enum Failure: LocalizedError, Equatable {
        /// The note is not what the editor started from, or is gone.
        case changedElsewhere
        /// The core's error code, or `no_core` where there is none (the simulator).
        case notSaved(code: String)

        public var errorDescription: String? {
            switch self {
            case .changedElsewhere: "Заметка изменилась в другом окне. Скопируйте свою правку и откройте заметку заново."
            case .notSaved(let code): "Правка не сохранена (\(code))."
            }
        }
    }

    public struct Saved: Decodable, Sendable {
        /// The edit is in the card and could not be written to the note's file.
        /// The next edit, from this text and the same `typed_was`, writes it.
        public let is_file_behind: Bool
    }

    public let op = "note_edit"
    let file: String
    let text: String
    let refined_was: String?
    let typed_was: String?
    let title: String
    let summary: String
    let retitle: Bool
    let edited_at: Double

    /// `refinedWas` is the card's text as the editor read it. `typedWas` is the
    /// text of the note's file, if the file is to be rewritten too. `title` and
    /// `summary` are for a note without a card; `retitle` replaces those of the card.
    public init(file: URL, text: String, refinedWas: String?, typedWas: String? = nil,
                title: String, summary: String, retitle: Bool = false, now: Date = Date()) {
        self.file = file.lastPathComponent
        self.text = text
        refined_was = refinedWas
        typed_was = typedWas
        self.title = title
        self.summary = summary
        self.retitle = retitle
        edited_at = now.timeIntervalSinceReferenceDate
    }

    @discardableResult
    public func save(with core: RustCore?) throws -> Saved {
        guard let core else { throw Failure.notSaved(code: "no_core") }
        do {
            return try core.call(self)
        } catch let error as NoteReadError {
            let isStale = ["note_changed", "note_missing"].contains(error.code)
            throw isStale ? Failure.changedElsewhere : .notSaved(code: error.code)
        }
    }
}
