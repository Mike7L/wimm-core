import Foundation
import WimmDomain

/// Agent-authored Markdown enters the ordinary library without a model call.
enum MarkdownNoteCapture {
    /// `identity` is one reserved before the call (`VoiceNoteCreate`): saving it
    /// again finishes a save its process did not live to finish, and never
    /// touches a note that already has its sidecar.
    static func save(title: String, markdown: String, directory: URL, date: Date,
                     identity reserved: RecordingIdentity? = nil, channel: String? = nil,
                     extraOrigin: [String: String] = [:]) throws -> URL {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("title and markdown must be non-empty")
        }
        guard title.utf8.count <= 1_000, markdown.utf8.count <= 1_000_000 else {
            throw Failure("title exceeds 1,000 bytes or markdown exceeds 1,000,000 bytes")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = reserved ?? RecordingIdentity(createdAt: date)
        var file = directory.appendingPathComponent(identity.fileName(extension: "md", idLength: 32))
        var wrote = true
        if reserved == nil {
            try Data(markdown.utf8).write(to: file, options: .withoutOverwriting)
        } else if FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path) {
            wrote = false
        } else {
            // Only this reservation's name: whatever is there is its own torn write.
            try Data(markdown.utf8).write(to: file, options: .atomic)
        }
        do {
            // Use the same URL spelling as FileRepository's listing. Foundation
            // can spell /var differently here even after resolving symlinks;
            // recall ids are path-based, so the returned id must match the reader.
            file = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent == file.lastPathComponent } ?? file
            // The caller's extra keys never stand in for `source` or `channel`.
            var origin = extraOrigin.filter { $0.key != "source" && $0.key != "channel" }
            origin["source"] = "agent-discussion"
            if let channel { origin["channel"] = channel }
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { metadata in
                guard metadata[RecordingIdentity.metadataKey] == nil else { return false }
                metadata[RecordingIdentity.metadataKey] = identity.id.uuidString
                metadata[RecordingIdentity.createdAtMetadataKey] = ISO8601.string(from: identity.createdAt)
                metadata[RecordingIdentity.fileExtensionMetadataKey] = "md"
                metadata["title"] = title
                metadata["origin"] = origin
                // The file is the body (NoteContent); a second copy here would go stale.
                metadata["document"] = ["title": title]
                return true
            }
        } catch {
            if wrote { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        return file
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
