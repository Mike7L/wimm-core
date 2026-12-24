import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

// The local ledger of what has been uploaded, downloaded or failed.

public enum RecordingSyncStatus: String, Codable, Sendable {
    case pendingUpload
    case uploaded
    case downloaded
    case failed
    /// Deleted on this device; the cloud tombstone has not landed yet. Kept
    /// until it does, so a delete made offline still reaches other devices.
    /// An older build that meets this value refuses the ledger (sync stops)
    /// rather than reading it as something else.
    case pendingDelete
}

public struct RecordingSyncEntry: Codable, Hashable, Sendable {
    public let syncId: SyncRecordingID
    public var localRelativePath: String
    public var status: RecordingSyncStatus
    public var updatedAt: Date
    public var lastError: String?
    public var retryCount: Int
    public var cloudChangeTag: String?
    /// The note's local version (newest of primary file and sidecar) when it
    /// last matched the cloud — after an upload or a download. A later local
    /// edit (transcript, card, OCR) pushes the version past this and the note
    /// is uploaded again. Nil for entries written before this existed.
    public var localModifiedAt: Date?

    public init(
        syncId: SyncRecordingID,
        localRelativePath: String,
        status: RecordingSyncStatus,
        updatedAt: Date = Date(),
        lastError: String? = nil,
        retryCount: Int = 0,
        cloudChangeTag: String? = nil,
        localModifiedAt: Date? = nil
    ) {
        self.syncId = syncId
        self.localRelativePath = localRelativePath
        self.status = status
        self.updatedAt = updatedAt
        self.lastError = lastError
        self.retryCount = retryCount
        self.cloudChangeTag = cloudChangeTag
        self.localModifiedAt = localModifiedAt
    }
}

public struct RecordingSyncState: Codable, Hashable, Sendable {
    public var entries: [String: RecordingSyncEntry]
    public var lastSyncAt: Date?
    // Optional so the original state.json remains readable. Older readers also
    // ignore this key. Do not discard the journal when copying a live ledger.
    var journalSequence: UInt64?

    public init(entries: [String: RecordingSyncEntry] = [:], lastSyncAt: Date? = nil) {
        self.entries = entries
        self.lastSyncAt = lastSyncAt
    }
}

public actor SyncStateStore {
    private let stateURL: URL
    private let journalURL: URL
    private var state: RecordingSyncState
    private var journalBytes = 0
    private var journalRecords = 0
    private var persistenceError: Error?
    private var statistics = PersistenceStatistics()
    /// The ledger is still unread (`loadsLazily`); whatever touches it first reads it.
    private var awaitsLoad: Bool
    /// Moves with every added, changed or removed entry (never for
    /// `lastSyncAt`), so a reader that kept the number knows whether to look again.
    private var revision: UInt64 = 0
    /// A `lastSyncAt` newer than the one on disk (`noteLastSyncAt`).
    private var unsavedLastSyncAt: Date?
    private var lastSyncAtSavedAt: Date?
    private let boundarySaveInterval: TimeInterval

    static let checkpointRecordLimit = 256
    static let checkpointByteLimit = 1_048_576
    /// How long `lastSyncAt` may live in memory only. Well under the quick
    /// pull's ten-minute lookback, and an older value on disk can only widen
    /// the next window.
    public static let lastSyncAtSaveInterval: TimeInterval = 5 * 60

    struct PersistenceStatistics: Sendable {
        var journalWrites = 0
        var journalBytes = 0
        var snapshotWrites = 0
        var snapshotBytes = 0
    }

    func persistenceStatistics() -> PersistenceStatistics { statistics }

    private struct Change: Codable {
        var sequence: UInt64
        var entries: [RecordingSyncEntry]
        var lastSyncAt: Date?
    }

    private enum LedgerError: Error {
        case invalidJournalSequence
        case cannotCreateJournal
    }

    /// `loadsLazily`: the ledger is read by the first call instead of here.
    /// The app builds its one store on the main thread at launch, and reading
    /// there meant decoding ~4 MB (10 700 entries) before the first run-loop
    /// turn was over; every call into the store already runs off that thread.
    public init(
        stateURL: URL = FileStore.baseDirectory().appendingPathComponent("sync/state.json"),
        loadsLazily: Bool = false,
        lastSyncAtSaveInterval: TimeInterval = SyncStateStore.lastSyncAtSaveInterval
    ) {
        let journalURL = Self.journalURL(for: stateURL)
        let loaded = loadsLazily ? Loaded() : Self.load(stateURL: stateURL, journalURL: journalURL)
        self.stateURL = stateURL
        self.journalURL = journalURL
        self.boundarySaveInterval = lastSyncAtSaveInterval
        self.awaitsLoad = loadsLazily
        self.state = loaded.state
        self.journalBytes = loaded.journalBytes
        self.journalRecords = loaded.journalRecords
        self.persistenceError = loaded.error
    }

    private struct Loaded {
        var state = RecordingSyncState()
        var journalBytes = 0
        var journalRecords = 0
        var error: Error?
    }

    private static func load(stateURL: URL, journalURL: URL) -> Loaded {
        var loaded = Loaded()
        do {
            loaded.state = try loadSnapshot(from: stateURL)
            let recovered = try replay(journalURL, into: &loaded.state)
            loaded.journalBytes = recovered.bytes
            loaded.journalRecords = recovered.records
        } catch {
            // Never turn a damaged ledger into an empty, writable one.
            loaded.error = error
            log("[CloudSync] ledger recovery failed: \(error)")
        }
        return loaded
    }

    private func ensureLoaded() {
        guard awaitsLoad else { return }
        awaitsLoad = false
        let loaded = Self.load(stateURL: stateURL, journalURL: journalURL)
        state = loaded.state
        journalBytes = loaded.journalBytes
        journalRecords = loaded.journalRecords
        persistenceError = loaded.error
        revision &+= 1
    }

    static func journalURL(for stateURL: URL) -> URL {
        stateURL.appendingPathExtension("journal.jsonl")
    }

    public func validatePersistence() throws {
        ensureLoaded()
        if let persistenceError { throw persistenceError }
    }

    public func snapshot() -> RecordingSyncState {
        ensureLoaded()
        return state
    }

    /// See `revision`.
    public func entriesRevision() -> UInt64 {
        ensureLoaded()
        return revision
    }

    public func entries(with statuses: Set<RecordingSyncStatus>) -> [RecordingSyncEntry] {
        ensureLoaded()
        return state.entries.values
            .filter { statuses.contains($0.status) }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    public func entry(for syncId: SyncRecordingID) -> RecordingSyncEntry? {
        ensureLoaded()
        return state.entries[syncId.rawValue]
    }

    public func enqueueUpload(syncId: SyncRecordingID, localURL: URL, updatedAt: Date = Date()) throws {
        try enqueueUploads([(syncId, localURL, updatedAt)])
    }

    /// A note back from Trash: later than every deletion made before this moment.
    public func markRestored(_ syncId: SyncRecordingID, localURL: URL) throws {
        try enqueueUpload(syncId: syncId, localURL: localURL)
        guard var entry = state.entries[syncId.rawValue] else { return }
        // Whole seconds are compared, so past the deletion's own second.
        entry.updatedAt = max(Date(), entry.updatedAt.addingTimeInterval(1))
        try commit(entries: [entry])
    }

    /// A scan commits its queue and legacy version baselines in one durable record.
    public func enqueueUploads(
        _ uploads: [(syncId: SyncRecordingID, localURL: URL, updatedAt: Date)],
        localVersions: [SyncRecordingID: Date] = [:]
    ) throws {
        ensureLoaded()
        var changed: [String: RecordingSyncEntry] = [:]
        for (syncId, version) in localVersions {
            guard var entry = state.entries[syncId.rawValue] else { continue }
            entry.localModifiedAt = version
            changed[syncId.rawValue] = entry
        }
        for upload in uploads {
            var entry = changed[upload.syncId.rawValue] ?? state.entries[upload.syncId.rawValue] ?? RecordingSyncEntry(
                syncId: upload.syncId,
                localRelativePath: FileStore.relativePath(for: upload.localURL),
                status: .pendingUpload,
                updatedAt: upload.updatedAt
            )
            entry.localRelativePath = FileStore.relativePath(for: upload.localURL)
            entry.status = .pendingUpload
            entry.lastError = nil
            changed[upload.syncId.rawValue] = entry
        }
        guard !changed.isEmpty else { try validatePersistence(); return }
        try commit(entries: Array(changed.values))
    }

    public func markUploaded(_ syncId: SyncRecordingID, changeTag: String? = nil, updatedAt: Date = Date(), localModifiedAt: Date? = nil) throws {
        ensureLoaded()
        var entry = state.entries[syncId.rawValue] ?? RecordingSyncEntry(
            syncId: syncId,
            localRelativePath: "",
            status: .uploaded
        )
        // Deleted meanwhile: the tombstone still has to go.
        if entry.status == .pendingDelete { return }
        entry.status = .uploaded
        entry.updatedAt = updatedAt
        entry.lastError = nil
        entry.retryCount = 0
        entry.cloudChangeTag = changeTag
        if let localModifiedAt { entry.localModifiedAt = localModifiedAt }
        try commit(entries: [entry])
    }

    /// The local files as of `localModifiedAt` hold the cloud's version `changeTag`.
    /// What was queued meanwhile stays queued: files that moved on, a delete.
    public func markSynced(_ syncId: SyncRecordingID, localURL: URL, as status: RecordingSyncStatus,
                           changeTag: String?, updatedAt: Date, localModifiedAt: Date?,
                           overDelete: Bool = false) throws {
        ensureLoaded()
        var entry = state.entries[syncId.rawValue] ?? RecordingSyncEntry(
            syncId: syncId,
            localRelativePath: FileStore.relativePath(for: localURL),
            status: status,
            updatedAt: updatedAt
        )
        entry.cloudChangeTag = changeTag
        if entry.status == .pendingDelete, !overDelete {
            entry.updatedAt = max(entry.updatedAt, updatedAt.addingTimeInterval(1))
        } else {
            let isCurrent = CloudRecordingSyncService.localVersion(of: localURL) == localModifiedAt
            entry.localRelativePath = FileStore.relativePath(for: localURL)
            entry.status = isCurrent ? status : .pendingUpload
            entry.updatedAt = updatedAt
            entry.lastError = nil
            entry.retryCount = 0
            entry.localModifiedAt = localModifiedAt
        }
        try commit(entries: [entry])
    }

    /// The tombstone is in iCloud. A note restored meanwhile stays queued, now over this tombstone.
    public func markDeleteSent(_ syncId: SyncRecordingID, updatedAt: Date) throws {
        ensureLoaded()
        // Restored or deleted again since this tombstone was sent: that is newer than its answer.
        guard var entry = state.entries[syncId.rawValue],
              !CloudRecordingSyncService.isNewer(entry.updatedAt, than: updatedAt) else { return }
        if entry.status == .pendingDelete { entry.status = .uploaded }
        entry.updatedAt = updatedAt
        entry.lastError = nil
        entry.retryCount = 0
        entry.cloudChangeTag = nil
        try commit(entries: [entry])
    }

    public func markDownloaded(_ syncId: SyncRecordingID, localURL: URL, changeTag: String? = nil, updatedAt: Date = Date(), localModifiedAt: Date? = nil) throws {
        let entry = RecordingSyncEntry(
            syncId: syncId,
            localRelativePath: FileStore.relativePath(for: localURL),
            status: .downloaded,
            updatedAt: updatedAt,
            lastError: nil,
            retryCount: 0,
            cloudChangeTag: changeTag,
            localModifiedAt: localModifiedAt
        )
        try commit(entries: [entry])
    }

    /// Records baseline local versions in one write.
    public func setLocalModifiedAt(_ versions: [SyncRecordingID: Date]) throws {
        try enqueueUploads([], localVersions: versions)
    }

    /// Only the error and the attempt count change; `updatedAt` stays the cloud version merged here.
    public func markFailed(_ syncId: SyncRecordingID, error: Error, updatedAt: Date = Date()) throws {
        ensureLoaded()
        var entry = state.entries[syncId.rawValue] ?? RecordingSyncEntry(
            syncId: syncId,
            localRelativePath: "",
            status: .failed,
            updatedAt: updatedAt
        )
        if entry.status == .pendingDelete { return }
        entry.status = .failed
        entry.lastError = String(describing: error)
        entry.retryCount += 1
        try commit(entries: [entry])
    }

    /// Queues tombstones in one write. `localURL` is where the note lived
    /// before it was deleted, never its copy in Trash: a ledger path that
    /// exists would be read as a local edit and uploaded again.
    public func enqueueDeletions(
        _ deletions: [(syncId: SyncRecordingID, localURL: URL)],
        updatedAt: Date = Date()
    ) throws {
        guard !deletions.isEmpty else { try validatePersistence(); return }
        ensureLoaded()
        var changed: [String: RecordingSyncEntry] = [:]
        for deletion in deletions {
            var entry = state.entries[deletion.syncId.rawValue] ?? RecordingSyncEntry(
                syncId: deletion.syncId,
                localRelativePath: FileStore.relativePath(for: deletion.localURL),
                status: .pendingDelete,
                updatedAt: updatedAt
            )
            entry.localRelativePath = FileStore.relativePath(for: deletion.localURL)
            entry.status = .pendingDelete
            // Past every version seen here, so an older remote edit does not bring the note back.
            entry.updatedAt = max(updatedAt, entry.updatedAt.addingTimeInterval(1))
            entry.lastError = nil
            entry.retryCount = 0
            changed[deletion.syncId.rawValue] = entry
        }
        try commit(entries: Array(changed.values))
    }

    /// A tombstone that did not reach the cloud stays queued; only the error
    /// and the attempt count change.
    public func markDeleteFailed(_ syncId: SyncRecordingID, error: Error) throws {
        ensureLoaded()
        guard var entry = state.entries[syncId.rawValue], entry.status == .pendingDelete else { return }
        entry.lastError = String(describing: error)
        entry.retryCount += 1
        try commit(entries: [entry])
    }

    /// Drops entries for good. The journal can only add or change an entry,
    /// so a removal is written as a numbered snapshot at once: older journal
    /// records carry a lower number and are skipped on replay. Returns how
    /// many were there to remove.
    @discardableResult
    public func removeEntries(_ ids: [SyncRecordingID]) throws -> Int {
        try validatePersistence()
        let before = state
        for id in ids { state.entries[id.rawValue] = nil }
        let removed = before.entries.count - state.entries.count
        guard removed > 0 else { return 0 }
        state.journalSequence = (before.journalSequence ?? 0) + 1
        do { try checkpoint() }
        catch {
            // The snapshot on disk may be either version; reopen before writing.
            state = before
            persistenceError = error
            throw error
        }
        revision &+= 1
        return removed
    }

    public func updateLastSyncAt(_ date: Date) throws {
        try commit(entries: [], lastSyncAt: date)
    }

    /// `updateLastSyncAt` for the end of a pass. The boundary only says where
    /// the next incremental pull starts, so it need not survive a crash: it
    /// stays in memory and is written with the next entry change, or by itself
    /// once `lastSyncAtSaveInterval` has passed since it was last written. A
    /// quiet 15 s poll used to append and fsync a record every time and
    /// rewrite the whole ledger every 256 of them, about hourly.
    public func noteLastSyncAt(_ date: Date) throws {
        try validatePersistence()
        if let lastSyncAtSavedAt, Date().timeIntervalSince(lastSyncAtSavedAt) < boundarySaveInterval {
            state.lastSyncAt = date
            unsavedLastSyncAt = date
            return
        }
        try commit(entries: [], lastSyncAt: date)
    }

    private func commit(entries: [RecordingSyncEntry], lastSyncAt: Date? = nil) throws {
        try validatePersistence()
        // A previous compaction failure must not allow an ever-growing log.
        // Its acknowledged records stay intact; retry before accepting more.
        if journalRecords >= Self.checkpointRecordLimit || journalBytes >= Self.checkpointByteLimit {
            try checkpoint()
        }
        // A boundary kept in memory rides along with the next record.
        let lastSyncAt = lastSyncAt ?? unsavedLastSyncAt
        let change = Change(sequence: (state.journalSequence ?? 0) + 1, entries: entries, lastSyncAt: lastSyncAt)
        var data = try JSONEncoder.wimmSyncJournalEncoder.encode(change)
        data.append(0x0A)
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            guard FileManager.default.createFile(atPath: journalURL.path, contents: nil) else {
                throw LedgerError.cannotCreateJournal
            }
        }
        let handle = try FileHandle(forWritingTo: journalURL)
        defer { try? handle.close() }
        do {
            // Discard an interrupted final append before extending the valid prefix.
            try handle.truncate(atOffset: UInt64(journalBytes))
            try handle.seek(toOffset: UInt64(journalBytes))
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            // An I/O failure may have committed an unknown prefix. Reopen/replay
            // before another mutation; do not reuse its sequence in this process.
            persistenceError = error
            throw error
        }
        for entry in entries { state.entries[entry.syncId.rawValue] = entry }
        if !entries.isEmpty { revision &+= 1 }
        if let lastSyncAt {
            state.lastSyncAt = lastSyncAt
            unsavedLastSyncAt = nil
            lastSyncAtSavedAt = Date()
        }
        state.journalSequence = change.sequence
        journalBytes += data.count
        journalRecords += 1
        statistics.journalWrites += 1
        statistics.journalBytes += data.count
        if journalRecords >= Self.checkpointRecordLimit || journalBytes >= Self.checkpointByteLimit {
            do { try checkpoint() }
            catch {
                // The mutation is already durable in the journal. Keep it and
                // retry compaction before the next write instead of failing its ACK.
                log("[CloudSync] ledger checkpoint failed (journal retained): \(error)")
            }
        }
    }

    /// Safe at any interruption point: write the numbered snapshot first, then
    /// clear the journal. Replaying old records after a crash is idempotent.
    func checkpoint() throws {
        try validatePersistence()
        let data = try JSONEncoder.wimmSyncEncoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
        let snapshot = try FileHandle(forWritingTo: stateURL)
        defer { try? snapshot.close() }
        try snapshot.synchronize()
        statistics.snapshotWrites += 1
        statistics.snapshotBytes += data.count
        // The snapshot holds the in-memory boundary too.
        if unsavedLastSyncAt != nil {
            unsavedLastSyncAt = nil
            lastSyncAtSavedAt = Date()
        }
        if FileManager.default.fileExists(atPath: journalURL.path) {
            let journal = try FileHandle(forWritingTo: journalURL)
            defer { try? journal.close() }
            // After truncation the old offset must never be used again, even
            // if synchronizing the truncation fails.
            try journal.truncate(atOffset: 0)
            journalBytes = 0
            journalRecords = 0
            try journal.synchronize()
        }
    }

    private static func loadSnapshot(from url: URL) throws -> RecordingSyncState {
        guard FileManager.default.fileExists(atPath: url.path) else { return RecordingSyncState() }
        let data = try Data(contentsOf: url)
        return try JSONDecoder.wimmSyncDecoder.decode(RecordingSyncState.self, from: data)
    }

    private static func replay(_ url: URL, into state: inout RecordingSyncState) throws -> (bytes: Int, records: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (0, 0) }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder.wimmSyncDecoder
        var start = data.startIndex
        var records = 0
        let checkpointSequence = state.journalSequence ?? 0
        for end in data.indices where data[end] == 0x0A {
            let change = try decoder.decode(Change.self, from: data[start..<end])
            if change.sequence > checkpointSequence {
                guard change.sequence == (state.journalSequence ?? 0) + 1 else {
                    throw LedgerError.invalidJournalSequence
                }
                for entry in change.entries { state.entries[entry.syncId.rawValue] = entry }
                if let date = change.lastSyncAt { state.lastSyncAt = date }
                state.journalSequence = change.sequence
            }
            records += 1
            start = end + 1
        }
        // A non-newline-terminated tail was never acknowledged as a record.
        return (start, records)
    }
}
