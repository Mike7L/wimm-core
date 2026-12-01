import Foundation
import WimmDomain
import WimmInfrastructure

enum StudioNoteLink {
    /// Resolve by full path, not basename: an unrelated file can share a note's name.
    static func resolve(_ url: URL, in index: [String: StudioLibraryNote]) -> StudioLibraryNote? {
        guard url.isFileURL else { return nil }
        return index[URL(fileURLWithPath: url.path).standardizedFileURL.path]
    }

    static func index(_ notes: [StudioLibraryNote]) -> [String: StudioLibraryNote] {
        var result: [String: StudioLibraryNote] = [:]
        result.reserveCapacity(notes.count * 2)
        for note in notes {
            result[note.fileURL.standardizedFileURL.path] = note
            let metadata = note.metadataURL ?? defaultMetadataURL(for: note.fileURL)
            result[metadata.standardizedFileURL.path] = note
        }
        return result
    }

    static func indexByMetadataName(_ notes: [StudioLibraryNote]) -> [String: StudioLibraryNote] {
        var result: [String: StudioLibraryNote] = [:]
        result.reserveCapacity(notes.count)
        for note in notes {
            let name = note.metadataURL?.lastPathComponent
                ?? (note.fileURL.deletingPathExtension().lastPathComponent + ".meta.json")
            if result[name] == nil { result[name] = note }
        }
        return result
    }

    private static func defaultMetadataURL(for fileURL: URL) -> URL {
        let base = fileURL.deletingPathExtension().lastPathComponent
        return fileURL.deletingLastPathComponent().appendingPathComponent("\(base).meta.json")
    }

    static func referenceURL(_ via: String) -> URL? {
        guard let prefix = ["note:", "voice:"].first(where: { via.hasPrefix($0) }) else { return nil }
        let raw = String(via.dropFirst(prefix.count)).components(separatedBy: "#")[0]
        return FileStore.resolveStoredPath(raw)
    }
}
