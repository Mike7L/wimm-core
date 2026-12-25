import Foundation
import WimmDomain

public protocol FileRepositoryProtocol: Sendable {
    func recordings(order: FileRepository.Order, limit: Int?) async -> [URL]
    func invalidateCache() async
}

public extension FileRepositoryProtocol {
    func recordings(order: FileRepository.Order = .ascending, limit: Int? = nil) async -> [URL] {
        return await recordings(order: order, limit: limit)
    }
}

@preconcurrency public protocol MetadataRepositoryProtocol: Sendable {
    func transcriptionInfo(for file: URL) async -> MetadataRepository.TranscriptionInfo
    func metadata(for file: URL) async -> sending [String: Any]
    func metadataAndNoteCard(for file: URL) async -> sending ([String: Any], NoteCard?)
    /// One sidecar read for journal construction. `searchText` is empty when
    /// the caller does not search metadata; it is the file's own UTF-8, not a
    /// second encoding of the parsed dictionary.
    func metadataForBuild(
        for file: URL,
        includeSearchText: Bool
    ) async -> sending (dictionary: [String: Any], noteCard: NoteCard?, searchText: String)
    func existingNoteCard(for file: URL) async -> NoteCard?
    func naiveNoteCard(for file: URL, transcript: String) async -> NoteCard?
}

public extension MetadataRepositoryProtocol {
    func metadataForBuild(
        for file: URL,
        includeSearchText: Bool
    ) async -> sending (dictionary: [String: Any], noteCard: NoteCard?, searchText: String) {
        let (dictionary, noteCard) = await metadataAndNoteCard(for: file)
        let searchText = includeSearchText ? NoteBuilder.searchableMetadataText(from: dictionary) : ""
        return (dictionary, noteCard, searchText)
    }
}

public protocol TranscriptRepositoryProtocol: Sendable {
    func textOfRecord(for file: URL) async -> String?
    func transcriptText(for file: URL) async -> String?
    func localTranscriptText(for file: URL) async -> String?
}
