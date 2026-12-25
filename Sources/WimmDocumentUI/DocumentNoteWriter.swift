import Foundation
import WimmDomain
import WimmInfrastructure

/// Writes an ordinary durable library note and appends its document anchor.
public enum DocumentNoteWriter {
    public static func create(after block: PersonalDocument.Block, text: String, plainBlockText: String,
                              document: PersonalDocument, documentURL: URL) async throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        // Asked first: without the core no note is left that points nowhere.
        let comments = try DocumentCommentStore(document: documentURL)
        let selector = try await tail(of: plainBlockText).selector()
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        let identity = RecordingIdentity()
        let noteURL = FileStore.newRecordingURL(identity: identity, extension: "txt")
        try Data(trimmed.utf8).write(to: noteURL, options: .atomic)

        let section = document.section(of: block)
        let firstLine = String(trimmed.split(whereSeparator: \.isNewline).first ?? Substring(trimmed)).prefix(80)
        identity.persist(for: noteURL, with: [
            "title": String(firstLine),
            "origin": [
                "source": "personal-document",
                "doc": comments.doc,
                "section": section?.id ?? "",
                "heading": section?.heading ?? "",
                "quote": selector.quote,
            ],
        ])

        let sidecarRel = StoragePaths.relativePath(for: FileStore.metadataURL(forRecordingURL: noteURL))
        let target = CommentTarget(documentURL: documentURL, section: section?.id, heading: section?.heading, selector: selector)
        try await comments.add(on: target, text: trimmed, reaction: "📝", via: "note:\(sidecarRel)")
        DeviceLocation.stampCurrent(for: noteURL)
        return noteURL
    }

    /// The last sentence of a paragraph, else its last characters: what a comment on the whole paragraph quotes.
    public static func tail(of plainText: String) -> QuotedText {
        let length = (plainText as NSString).length, last = min(length, 64)
        let sentence = length > 0 ? TextUnits.sentence(at: length - 1, in: plainText) : nil
        return QuotedText(sentence ?? NSRange(location: length - last, length: last), of: plainText)
    }
}
