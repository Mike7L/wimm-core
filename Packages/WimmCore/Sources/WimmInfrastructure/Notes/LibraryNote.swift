import Foundation
import WimmDomain

/// One note as a window shows it (`view.rs` in the core): its texts, which of them is on the screen, and its state.
public struct LibraryNote: Decodable, Sendable, Equatable, Identifiable {
    /// Which name the sidecar has: `{base}.meta.json` or `{base}.metadata.json`.
    public enum Sidecar: String, Decodable, Sendable { case meta, metadata }

    /// Why there is text or none. The words for it are the app's.
    public enum State: String, Decodable, Sendable {
        case text, failed, skipped, unreadable
        case noSpeech = "no_speech", noText = "no_text"
    }

    public enum Shown: String, Decodable, Sendable { case refined, text, live }

    /// Who made the shown transcript.
    public enum Transcript: String, Decodable, Sendable { case live, local, cloud, other }

    public let file: String
    public let id: UUID
    public let date: Date
    public let kind: NoteContent.Kind
    public let sidecar: Sidecar?
    public let state: State
    public let shown: Shown?
    /// The text of record, trimmed.
    public let text: String?
    /// The card's text. Read with `more` it is exact, byte for byte, as an edit has to give it back.
    public let refined: String?
    /// What was heard while recording, unless it is the same words.
    public let live: String?
    /// The typed file, byte for byte, read with `more`; nil when it is not UTF-8.
    public let typed: String?
    /// When a person last changed `refined`.
    public let editedAt: Date?
    public let title: String?
    public let summary: String?
    /// In seconds.
    public let duration: Double?
    public let transcript: Transcript?
    public let preview: String?
    /// How many characters of `preview` are a Markdown heading.
    public let head: Int
    /// `iPhone · iPhone16,1 · AirPods`
    public let origin: String?
    /// Names of the note's pictures: a recording's screenshots, else the file itself.
    public let pictures: [String]
    /// The text may be pasted.
    public let isInsertable: Bool
    public let more: More?

    private enum CodingKeys: String, CodingKey {
        case file, id, date, kind, sidecar, state, shown, text, refined, live, typed, title, summary, duration, transcript
        case preview, head, origin, pictures, more
        case editedAt = "edited_at", isInsertable = "is_insertable"
    }

    /// The text on the screen; nil when `state` has to be told instead.
    public var shownText: String? {
        switch shown {
        case .refined: refined
        case .text: text
        case .live: live
        case nil: nil
        }
    }

    /// The file run of a recording has landed: with words, or with the verdict that there are none.
    public var hasFileRun: Bool { transcript == .local || transcript == .cloud || state == .noSpeech }

    /// What only an open note shows.
    public struct More: Decodable, Sendable, Equatable {
        public let addedAt: Date?
        public let documentText: String?
        public let ocrText: String?
        public let microphone: String?
        public let place: NoteLocation?
        public let share: NoteShareSource?
        public let speakers: Speakers?
        public let variants: [Variant]

        private enum CodingKeys: String, CodingKey {
            case microphone, place, share, speakers, variants
            case addedAt = "added_at", documentText = "document_text", ocrText = "ocr_text"
        }

        /// The text of a reading; that of the split by voice is put together here, where the voices have their names.
        public func text(of variant: Variant, speaker name: (Int) -> String) -> String {
            variant.text ?? SpeakerTurns.render(speakers?.turns ?? [], label: name)
        }
    }

    public struct Speakers: Decodable, Sendable, Equatable {
        /// A voice compared with the voices of known people; `card` is nil when none clearly won.
        public struct Voice: Decodable, Sendable, Equatable {
            public let voice: Int
            public let card: String?
            public let score: Double?
        }

        /// How many there are.
        public let speakers: Int
        public let turns: [SpeakerTurns.Turn]
        public let voices: [Voice]

        public func card(forVoice voice: Int) -> String? { voices.first { $0.voice == voice }?.card }
    }

    /// One reading of a note: what was heard while recording, a file run, one that was replaced.
    public struct Variant: Decodable, Sendable, Equatable, Identifiable {
        public enum Kind: String, Decodable, Sendable {
            /// The present run, of unknown make.
            case current
            case realtime, speakers, local, cloud
            /// A replaced run that is not the newest of its kind.
            case previous
        }

        public let id: String
        public let kind: Kind
        /// Nil for `speakers`: ask `More.text(of:speaker:)`.
        public let text: String?
        public let provider: String?
        public let model: String?
        public let date: Date?
        /// The run the note's text was made from.
        public let isCurrent: Bool

        private enum CodingKeys: String, CodingKey {
            case id, kind, text, provider, model, date
            case isCurrent = "is_current"
        }
    }

    /// Reads one note of the library or of its Trash on the caller's thread. Nil: there is no such note.
    public static func read(_ file: URL, more: Bool = false, core: RustCore? = .current) throws -> LibraryNote? {
        guard let core else { throw NoteReadError(code: "no_core") }
        let isTrashed = file.deletingLastPathComponent().lastPathComponent == "Trash"
        do {
            return try core.ask("note_view", ["folder": (isTrashed ? LibraryView.Folder.trash : .recordings).rawValue,
                                              "file": file.lastPathComponent, "more": more])
        } catch let refusal as CoreRefusal where refusal.reason == "note_missing" {
            return nil
        }
    }
}

extension NoteLocation: Decodable {
    private enum CodingKeys: String, CodingKey {
        case latitude, longitude, accuracy, source
        case fixedAt = "fixed_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let place = NoteLocation(
            latitude: try fields.decode(Double.self, forKey: .latitude), longitude: try fields.decode(Double.self, forKey: .longitude),
            accuracy: try fields.decodeIfPresent(Double.self, forKey: .accuracy),
            source: Source(rawValue: try fields.decode(String.self, forKey: .source)) ?? .device,
            fixedAt: try fields.decodeIfPresent(Date.self, forKey: .fixedAt)) else {
            throw DecodingError.dataCorruptedError(forKey: .latitude, in: fields, debugDescription: "not on the globe")
        }
        self = place
    }
}

extension NoteShareSource: Decodable {
    private enum CodingKeys: String, CodingKey {
        case app, url, title, date
        case fileName = "file_name", dateBasis = "date_basis", sharedAt = "shared_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(app: try fields.decodeIfPresent(String.self, forKey: .app),
                  // As stored: what is no address is left out.
                  url: try fields.decodeIfPresent(String.self, forKey: .url).flatMap(URL.init(string:)),
                  fileName: try fields.decodeIfPresent(String.self, forKey: .fileName),
                  title: try fields.decodeIfPresent(String.self, forKey: .title),
                  date: try fields.decodeIfPresent(Date.self, forKey: .date),
                  dateBasis: try fields.decodeIfPresent(String.self, forKey: .dateBasis).flatMap(DateBasis.init(rawValue:)),
                  sharedAt: try fields.decodeIfPresent(Date.self, forKey: .sharedAt))
    }
}
