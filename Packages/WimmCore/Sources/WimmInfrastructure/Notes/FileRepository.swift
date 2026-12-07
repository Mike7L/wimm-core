import Foundation
import Darwin
import WimmDomain

/// Handles file listing and basic file operations for recordings.
public actor FileRepository: FileRepositoryProtocol {
    public enum Order: Sendable { case ascending, descending }

    public struct FileAssets: Sendable {
        public let screenshotURL: URL?
        public let metadataURL: URL?

        public init(screenshotURL: URL?, metadataURL: URL?) {
            self.screenshotURL = screenshotURL
            self.metadataURL = metadataURL
        }
    }

    private let fileManager = FileManager.default
    /// Nil: Recordings (plus the legacy folder). Set: only this flat folder, e.g. the
    /// library Trash, listed and grouped like Recordings.
    private let directory: URL?

    public init() { directory = nil }

    public init(directory: URL) { self.directory = directory }

    // MARK: - Recordings Listing
    
    /// Cache for recordings list to avoid repeated filesystem scans
    private var cachedRecordings: [URL]?
    private var cacheTimestamp: Date?
    private let cacheValidityDuration: TimeInterval = 1.0  // 1 second cache

    public func recordings(order: Order = .ascending, limit: Int? = nil) -> [URL] {
        var list = listRecordingsAscending()
        if order == .descending { list = Array(list.reversed()) }
        if let limit, limit < list.count { return Array(list.prefix(limit)) }
        return list
    }

    /// `recordings` as file paths, read fresh, with no `URL` made at all: a
    /// reader that keeps strings (Studio's library store) would otherwise pay
    /// for ~14k URL objects only to take `.path` of each.
    public func recordingPaths(order: Order = .ascending, limit: Int? = nil) -> [String] {
        var list = listNotesAscending().map(\.path)
        if order == .descending { list.reverse() }
        if let limit, limit < list.count { return Array(list.prefix(limit)) }
        return list
    }

    /// Thread-safe implementation of recordings listing (moved from FileStore for concurrency safety)
    private func listRecordingsAscending() -> [URL] {
        // Check cache validity
        if let cached = cachedRecordings,
           let timestamp = cacheTimestamp,
           Date().timeIntervalSince(timestamp) < cacheValidityDuration {
            return cached
        }

        // `NSURL` spells a file URL the way `contentsOfDirectory(at:)` does
        // (`;` as `%3B`), so a listed note's URL stays what it always was.
        let result = listNotesAscending().map {
            NSURL(fileURLWithPath: $0.path, isDirectory: $0.isDirectory) as URL
        }

        // Update cache
        cachedRecordings = result
        cacheTimestamp = Date()
        
        return result
    }

    /// A note file found by the listing.
    private struct Found: Sendable {
        let folder: String
        let name: String
        let isDirectory: Bool
        var path: String { folder + "/" + name }
    }

    /// The library's notes, oldest name first. Works on file names: a folder of
    /// ~30k entries listed as `URL`s cost ~50 MB and half a second per call to
    /// return ~14k notes, so a `URL` is made only for a note that is returned.
    private func listNotesAscending() -> [Found] {
        // The real path, as `contentsOfDirectory(at:)` names what it lists.
        let primary = StoragePaths.listingForm(of: directory ?? FileStore.recordingsDirectory()).path
        var files = Self.listedFiles(in: primary)

        // Include legacy only if it exists; the new location wins a name conflict.
        if directory == nil {
            let legacyDir = FileStore.legacyRecordingsDirectory()
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: legacyDir.path, isDirectory: &isDir), isDir.boolValue {
                let legacy = StoragePaths.listingForm(of: legacyDir).path
                if legacy != primary {
                    let taken = Set(files.map(\.name))
                    files += Self.listedFiles(in: legacy).filter { !taken.contains($0.name) }
                }
            }
        }
        return Self.groups(files).compactMap { Self.anchor(in: $0.files, base: $0.base)?.value }
    }

    /// The listed files of one folder (`isListed`), read with `readdir`. Hidden
    /// files are left out as `.skipsHiddenFiles` leaves them out: a leading dot,
    /// or the Finder's hidden flag.
    private static func listedFiles(in folder: String) -> [Listed<Found>] {
        guard let stream = opendir(folder) else { return [] }
        defer { closedir(stream) }
        let descriptor = dirfd(stream)
        var result: [Listed<Found>] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard !name.hasPrefix(".") else { continue }
            let parts = NameParts(name: name)
            guard isListed(parts) else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
            let found = Found(folder: folder, name: name, isDirectory: (info.st_mode & S_IFMT) == S_IFDIR)
            result.append(Listed(name: name, parts: parts, value: found))
        }
        return result
    }

    // MARK: - Listing rules

    /// A file name as the rules below read it: what stands before its
    /// extension, and the extension in lower case.
    struct NameParts: Sendable, Equatable {
        let stem: String
        let ext: String

        /// What the `URL` API says about `url` (callers that hold URLs).
        init(_ url: URL) {
            stem = url.deletingPathExtension().lastPathComponent
            ext = url.pathExtension.lowercased()
        }

        /// The same split for a bare file name, with no `URL`: the extension is
        /// what follows the last dot. For every listed file (its extension is one
        /// of the supported ones) both splits agree.
        init(name: String) {
            let bytes = name.utf8
            guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot != bytes.startIndex,
                  bytes.index(after: dot) != bytes.endIndex else {
                stem = name; ext = ""
                return
            }
            stem = String(name[..<dot])
            ext = name[bytes.index(after: dot)...].lowercased()
        }
    }

    /// A file under the listing rules, carrying whatever the caller lists by
    /// (a `URL`, or a name in a folder).
    private struct Listed<Value> {
        let name: String
        let parts: NameParts
        let value: Value
    }

    /// One note per session base (the file name without derived suffixes,
    /// `canonicalSessionID`): its media and the files derived from it, in
    /// name order (Wimm_YYYY-MM-DD_HH-mm-ss embeds the date), groups ordered
    /// by their first file. Hidden and unlisted files are left out.
    static func sessionGroups(_ files: [URL]) -> [(base: String, files: [URL])] {
        groups(listed(files)).map { ($0.base, $0.files.map(\.value)) }
    }

    private static func listed(_ files: [URL]) -> [Listed<URL>] {
        files.compactMap { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { return nil }
            let parts = NameParts(url)
            return isListed(parts) ? Listed(name: name, parts: parts, value: url) : nil
        }
    }

    /// `files`: listed, not hidden.
    private static func groups<Value>(_ files: [Listed<Value>]) -> [(base: String, files: [Listed<Value>])] {
        var order: [String] = []
        var groups: [String: [Listed<Value>]] = [:]
        for file in files.sorted(by: { $0.name < $1.name }) {
            let base = canonicalSessionID(stem: file.parts.stem)
            if groups[base] == nil { order.append(base) }
            groups[base, default: []].append(file)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// Session base → the file that is the note, by the listing's own rule.
    /// Sync and its backfill ask this instead of deciding for themselves: a
    /// rule of their own once sent 84 audio notes up as their screenshots.
    public static func noteFiles(in files: [URL]) -> [String: URL] {
        var result: [String: URL] = [:]
        for group in groups(listed(files)) {
            if let note = anchor(in: group.files, base: group.base) { result[group.base] = note.value }
        }
        return result
    }

    /// The note `file` belongs to (itself, or the media its preview, derived
    /// audio or old name stands beside), given its directory's files.
    public static func noteFile(for file: URL, in index: [String: URL]) -> URL? {
        index[canonicalSessionID(for: file)]
    }

    /// Files a listing considers at all: audio (not the derived copies) and documents.
    static func isListed(_ url: URL) -> Bool {
        isListed(NameParts(url))
    }

    private static func isListed(_ parts: NameParts) -> Bool {
        if FileStore.supportedAudioExtensions.contains(parts.ext) {
            return !isDerivedAudio(stem: parts.stem)
        }
        return FileStore.supportedDocumentExtensions.contains(parts.ext)
    }

    /// `FileStore.isDerivedAudioFile` for a name already split: the stem ends
    /// in one of the suffixes `strippingDerivedAudioSuffix` takes off.
    private static func isDerivedAudio(stem: String) -> Bool {
        FileStore.strippingDerivedAudioSuffix(stem) != stem
    }

    /// The file that stands for a session's group (name-sorted, listed files only).
    static func anchor(in group: [URL], base: String) -> URL? {
        anchor(in: group.map { Listed(name: $0.lastPathComponent, parts: NameParts($0), value: $0) }, base: base)?.value
    }

    private static func anchor<Value>(in group: [Listed<Value>], base: String) -> Listed<Value>? {
        if let audio = group.first(where: { $0.parts.ext == "m4a" && !isDerivedAudio(stem: $0.parts.stem) }) {
            return audio
        }
        // `FileStore.isDerivedPreviewImage`: a preview-shaped image of this session.
        let previewExtensions = DefaultFileStore.shared.previewImageExtensions
        if let primary = group.first(where: { file in
            !(previewExtensions.contains(file.parts.ext)
              && (strippingScreenSuffix(file.parts.stem) ?? file.parts.stem) == base)
        }) {
            return primary
        }
        // Fallback anchor: the session really is just an image
        // (standalone .heic/.png import).
        return group.first
    }

    static func canonicalSessionID(for url: URL) -> String {
        canonicalSessionID(stem: url.deletingPathExtension().lastPathComponent)
    }

    private static func canonicalSessionID(stem: String) -> String {
        // Only derived files join a session. A legacy clipboard file
        // ("{base}_paste_{id}_Text.txt") has its own sidecar and is its own
        // note: grouped under its parent it hid either itself or the parent.
        // A name with `_screen` in it that is not a screenshot's is kept whole.
        if stem.range(of: "_screen", options: .backwards) != nil {
            return strippingScreenSuffix(stem) ?? stem
        }
        return FileStore.strippingDerivedAudioSuffix(stem)
    }

    /// `{base}_screenN` → `{base}`; nil for any other name.
    private static func strippingScreenSuffix(_ stem: String) -> String? {
        guard let range = stem.range(of: "_screen", options: .backwards) else { return nil }
        let suffix = stem[range.upperBound...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else { return nil }
        return String(stem[..<range.lowerBound])
    }
    
    /// Invalidate the recordings cache (call after file operations)
    public func invalidateCache() {
        cachedRecordings = nil
        cacheTimestamp = nil
    }

    // MARK: - Assets

    public func assets(for file: URL) -> FileAssets {
        let base = file.deletingPathExtension()
        var screenshot: URL?
        
        // Priority check for supported screenshot formats
        // First check for main screenshot, then multi-screen variants
        let allScreenshots = FileStore.allScreenshotURLs(forRecordingURL: file)
        screenshot = allScreenshots.first
        
        // Legacy fallback: check for PNG screenshots
        if screenshot == nil {
            let extensions = ["png", "jpg", "jpeg"]
            for ext in extensions {
                let candidate = base.appendingPathExtension(ext)
                if fileManager.fileExists(atPath: candidate.path) {
                    screenshot = candidate
                    break
                }
            }
        }

        let meta = FileStore.metadataURL(forRecordingURL: file)
        let metadataURL = fileManager.fileExists(atPath: meta.path) ? meta : nil
        return FileAssets(screenshotURL: screenshot, metadataURL: metadataURL)
    }

}
