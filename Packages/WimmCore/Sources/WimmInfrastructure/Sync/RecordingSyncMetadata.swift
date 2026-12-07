import Foundation
import os
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

// Where a recording's sync identity lives in its sidecar, and how this
// device names itself.

public enum RecordingSyncMetadata {
    public static let syncIdKey = "syncId"
    public static let syncUpdatedAtKey = "syncUpdatedAt"

    public static func readSyncID(for recordingURL: URL) -> SyncRecordingID? {
        facts(for: recordingURL)?.raw.map { SyncRecordingID(rawValue: $0) }
    }

    /// A note one of the split migrations made from another note's file
    /// (`splitFrom`, `sameBaseSplit`). Each device makes it itself, under the
    /// same id.
    public static func isSplitOff(for recordingURL: URL) -> Bool {
        facts(for: recordingURL)?.splitOff ?? false
    }

    private static func facts(for recordingURL: URL) -> (raw: String?, splitOff: Bool)? {
        let path = FileStore.metadataURL(forRecordingURL: recordingURL).path
        return facts(sidecarPath: path, stamp: SidecarStamp(path: path))
    }

    /// `readSyncID` for a pass that already holds the sidecar's path and its
    /// `stat` (the local-edit scan, from its one open directory): an unchanged
    /// sidecar then costs no system call at all.
    static func readSyncID(sidecarPath: String, stamp: SidecarStamp?) -> SyncRecordingID? {
        facts(sidecarPath: sidecarPath, stamp: stamp)?.raw.map { SyncRecordingID(rawValue: $0) }
    }

    private static func facts(sidecarPath path: String, stamp: SidecarStamp?) -> (raw: String?, splitOff: Bool)? {
        // Every sync pass asks this for every note in the ledger. Parsing each sidecar
        // (some hold megabytes of text) cost hundreds of MB per pass; an unchanged file
        // answers from its stamp instead.
        if let stamp, let cached = stampCache.withLock({ $0.answer(for: path, stamp: stamp) }) {
            return (cached.raw, cached.splitOff)
        }
        guard let parsed = parse(sidecarAt: path) else { return nil }
        // Only when the file did not change while it was being read.
        if let stamp, SidecarStamp(path: path) == stamp {
            stampCache.withLock { $0.store(parsed, for: path, stamp: stamp) }
        }
        return (parsed.raw, parsed.splitOff)
    }

    /// The three top-level keys sync needs, without building the sidecar's
    /// whole object tree: a 21 MB sidecar (an imported text held twice) cost
    /// ~70 MB that way, and the first pass of a library reads all of them.
    private struct SidecarFacts: Decodable, Sendable {
        let raw: String?
        let splitOff: Bool

        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(_ name: String) { stringValue = name }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(raw: String?, splitOff: Bool) {
            self.raw = raw
            self.splitOff = splitOff
        }

        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Key.self)
            // A value that is not a string counts as absent, as `as? String` did.
            func string(_ name: String) -> String? { try? keys.decode(String.self, forKey: Key(name)) }
            self.init(
                found: string(RecordingSyncMetadata.syncIdKey) ?? string(RecordingIdentity.metadataKey),
                splitOff: keys.contains(Key(AttachmentSplitMigration.splitFromKey)) || keys.contains(Key(SameBaseSplit.splitKey))
            )
        }

        init(found: String?, splitOff: Bool) {
            self.init(
                raw: found.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                splitOff: splitOff
            )
        }
    }

    private static func parse(sidecarAt path: String) -> SidecarFacts? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        stampCache.withLock { $0.parses += 1 }
        if let facts = try? JSONDecoder().decode(SidecarFacts.self, from: data) { return facts }
        // What the decoder refuses gets the reader every sidecar writer uses,
        // so nothing that had an id before is without one now.
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return SidecarFacts(
            found: (json[syncIdKey] as? String) ?? (json[RecordingIdentity.metadataKey] as? String),
            splitOff: json[AttachmentSplitMigration.splitFromKey] != nil || json[SameBaseSplit.splitKey] != nil
        )
    }

    struct SidecarStamp: Equatable, Sendable {
        let inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.init(info)
        }

        init(_ info: stat) {
            inode = UInt64(info.st_ino); size = Int64(info.st_size)
            seconds = Int(info.st_mtimespec.tv_sec); nanoseconds = Int(info.st_mtimespec.tv_nsec)
        }

        init(inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int) {
            self.inode = inode; self.size = size; self.seconds = seconds; self.nanoseconds = nanoseconds
        }
    }

    // MARK: - The stamp cache, in memory and on disk

    private struct StampCache: Sendable {
        struct Entry: Sendable {
            var stamp: SidecarStamp
            var raw: String?
            var splitOff: Bool
            /// Asked about in this process; an entry read from disk that no
            /// whole-library pass asks about belongs to a note that is gone.
            var asked: Bool
        }

        var entries: [String: Entry] = [:]
        /// Cache files already read into `entries`, by path.
        var loadedFiles: Set<String> = []
        /// A sidecar was parsed since the last save.
        var unsaved = false
        /// How many sidecars were read and parsed (tests).
        var parses = 0

        mutating func answer(for path: String, stamp: SidecarStamp) -> Entry? {
            guard let entry = entries[path], entry.stamp == stamp else { return nil }
            if !entry.asked { entries[path]?.asked = true }
            return entry
        }

        mutating func store(_ facts: SidecarFacts, for path: String, stamp: SidecarStamp) {
            entries[path] = Entry(stamp: stamp, raw: facts.raw, splitOff: facts.splitOff, asked: true)
            unsaved = true
        }
    }

    private static let stampCache = OSAllocatedUnfairLock(initialState: StampCache())

    /// First line of the cache file; another one means "recompute".
    static let persistedCacheHeader = "wimm-sync-id-cache 1"

    /// Beside the sync ledger, never in `Recordings/`.
    static func persistedCacheURL() -> URL {
        FileStore.baseDirectory()
            .appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("sync_id_cache.tsv")
    }

    /// Reads the stamp cache the last run saved, once per process. Without it
    /// the first whole-library pass of every launch parsed every sidecar
    /// (2026-12-07: 13 521 files, 156 MB of JSON, +289 MB) only to learn what
    /// the previous run already knew. An entry answers only for a sidecar
    /// whose stamp is still the saved one; a missing, damaged or older file
    /// means "parse again", never an error. Whole-library passes call this
    /// before their loop: it reads a file, so it does not hang on the first
    /// `readSyncID` of whichever thread comes first.
    static func loadPersistedCache() {
        let url = persistedCacheURL()
        guard stampCache.withLock({ $0.loadedFiles.insert(url.path).inserted }) else { return }
        guard let data = FileManager.default.contents(atPath: url.path) else { return }
        let libraryPrefix = FileStore.baseDirectory().path + "/"
        var loaded: [String: StampCache.Entry] = [:]
        var isFirstLine = true
        for line in data.split(separator: 0x0A) {
            if isFirstLine {
                isFirstLine = false
                guard String(decoding: line, as: UTF8.self) == persistedCacheHeader else { return }
                continue
            }
            let fields = line.split(separator: 0x09, maxSplits: 6, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            guard fields.count == 7,
                  let inode = UInt64(fields[0]), let size = Int64(fields[1]),
                  let seconds = Int(fields[2]), let nanoseconds = Int(fields[3]),
                  let flags = Int(fields[4]), !fields[6].isEmpty else { continue }
            loaded[libraryPrefix + fields[6]] = StampCache.Entry(
                stamp: SidecarStamp(inode: inode, size: size, seconds: seconds, nanoseconds: nanoseconds),
                raw: flags & 2 != 0 ? fields[5] : nil,
                splitOff: flags & 1 != 0,
                asked: false
            )
        }
        let entries = loaded
        stampCache.withLock { cache in
            // What this process already read itself is newer than the file.
            cache.entries.merge(entries) { current, _ in current }
        }
    }

    /// Writes the stamp cache when this process learned something the file
    /// does not hold. `complete`: the pass asked about every note of the
    /// library, so entries nobody asked about are dropped (their notes are
    /// gone). Atomic; a failed write only means the next launch parses again.
    static func savePersistedCache(complete: Bool) {
        let libraryPrefix = FileStore.baseDirectory().path + "/"
        let snapshot: [String: StampCache.Entry]? = stampCache.withLock { cache in
            let stale = complete && cache.entries.contains { !$0.value.asked }
            guard cache.unsaved || stale else { return nil }
            if stale { cache.entries = cache.entries.filter { $0.value.asked } }
            cache.unsaved = false
            return cache.entries
        }
        guard let snapshot else { return }
        var text = persistedCacheHeader + "\n"
        for (path, entry) in snapshot where path.hasPrefix(libraryPrefix) {
            let relative = String(path.dropFirst(libraryPrefix.count))
            let raw = entry.raw ?? ""
            // A line is seven tab-separated fields; a name or id that would
            // break one is simply parsed again next time.
            guard !relative.isEmpty, !Self.breaksCacheLine(relative), !Self.breaksCacheLine(raw) else { continue }
            let flags = (entry.splitOff ? 1 : 0) | (entry.raw != nil ? 2 : 0)
            text += "\(entry.stamp.inode)\t\(entry.stamp.size)\t\(entry.stamp.seconds)\t\(entry.stamp.nanoseconds)\t\(flags)\t\(raw)\t\(relative)\n"
        }
        let url = persistedCacheURL()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            stampCache.withLock { $0.unsaved = true }
            log("[CloudSync] sync id cache not saved: \(error)")
        }
    }

    private static func breaksCacheLine(_ field: String) -> Bool {
        field.utf8.contains { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }

    /// How many sidecars this process read and parsed (tests).
    static var sidecarParseCount: Int { stampCache.withLock { $0.parses } }

    /// Forgets everything held in memory, as a fresh process would (tests).
    static func forgetCacheInMemory() {
        stampCache.withLock { $0 = StampCache() }
    }

    /// Only the `syncId` key, without the note-id fallback: a note that was
    /// never synced has a note id but no record in the cloud to delete.
    public static func readExplicitSyncID(for recordingURL: URL) -> SyncRecordingID? {
        let metaURL = FileStore.metadataURL(forRecordingURL: recordingURL)
        guard let data = try? Data(contentsOf: metaURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json[syncIdKey] as? String,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return SyncRecordingID(rawValue: raw)
    }

    @discardableResult
    public static func ensureSyncID(for recordingURL: URL, now: Date = Date()) throws -> SyncRecordingID {
        if let existing = readSyncID(for: recordingURL) {
            try setSyncID(existing, for: recordingURL, now: now)
            return existing
        }

        let syncId = SyncRecordingID()
        try setSyncID(syncId, for: recordingURL, now: now)
        return syncId
    }

    public static func setSyncID(
        _ syncId: SyncRecordingID,
        for recordingURL: URL,
        now: Date = Date()
    ) throws {
        let metaURL = FileStore.metadataURL(forRecordingURL: recordingURL)
        try FileManager.default.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Under the shared sidecar lock: CloudSync enqueues a recording in the
        // same moments transcription and NoteOrigin are writing its sidecar.
        try FileStore.mutateSidecar(at: metaURL) { current in
            current[syncIdKey] = syncId.rawValue
            current[syncUpdatedAtKey] = wimmSyncDateString(now)
            if current[RecordingIdentity.metadataKey] == nil,
               UUID(uuidString: syncId.rawValue) != nil {
                current[RecordingIdentity.metadataKey] = syncId.rawValue
            }
            return true
        }
    }
}

public enum RecordingSyncDeviceIdentity {
    public static func currentDeviceID() -> String {
        let url = FileStore.baseDirectory()
            .appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("device_id.txt")
        if let existing = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? id.write(to: url, atomically: true, encoding: .utf8)
        return id
    }
}
