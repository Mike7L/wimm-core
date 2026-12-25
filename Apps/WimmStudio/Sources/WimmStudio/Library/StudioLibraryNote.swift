import Foundation
import WimmDomain
import WimmInfrastructure

/// A row of the library (`LibraryRow`) with the folder it is in: one immutable object per note, shared by the lists,
/// both link indexes and the panels. Its URLs are made on demand, because a stored `URL` takes about 0.5 KB.
final class StudioLibraryNote: Identifiable, Equatable, Sendable {
    let row: LibraryRow
    /// The path of `Recordings` or of the Trash.
    let folder: String

    init(_ row: LibraryRow, in folder: String) { self.row = row; self.folder = folder }

    var id: UUID { row.id }
    var fileName: String { row.file }
    var fileURL: URL { StudioNotePath.url(folder, row.file) }
    var absoluteDate: Date { row.date }
    var contentKind: NoteContent.Kind { row.kind }
    var minutes: Double { row.minutes }

    /// The same label the HUD shows.
    var studioTitle: String { row.preview ?? StudioNoteLabel.fallback(kind: row.kind, date: row.date) }
    /// How many characters of `studioTitle` are a Markdown heading, which the list shows bold and without its `#`.
    var headLength: Int { row.head }

    /// Nil for a note without a sidecar.
    var metadataName: String? {
        switch row.sidecar {
        case .meta: StudioNotePath.withoutExtension(row.file) + ".meta.json"
        case .metadata: StudioNotePath.withoutExtension(row.file) + ".metadata.json"
        case nil: nil
        }
    }
    var metadataURL: URL? { metadataName.map { StudioNotePath.url(folder, $0) } }

    var kind: StudioTimeline.Kind {
        switch row.kind {
        case .audio: .voice
        case .image: .image
        case .pdf: .pdf
        case .text, .document: .text
        }
    }

    static func == (lhs: StudioLibraryNote, rhs: StudioLibraryNote) -> Bool {
        lhs === rhs || (lhs.row == rhs.row && lhs.folder == rhs.folder)
    }
}

enum StudioNotePath {
    /// Spelled as a listing of the folder spells it, so that both name one file.
    static func folder(_ folder: LibraryView.Folder) -> String {
        StoragePaths.listingForm(of: folder == .trash ? FileStore.trashDirectory() : FileStore.recordingsDirectory()).path
    }

    /// `NSURL` writes a `;` in a name as `%3B`, as a listing does.
    static func url(_ folder: String, _ name: String) -> URL { NSURL(fileURLWithPath: folder + "/" + name, isDirectory: false) as URL }

    /// `Wimm_x.m4a` → `Wimm_x`, cut where `URL` cuts it.
    static func withoutExtension(_ name: String) -> String {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.utf8.startIndex,
              name.utf8.index(after: dot) != name.utf8.endIndex else { return name }
        return String(name[..<dot])
    }
}
