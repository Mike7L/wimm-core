import Foundation
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

// One-shot pass that gives already-existing local recordings a sync id and
// queues them.

public struct RecordingBackfillCandidate: Sendable, Hashable {
    public let recordingURL: URL
    public let hasSyncId: Bool
    public let fileCount: Int
    public let totalBytes: UInt64
    public let error: String?

    public init(recordingURL: URL, hasSyncId: Bool, fileCount: Int, totalBytes: UInt64, error: String?) {
        self.recordingURL = recordingURL
        self.hasSyncId = hasSyncId
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.error = error
    }
}

public struct RecordingSyncBackfillOptions: Sendable {
    public var dryRun: Bool
    public var limit: Int?
    public var since: Date?
    /// Only notes the ledger has never seen. Not "notes without an id": every
    /// note gets `recordingId` when it is made, queued or not.
    public var onlyUntracked: Bool
    public var batchSize: Int

    public init(
        dryRun: Bool = true,
        limit: Int? = nil,
        since: Date? = nil,
        onlyUntracked: Bool = true,
        batchSize: Int = 50
    ) {
        self.dryRun = dryRun
        self.limit = limit
        self.since = since
        self.onlyUntracked = onlyUntracked
        self.batchSize = batchSize
    }
}

public struct RecordingSyncBackfillSummary: Sendable, Hashable {
    public var scanned: Int
    public var eligible: Int
    public var enqueued: Int
    public var skipped: Int
    public var failed: Int
    /// Untracked split-off notes, left local (see `run`).
    public var splitOffLeft: Int
    public var totalBytes: UInt64
    public var failures: [String]

    public init(scanned: Int = 0, eligible: Int = 0, enqueued: Int = 0, skipped: Int = 0, failed: Int = 0, splitOffLeft: Int = 0, totalBytes: UInt64 = 0, failures: [String] = []) {
        self.scanned = scanned
        self.eligible = eligible
        self.enqueued = enqueued
        self.skipped = skipped
        self.failed = failed
        self.splitOffLeft = splitOffLeft
        self.totalBytes = totalBytes
        self.failures = failures
    }
}

public actor RecordingSyncBackfillService {
    private let builder: RecordingBundleBuilder
    private let stateStore: SyncStateStore

    public init(builder: RecordingBundleBuilder = RecordingBundleBuilder(), stateStore: SyncStateStore = SyncStateStore()) {
        self.builder = builder
        self.stateStore = stateStore
    }

    public func run(options: RecordingSyncBackfillOptions) async -> RecordingSyncBackfillSummary {
        await run(options: options, directorySnapshot: RecordingBundleDirectorySnapshot())
    }

    func run(options: RecordingSyncBackfillOptions, directorySnapshot snapshot: RecordingBundleDirectorySnapshot) async -> RecordingSyncBackfillSummary {
        let candidates = recordingCandidates(since: options.since, directorySnapshot: snapshot)
        var summary = RecordingSyncBackfillSummary(scanned: candidates.count)
        var processed = 0
        var prepared: [URL] = []
        let maxCount = min(options.limit ?? Int.max, options.batchSize)
        let tracked = options.onlyUntracked ? Set(await stateStore.snapshot().entries.keys) : []
        // Unchanged sidecars answer from the last run's stamps, not from a parse.
        RecordingSyncMetadata.loadPersistedCache()
        var askedEveryNote = true

        for url in candidates {
            guard processed < maxCount else {
                askedEveryNote = false
                break
            }
            // The note being recorded is queued when it is finished
            // (`enqueueNewRecording`), never while its file still grows.
            if CaptureInProgress.contains(url) {
                summary.skipped += 1
                continue
            }
            if options.onlyUntracked {
                // No await in here: the pool drains what one sidecar read left
                // behind before the next. Without it a first pass over 13 500
                // notes held ~290 MB until the loop ended.
                let standing: LedgerStanding = autoreleasepool {
                    // Skip what the ledger holds (queued, sent or received) before
                    // collecting bundle contents.
                    if let id = RecordingSyncMetadata.readSyncID(for: url), tracked.contains(id.rawValue) {
                        return .tracked
                    }
                    // Split-off notes stay local (user's decision 2026-12-04): each
                    // device made its own under the same ids, thousands of them.
                    if RecordingSyncMetadata.isSplitOff(for: url) {
                        return .splitOff
                    }
                    return .untracked
                }
                switch standing {
                case .tracked:
                    summary.skipped += 1
                    continue
                case .splitOff:
                    summary.splitOffLeft += 1
                    continue
                case .untracked:
                    break
                }
            }
            if options.dryRun {
                let candidate = autoreleasepool { builder.inspect(for: url, directorySnapshot: snapshot) }
                if let error = candidate.error {
                    summary.failed += 1
                    summary.failures.append("\(url.lastPathComponent): \(error)")
                    continue
                }
                summary.eligible += 1
                summary.totalBytes += candidate.totalBytes
                processed += 1
                continue
            }

            summary.eligible += 1
            processed += 1
            do {
                // Finish our own sidecar creations/replacements before taking
                // the bundle listing. Otherwise each atomic write invalidates it.
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw RecordingSyncError.missingPrimaryFile(url)
                }
                try RecordingSyncMetadata.ensureSyncID(for: url)
                prepared.append(url)
            } catch {
                summary.failed += 1
                summary.failures.append("\(url.lastPathComponent): \(error)")
            }
        }

        // Applied backfill collects and stats each bundle only once.
        for url in prepared {
            do {
                let bundle = try autoreleasepool {
                    try builder.build(for: url, assignSyncID: false, directorySnapshot: snapshot)
                }
                summary.totalBytes += bundle.manifest.files.reduce(UInt64(0)) { $0 + $1.byteSize }
                try await stateStore.enqueueUpload(
                    syncId: bundle.manifest.syncId,
                    localURL: url,
                    updatedAt: bundle.manifest.updatedAt
                )
                summary.enqueued += 1
            } catch {
                summary.failed += 1
                summary.failures.append("\(url.lastPathComponent): \(error)")
            }
        }

        // A pass that stopped early, looked only at recent files or did not
        // ask each note's id (`onlyUntracked` off) saw part of the library: it
        // may add to the saved stamps, never drop from them. A dry run writes
        // nothing at all.
        if !options.dryRun {
            RecordingSyncMetadata.savePersistedCache(
                complete: askedEveryNote && options.onlyUntracked && options.since == nil)
        }
        return summary
    }

    /// Where one note file stands with the ledger (`onlyUntracked`).
    private enum LedgerStanding {
        case tracked
        case splitOff
        case untracked
    }

    private func recordingCandidates(since: Date?, directorySnapshot: RecordingBundleDirectorySnapshot) -> [URL] {
        // The listing's ~29 000 URLs are gone before the caller's loop starts.
        autoreleasepool {
            let dir = FileStore.recordingsDirectory()
            let contents = ((try? directorySnapshot.fileURLs(in: dir)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }

            // Exactly the files the library lists as notes. A PDF's rendered first
            // page ("{base}.heic") or a HUD screen grab offered on its own would go
            // up as a primary under the owner's syncId (the sidecar is shared):
            // the record then carried the screenshot without the audio.
            let primaries = FileRepository.noteFiles(in: contents).values
            // One `fstatat` per note answers both "hidden" and "modified when";
            // a file it cannot see is asked the long way, as before.
            let files = LedgerDirectoryScan(path: dir.path)
            var dated: [(url: URL, modified: Date)] = []
            dated.reserveCapacity(primaries.count)
            for url in primaries {
                if let file = files?.file(named: url.lastPathComponent) {
                    if !file.isHidden { dated.append((url: url, modified: file.modified)) }
                } else if (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) != true {
                    dated.append((url: url, modified: FileStore.fileModificationDate(url)))
                }
            }
            let eligible = dated.filter { candidate in
                guard let since else { return true }
                return candidate.modified >= since
            }
            return eligible.sorted { lhs, rhs in
                if lhs.modified == rhs.modified {
                    return lhs.url.lastPathComponent < rhs.url.lastPathComponent
                }
                return lhs.modified < rhs.modified
            }.map { $0.url }
        }
    }
}
