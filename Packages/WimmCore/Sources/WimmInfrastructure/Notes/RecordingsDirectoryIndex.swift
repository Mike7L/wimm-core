import Foundation
import WimmDomain

/// One-shot snapshot of recording directory contents, built with a single
/// `contentsOfDirectory` per directory. Lets batch note building (journal
/// rebuild over thousands of notes) resolve screenshot/sidecar existence via
/// O(1) set lookups instead of per-note `fileExists`/directory scans.
public struct RecordingsDirectoryIndex: Sendable {
    private struct DirectoryEntry: Sendable {
        let filenames: Set<String>
    }

    private let entries: [String: DirectoryEntry]

    public init(directories: [URL]) {
        var listings: [URL: [String]] = [:]
        for dir in directories {
            let standardized = dir.standardizedFileURL
            guard listings[standardized] == nil,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
            listings[standardized] = names
        }
        self.init(directoryFilenames: listings)
    }

    /// Reuse a listing already acquired by the batch owner.
    public init(directoryFilenames: [URL: [String]]) {
        var entries: [String: DirectoryEntry] = [:]
        for (dir, names) in directoryFilenames {
            let standardizedPath = dir.standardizedFileURL.path
            guard entries[standardizedPath] == nil else { continue }
            entries[standardizedPath] = DirectoryEntry(filenames: Set(names))
        }
        self.entries = entries
    }

    public func fileURLs(in directory: URL) -> [URL]? {
        entries[directory.standardizedFileURL.path]?.filenames.map { directory.appendingPathComponent($0) }
    }

    /// `FileStore.allScreenshotURLs` for a directory this index covers (it
    /// still asks the disk: case-insensitive names and broken symlinks behave
    /// as there).
    public func allScreenshotURLs(forRecordingURL recording: URL) -> [URL] {
        guard covers(directoryOf: recording) else { return [] }
        return FileStore.allScreenshotURLs(forRecordingURL: recording)
    }

    /// Whether the index covers the directory containing `url`.
    public func covers(directoryOf url: URL) -> Bool {
        entries[url.deletingLastPathComponent().standardizedFileURL.path] != nil
    }

    public func contains(_ url: URL) -> Bool {
        entries[url.deletingLastPathComponent().standardizedFileURL.path]?
            .filenames.contains(url.lastPathComponent) ?? false
    }

    /// Mirrors `FileStore.allScreenshotURLs(forRecordingURL:).first` semantics:
    /// main "{base}.heic", else "{base}_screen1.heic" — without touching the filesystem.
    public func firstScreenshotURL(forRecordingURL recording: URL) -> URL? {
        let dir = recording.deletingLastPathComponent()
        guard let entry = entries[dir.standardizedFileURL.path] else { return nil }
        let base = recording.deletingPathExtension().lastPathComponent

        let main = "\(base).heic"
        if entry.filenames.contains(main) { return dir.appendingPathComponent(main) }

        let firstScreen = "\(base)_screen1.heic"
        if entry.filenames.contains(firstScreen) { return dir.appendingPathComponent(firstScreen) }
        return nil
    }
}
