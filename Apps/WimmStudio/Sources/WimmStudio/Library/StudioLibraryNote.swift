import Foundation
import WimmDomain
import WimmInfrastructure

/// The timeline needs no transcript, attachment text or searchable sidecar JSON.
///
/// One immutable object per note, shared by the list, the store's table, both
/// link indexes and the panels' models (a reference each, not a copy). The file
/// is kept as its path: a stored `URL` cost ~0.5 KB a note with its Foundation
/// caches, two of them a note. `fileURL` and `metadataURL` are made on demand;
/// code that only needs a name reads `fileName` / `metadataName`.
final class StudioLibraryNote: Identifiable, Equatable, Sendable {
    /// Where `Note.metadataURL` points, without storing it.
    enum Sidecar: Equatable, Sendable {
        case none
        /// `{base}.meta.json` beside the file.
        case primary
        /// `{base}.metadata.json` beside the file.
        case legacy
        /// Anywhere else: its path.
        case other(String)
    }

    let id: UUID
    let path: String
    let sidecar: Sidecar
    let absoluteDate: Date
    /// `StudioNoteLabel.title`, the same label the HUD shows.
    let studioTitle: String
    /// How much of `studioTitle` is the text's first line when that line is a
    /// Markdown heading (`StudioNoteLabel.headingLength`); 0 otherwise. The list
    /// shows that part bold, without its `#`.
    let headLength: Int
    let kind: StudioTimeline.Kind
    let contentKind: NoteContent.Kind
    let minutes: Double

    convenience init(_ note: Note) { self.init(note, path: note.fileURL.path) }

    /// `path`: the note's file as the caller already names it.
    init(_ note: Note, path: String) {
        id = note.id; self.path = path
        if let metadata = note.metadataURL?.path {
            let base = StudioNotePath.withoutExtension(path)
            sidecar = metadata == base + ".meta.json" ? .primary
                : metadata == base + ".metadata.json" ? .legacy : .other(metadata)
        } else {
            sidecar = .none
        }
        absoluteDate = note.absoluteDate
        let title = String(note.studioTitle.prefix(200))
        studioTitle = title
        headLength = StudioNoteLabel.headingLength(text: note.refinedText ?? note.text, title: title)
        let kind = StudioTimeline.Kind.classify(note)
        self.kind = kind
        contentKind = note.contentKind
        minutes = StudioTimeline.minutes(of: note, kind: kind)
    }

    /// A note as `StudioLibraryCache` kept it.
    init(id: UUID, path: String, sidecar: Sidecar, absoluteDate: Date, studioTitle: String, headLength: Int = 0,
         kind: StudioTimeline.Kind, contentKind: NoteContent.Kind, minutes: Double) {
        self.id = id; self.path = path; self.sidecar = sidecar; self.absoluteDate = absoluteDate
        self.studioTitle = studioTitle; self.headLength = headLength
        self.kind = kind; self.contentKind = contentKind; self.minutes = minutes
    }

    var fileURL: URL { StudioNotePath.url(path) }
    var fileName: String { StudioNotePath.name(of: path) }

    var metadataPath: String? {
        switch sidecar {
        case .none: nil
        case .primary: StudioNotePath.withoutExtension(path) + ".meta.json"
        case .legacy: StudioNotePath.withoutExtension(path) + ".metadata.json"
        case .other(let path): path
        }
    }
    var metadataURL: URL? { metadataPath.map(StudioNotePath.url) }
    var metadataName: String? { metadataPath.map(StudioNotePath.name(of:)) }

    static func == (lhs: StudioLibraryNote, rhs: StudioLibraryNote) -> Bool {
        lhs === rhs || (lhs.id == rhs.id && lhs.path == rhs.path && lhs.sidecar == rhs.sidecar
                        && lhs.absoluteDate == rhs.absoluteDate && lhs.studioTitle == rhs.studioTitle
                        && lhs.headLength == rhs.headLength
                        && lhs.kind == rhs.kind && lhs.contentKind == rhs.contentKind && lhs.minutes == rhs.minutes)
    }
}

/// A note file's path read as text, the way `URL` cuts it for a file name with
/// an ordinary extension (`…/Wimm_x.m4a`), without making a `URL`.
enum StudioNotePath {
    /// The file's `URL` spelled as `FileRepository` lists it (`NSURL`: a `;`
    /// in a name is `%3B` there), so a note equals its listed file.
    static func url(_ path: String) -> URL { NSURL(fileURLWithPath: path, isDirectory: false) as URL }

    /// What follows the last `/`.
    static func name(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return path }
        return String(path[path.utf8.index(after: slash)...])
    }

    /// The folder, without a trailing `/`.
    static func directory(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(path[..<slash])
    }

    /// `path` (or a bare name) up to its extension: `…/Wimm_x.m4a` → `…/Wimm_x`.
    static func withoutExtension(_ path: String) -> String {
        let bytes = path.utf8
        let nameStart = bytes.lastIndex(of: UInt8(ascii: "/")).map { bytes.index(after: $0) } ?? bytes.startIndex
        guard let dot = bytes[nameStart...].lastIndex(of: UInt8(ascii: ".")), dot != nameStart,
              bytes.index(after: dot) != bytes.endIndex else { return path }
        return String(path[..<dot])
    }
}

/// What a note was built from, as one comparable value: the stamps
/// (modification time, size, inode, birth time) of its file, of its sidecar and
/// of the legacy `_mini` sidecar. A changed, replaced, added or removed file
/// gives another value.
struct StudioNoteStamps: Equatable, Sendable {
    let low: UInt64
    let high: UInt64
}
