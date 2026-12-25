import Foundation
import WimmInfrastructure
import Combine
import WimmTranscription
import WimmDomain

// MARK: - Mock Repositories for Refactoring

public actor MockFileRepository: FileRepositoryProtocol {
    public var recordingsToReturn: [URL] = []

    public init() {}
    public func setRecordings(_ urls: [URL]) {
        self.recordingsToReturn = urls
    }
    
    public func recordings(order: FileRepository.Order, limit: Int?) -> [URL] {
        return recordingsToReturn
    }
    public func invalidateCache() async {}
}

public actor MockMetadataRepository: @preconcurrency MetadataRepositoryProtocol {
    public var metadataToReturn: [URL: [String: Any]] = [:]
    public var transcriptionInfoToReturn: [URL: MetadataRepository.TranscriptionInfo] = [:]
    public var existingNoteCardToReturn: [URL: NoteCard] = [:]

    public init() {}
    public func transcriptionInfo(for file: URL) -> MetadataRepository.TranscriptionInfo {
        return transcriptionInfoToReturn[file] ?? MetadataRepository.TranscriptionInfo(provider: nil, model: nil, hasRaw: false)
    }
    public func metadata(for file: URL) -> sending [String: Any] {
        nonisolated(unsafe) let result = metadataToReturn[file] ?? [:]
        return result
    }
    public func metadataAndNoteCard(for file: URL) -> sending ([String: Any], NoteCard?) {
        nonisolated(unsafe) let meta = metadataToReturn[file] ?? [:]
        let card = existingNoteCardToReturn[file]
        return (meta, card)
    }
    public func existingNoteCard(for file: URL) -> NoteCard? {
        return existingNoteCardToReturn[file]
    }
    public func naiveNoteCard(for file: URL, transcript: String) async -> NoteCard? { return nil }
}

public actor MockTranscriptRepository: TranscriptRepositoryProtocol {
    public var textsToReturn: [URL: String] = [:]
    public var localTextsToReturn: [URL: String] = [:]

    public init() {}
    public func textOfRecord(for file: URL) -> String? {
        return textsToReturn[file]
    }
    public func transcriptText(for file: URL) -> String? {
        return textsToReturn[file]
    }
    public func localTranscriptText(for file: URL) -> String? {
        return localTextsToReturn[file]
    }
}

