#if os(iOS)
import Foundation
import WimmDomain
import WimmInfrastructure

/// Everything the list, search and nearby tiles need for a note.
struct Recording: Identifiable, Sendable {
    let id: String
    let fileURL: URL
    let timestamp: Date
    let durationSeconds: Double
    let note: NoteCard?
    let titlePreview: String
    let facets: RecordingFacets

    init(fileURL: URL, timestamp: Date, durationSeconds: Double, note: NoteCard?,
         titlePreview: String, facets: RecordingFacets) {
        id = fileURL.lastPathComponent
        self.fileURL = fileURL
        self.timestamp = timestamp
        self.durationSeconds = durationSeconds
        self.note = note
        self.titlePreview = titlePreview
        self.facets = facets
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
                  note: note, titlePreview: titlePreview, facets: facets)
    }

    static func precedes(_ lhs: Recording, _ rhs: Recording) -> Bool {
        lhs.timestamp == rhs.timestamp ? lhs.id < rhs.id : lhs.timestamp > rhs.timestamp
    }
}

/// Single-note publication and a full page use the same projection. Neither
/// opens an audio asset or searches the folder for unused screenshot URLs.
struct RecordingReader: Sendable {
    private let metadata = MetadataRepository()
    private let transcripts = TranscriptRepository()

    func read(_ url: URL) async -> Recording {
        let (sidecar, card) = await metadata.metadataAndNoteCard(for: url)
        let facets = RecordingFacets.read(url, sidecar: sidecar)
        let duration = sidecar["duration"] as? Double
        let note = await NoteBuilder.build(file: url, index: 0, metaRepo: metadata,
                                           transcriptRepo: transcripts, includeSearchMetadata: false,
                                           includeScreenshot: false, prefetchedSidecar: (sidecar, card))
        let seconds = duration ?? note.duration
        // NoteBuilder uses the capture date in the filename, even when
        // import or iCloud created the file on this phone much later.
        return Recording(fileURL: url, timestamp: note.fileCreated,
                         durationSeconds: seconds.isFinite && seconds > 0 ? seconds : 0,
                         note: card, titlePreview: note.displayTitle(fallback: ""), facets: facets)
    }
}
#endif
