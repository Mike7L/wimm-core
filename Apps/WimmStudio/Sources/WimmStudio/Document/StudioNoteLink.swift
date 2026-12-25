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
        var result: [String: StudioLibraryNote] = [:], folders: [String: String] = [:]
        result.reserveCapacity(notes.count * 2)
        for note in notes {
            // Standardized once a folder: the disk is asked for it.
            let folder = folders[note.folder] ?? URL(fileURLWithPath: note.folder).standardizedFileURL.path
            folders[note.folder] = folder
            result[folder + "/" + note.fileName] = note
            result[folder + "/" + sidecarName(of: note)] = note
        }
        return result
    }

    /// Two notes with one sidecar: the older one has it.
    static func indexByMetadataName(_ notes: [StudioLibraryNote]) -> [String: StudioLibraryNote] {
        Dictionary(notes.map { (sidecarName(of: $0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The one it has, else the one it would get.
    static func sidecarName(of note: StudioLibraryNote) -> String {
        note.metadataName ?? StudioNotePath.withoutExtension(note.fileName) + ".meta.json"
    }

    static func referenceURL(_ via: String) -> URL? {
        guard let prefix = ["note:", "voice:"].first(where: { via.hasPrefix($0) }) else { return nil }
        let raw = String(via.dropFirst(prefix.count)).components(separatedBy: "#")[0]
        return FileStore.resolveStoredPath(raw)
    }
}
