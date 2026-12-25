import Foundation
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

extension StudioLibraryNote {
    /// A row of a note that need not exist.
    static func sample(_ path: String, at date: Date = Date(), preview: String? = nil, id: UUID = UUID()) -> StudioLibraryNote {
        let file = URL(fileURLWithPath: path)
        return StudioLibraryNote(LibraryRow(file: file.lastPathComponent, id: id, date: date, kind: NoteContent.kind(of: file),
                                            sidecar: .meta, preview: preview),
                                 in: file.deletingLastPathComponent().path)
    }
}

extension LibraryNote {
    /// A note as the core answers it, with these fields in place of an empty note's.
    static func sample(_ file: String, at date: Date = Date(), _ fields: [String: Any] = [:]) throws -> LibraryNote {
        let empty: [String: Any] = [
            "file": file, "id": UUID().uuidString, "date": Int(date.timeIntervalSince1970 * 1000),
            "kind": NoteContent.kind(of: URL(fileURLWithPath: file)).rawValue, "state": "no_text", "head": 0,
            "pictures": [String](), "is_insertable": false,
        ]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(LibraryNote.self, from: JSONSerialization.data(withJSONObject: empty.merging(fields) { $1 }))
    }
}
