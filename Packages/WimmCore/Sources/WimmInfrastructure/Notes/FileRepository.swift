import Foundation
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

    /// Thread-safe implementation of recordings listing (moved from FileStore for concurrency safety)
    private func listRecordingsAscending() -> [URL] {
        // Check cache validity
        if let cached = cachedRecordings,
           let timestamp = cacheTimestamp,
           Date().timeIntervalSince(timestamp) < cacheValidityDuration {
            return cached
        }
        
        let fm = fileManager
        let primaryDir = directory ?? FileStore.recordingsDirectory()
        let legacyDir = FileStore.legacyRecordingsDirectory()

        // No prefetched keys: nil fills a resource cache on every URL (tens of
        // thousands of files), and nothing reads values off these URLs; a later
        // `resourceValues(forKeys:)` still fetches what it asks for.
        func list(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])) ?? []
        }

        // Fetch from new location; ensure we include legacy only if it exists
        var all: [URL] = []
        let primary = list(primaryDir)
        all.append(contentsOf: primary)

        var isDir: ObjCBool = false
        if directory == nil, fm.fileExists(atPath: legacyDir.path, isDirectory: &isDir), isDir.boolValue {
            let legacy = list(legacyDir)
            all.append(contentsOf: legacy)
        }

        // Filter to supported files: audio (skip generated _mini/_micro) and documents (e.g. .pdf)
        all = all.filter(Self.isListed)

        // Deduplicate by filename, preferring the new location when conflicts exist
        var byName: [String: URL] = [:]
        for url in all {
            let name = url.lastPathComponent
            if byName[name] == nil { byName[name] = url }
        }
        // If an item exists in both, override with primary version
        for url in primary {
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            if FileStore.supportedAudioExtensions.contains(ext) && !FileStore.isDerivedAudioFile(url) {
                byName[name] = url
            } else if FileStore.supportedDocumentExtensions.contains(ext) {
                byName[name] = url
            }
        }

        let unique = Array(byName.values)
        let result = Self.sessionGroups(unique).compactMap { Self.anchor(in: $0.files, base: $0.base) }

        // Update cache
        cachedRecordings = result
        cacheTimestamp = Date()
        
        return result
    }

    /// One note per session base (the file name without derived suffixes,
    /// `canonicalSessionID`): its media and the files derived from it, in
    /// name order (Wimm_YYYY-MM-DD_HH-mm-ss embeds the date), groups ordered
    /// by their first file. Hidden and unlisted files are left out.
    static func sessionGroups(_ files: [URL]) -> [(base: String, files: [URL])] {
        let sorted = files
            .filter { !$0.lastPathComponent.hasPrefix(".") && isListed($0) }
            .map { (name: $0.lastPathComponent, url: $0) }
            .sorted { $0.name < $1.name }
            .map(\.url)
        var order: [String] = []
        var groups: [String: [URL]] = [:]
        for url in sorted {
            let base = canonicalSessionID(for: url)
            if groups[base] == nil { order.append(base) }
            groups[base, default: []].append(url)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// Session base → the file that is the note, by the listing's own rule.
    /// Sync and its backfill ask this instead of deciding for themselves: a
    /// rule of their own once sent 84 audio notes up as their screenshots.
    public static func noteFiles(in files: [URL]) -> [String: URL] {
        var result: [String: URL] = [:]
        for group in sessionGroups(files) {
            if let note = anchor(in: group.files, base: group.base) { result[group.base] = note }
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
        let ext = url.pathExtension.lowercased()
        if FileStore.supportedAudioExtensions.contains(ext) {
            return !FileStore.isDerivedAudioFile(url)
        }
        return FileStore.supportedDocumentExtensions.contains(ext)
    }

    /// The file that stands for a session's group (name-sorted, listed files only).
    static func anchor(in group: [URL], base: String) -> URL? {
        if let audio = group.first(where: { url in
            url.pathExtension.lowercased() == "m4a" && !FileStore.isDerivedAudioFile(url)
        }) {
            return audio
        }
        if let primary = group.first(where: { url in
            !FileStore.isDerivedPreviewImage(url, sessionBase: base)
        }) {
            return primary
        }
        // Fallback anchor: the session really is just an image
        // (standalone .heic/.png import).
        return group.first
    }

    static func canonicalSessionID(for url: URL) -> String {
        var base = url.deletingPathExtension().lastPathComponent

        // Only derived files join a session. A legacy clipboard file
        // ("{base}_paste_{id}_Text.txt") has its own sidecar and is its own
        // note: grouped under its parent it hid either itself or the parent.
        if let range = base.range(of: "_screen", options: .backwards) {
            let suffix = base[range.upperBound...]
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) {
                base = String(base[..<range.lowerBound])
            }
        } else {
            base = FileStore.strippingDerivedAudioSuffix(base)
        }

        return base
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
