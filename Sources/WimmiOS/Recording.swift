#if os(iOS)
import Foundation
import WimmDomain
import WimmInfrastructure

/// Everything the list and the nearby tiles need for a note.
struct Recording: Identifiable, Equatable, Sendable {
    let id: String
    let fileURL: URL
    let timestamp: Date
    let durationSeconds: Double
    let titlePreview: String
    let facets: RecordingFacets

    init(fileURL: URL, timestamp: Date, durationSeconds: Double, titlePreview: String, facets: RecordingFacets) {
        id = fileURL.lastPathComponent
        self.fileURL = fileURL
        self.timestamp = timestamp
        self.durationSeconds = durationSeconds
        self.titlePreview = titlePreview
        self.facets = facets
    }

    init(_ row: LibraryRow, in folder: URL) {
        self.init(fileURL: folder.appendingPathComponent(row.file, isDirectory: false), timestamp: row.date, durationSeconds: row.duration ?? 0,
                  titlePreview: row.preview ?? "", facets: RecordingFacets(row))
    }

    var mediaKind: NoteContent.Kind { NoteContent.kind(of: fileURL) }

    var displayTitle: String {
        if !titlePreview.isEmpty { return titlePreview }
        let type: String
        switch mediaKind {
        case .audio: type = L10n.iOS.Recording.title
        case .image: type = L10n.iOS.Recording.titlePhoto
        case .text: type = L10n.iOS.Recording.titleNote
        case .pdf, .document: type = L10n.iOS.Recording.titleDocument
        }
        return "\(type) · \(timestamp.formatted(date: .omitted, time: .shortened))"
    }

    /// Keep a row in its day section during reprocessing. Moving it to Today
    /// and back under a live SwiftUI List used to crash UICollectionView.
    func updating(_ previous: Recording) -> Recording {
        Recording(fileURL: fileURL, timestamp: previous.timestamp,
                  durationSeconds: durationSeconds > 0 ? durationSeconds : previous.durationSeconds,
                  titlePreview: titlePreview, facets: facets)
    }

    /// The core counts a page in the same order.
    static func precedes(_ lhs: Recording, _ rhs: Recording) -> Bool {
        lhs.timestamp == rhs.timestamp ? lhs.id > rhs.id : lhs.timestamp > rhs.timestamp
    }
}
#endif
