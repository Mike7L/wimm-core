import SwiftUI
import WimmDomain
import WimmDocumentUI
import WimmInfrastructure

/// The narrow subset of library notes referenced by one document's citations or
/// inline images. Keeping only these in `StudioDocumentView` ensures saving or
/// transcribing a new (uncited) note never invalidates the document view or
/// diffs the full library dictionary across every materialized block.
struct StudioDocumentCitedNotes: Equatable, Sendable {
    struct References: Equatable, Sendable {
        let metadataNames: [String]
        let inlineURLPaths: [String]

        static let empty = References(metadataNames: [], inlineURLPaths: [])

        static func extract(from document: PersonalDocument?, baseURL: URL?) -> References {
            guard let document else { return .empty }
            var metaSet: Set<String> = []
            var metaNames: [String] = []
            var urlSet: Set<String> = []
            var urlPaths: [String] = []
            for block in document.blocks {
                for source in document.sources(in: block) {
                    let name = (source.target as NSString).lastPathComponent
                    if metaSet.insert(name).inserted { metaNames.append(name) }
                }
                if let url = DocumentMediaGallery.inlineImageURL(document.displayMarkdown(for: block), baseURL: baseURL) {
                    let key = URL(fileURLWithPath: url.path).standardizedFileURL.path
                    if urlSet.insert(key).inserted { urlPaths.append(key) }
                }
            }
            return References(metadataNames: metaNames, inlineURLPaths: urlPaths)
        }
    }

    var byMetadataName: [String: StudioLibraryNote] = [:]
    var byInlineURLPath: [String: StudioLibraryNote] = [:]

    static let empty = StudioDocumentCitedNotes()

    static func resolve(
        references: References,
        notesByMetadataName: [String: StudioLibraryNote],
        notesByURLPath: [String: StudioLibraryNote]
    ) -> StudioDocumentCitedNotes {
        var byMeta: [String: StudioLibraryNote] = [:]
        byMeta.reserveCapacity(references.metadataNames.count)
        for name in references.metadataNames {
            if let note = notesByMetadataName[name] { byMeta[name] = note }
        }
        var byURL: [String: StudioLibraryNote] = [:]
        byURL.reserveCapacity(references.inlineURLPaths.count)
        for path in references.inlineURLPaths {
            if let note = notesByURLPath[path] { byURL[path] = note }
        }
        return StudioDocumentCitedNotes(byMetadataName: byMeta, byInlineURLPath: byURL)
    }

    func entries(for sourceNames: [String]) -> [StudioLibraryNote] {
        var seen: Set<URL> = []
        return sourceNames.compactMap { byMetadataName[$0] }.filter { seen.insert($0.fileURL).inserted }
    }

    func inlineNote(for url: URL) -> StudioLibraryNote? {
        guard url.isFileURL else { return nil }
        return byInlineURLPath[URL(fileURLWithPath: url.path).standardizedFileURL.path]
    }
}

/// Resolve only this visible block's citations; never retain or diff the full library.
struct StudioCitedImages: View {
    let entries: [StudioLibraryNote]
    let scale: CGFloat
    let onOpenNote: (StudioLibraryNote) -> Void
    struct ImageSource: Sendable {
        let url: URL
        let note: StudioLibraryNote
    }
    @State private var images: [ImageSource] = []

    var body: some View {
        Group { if !images.isEmpty {
            DocumentMediaGallery(urls: images.map(\.url), scale: scale, onOpen: { url in
                if let source = images.first(where: { $0.url == url }) { onOpenNote(source.note) }
            })
        } }
            .task(id: entries) {
                let entries = entries
                let result = await Task.detached(priority: .utility) {
                    let metadata = MetadataRepository(), transcripts = TranscriptRepository()
                    var images: [ImageSource] = [], seen: Set<URL> = []
                    for entry in entries {
                        guard !Task.isCancelled else { break }
                        let file = entry.fileURL
                        let note = await NoteBuilder.build(file: file, index: 0, metaRepo: metadata,
                                                           transcriptRepo: transcripts, includeSearchMetadata: false)
                        var candidates: [URL] = []
                        if AttachmentType(fromExtension: note.fileURL.pathExtension) == .image { candidates.append(note.fileURL) }
                        if let screenshot = note.screenshotURL { candidates.append(screenshot) }
                        for url in candidates where seen.insert(url).inserted { images.append(.init(url: url, note: entry)) }
                        if images.count >= 12 { break }
                    }
                    return Array(images.prefix(12))
                }.value
                guard !Task.isCancelled else { return }
                images = result
            }
    }
}
