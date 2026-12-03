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

        for url in candidates {
            guard processed < maxCount else { break }
            if options.onlyUntracked {
                // Skip what the ledger holds (queued, sent or received) before
                // collecting bundle contents.
                if let id = RecordingSyncMetadata.readSyncID(for: url), tracked.contains(id.rawValue) {
                    summary.skipped += 1
                    continue
                }
                // Split-off notes stay local, as they always were: both devices
                // hold thousands under the same ids, and whether they go up is
                // the user's decision, not this scan's.
                if RecordingSyncMetadata.isSplitOff(for: url) {
                    summary.splitOffLeft += 1
                    continue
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
                let bundle = try builder.build(for: url, assignSyncID: false, directorySnapshot: snapshot)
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

        return summary
    }

    private func recordingCandidates(since: Date?, directorySnapshot: RecordingBundleDirectorySnapshot) -> [URL] {
        let dir = FileStore.recordingsDirectory()
        let contents = ((try? directorySnapshot.fileURLs(in: dir)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }

        // Exactly the files the library lists as notes. A PDF's rendered first
        // page ("{base}.heic") or a HUD screen grab offered on its own would go
        // up as a primary under the owner's syncId (the sidecar is shared):
        // the record then carried the screenshot without the audio.
        let primaries = FileRepository.noteFiles(in: contents).values
            .filter { (try? $0.resourceValues(forKeys: [.isHiddenKey]).isHidden) != true }
        let dated: [(url: URL, modified: Date)] = primaries.map {
            (url: $0, modified: FileStore.fileModificationDate($0))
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
