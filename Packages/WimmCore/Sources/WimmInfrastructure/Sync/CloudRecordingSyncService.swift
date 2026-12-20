import Foundation
import os
import WimmDomain
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

// The sync engine itself: enqueue, upload, download, install, tombstone.

public protocol CloudRecordingSyncTransport: Sendable {
    func upload(bundle: LocalRecordingBundle) async throws -> String?
    /// The same upload, reporting which files were sent (for the log).
    func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult
    /// Identity + version of every record whose `updatedAt` is after `since`
    /// (all of them for nil), with no assets.
    func fetchChangeSummaries(since: Date?) async throws -> [RemoteRecordingSummary]
    /// The full bundle, minus the files `skipping` says this device already
    /// holds unchanged (their assets are not downloaded).
    func fetchBundle(
        syncId: SyncRecordingID,
        skipping: @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool
    ) async throws -> RemoteRecordingBundle
    func markDeleted(syncId: SyncRecordingID, updatedAt: Date) async throws
    /// Asks the cloud to push a silent notification to this device whenever
    /// any recording record changes, so other devices need not wait for a poll.
    func ensureChangeSubscription() async throws
}

public extension CloudRecordingSyncTransport {
    func ensureChangeSubscription() async throws {}

    /// `upload(bundle:)` plus what actually went up; a transport that cannot
    /// tell reports every file as sent.
    func uploadReporting(bundle: LocalRecordingBundle) async throws -> RecordingUploadResult {
        RecordingUploadResult(
            changeTag: try await upload(bundle: bundle),
            sent: bundle.files.map(\.descriptor),
            skipped: 0
        )
    }
}

public actor CloudRecordingSyncService {
    private let builder: RecordingBundleBuilder
    let stateStore: SyncStateStore
    private let transport: any CloudRecordingSyncTransport
    /// Primary files installed by the last downloads, kept until a caller
    /// drains them. Notes captured on another device arrive unprocessed, so
    /// the desktop needs to know which files still need OCR / note cards.
    private var freshlyDownloaded: [URL] = []
    /// The last download or upload stopped because the network was gone;
    /// a caller watching the network runs a pass when it comes back
    /// (`SyncNetworkRetry`) instead of waiting for a push or the app's return.
    private var downloadAwaitsNetwork = false
    private var uploadAwaitsNetwork = false
    /// One `syncNow` pass at a time (see there). Passes used to interleave
    /// on this actor at every await: a push, the background task and the
    /// app each ran their own over the same ledger.
    private var syncPassRunning = false
    /// The running pass has asked the cloud for its changes.
    private var syncPassDownloadStarted = false
    /// Callers the running pass answers.
    private var syncPassWaiters: [UUID: CheckedContinuation<Bool, Error>] = [:]
    /// Asked for after the running pass had gone too far: one more pass.
    private var syncFollowUp: SyncRequest?
    /// Passes that applied remote changes, over the process. A caller whose own request
    /// was merged into another pass compares it before and after to know whether the
    /// list changed meanwhile.
    private var remoteChangePasses: UInt64 = 0
    private var syncFollowUpWaiters: [UUID: CheckedContinuation<Bool, Error>] = [:]
    /// One `uploadPending` pass at a time; a call meanwhile asks for one
    /// more pass after it (`uploadAgain`) and waits for that one.
    private var uploadPassRunning = false
    private var uploadAgain = false
    private var uploadAgainWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    /// CloudKit said when to try again (`retryAfterSeconds`): upload passes
    /// send nothing before then, which only prolonged the throttle.
    private var uploadThrottledUntil: Date?
    /// Which file is the note, for ledger files that are gone or a preview;
    /// kept from pass to pass while their directory is unchanged.
    private var noteFiles = NoteFileIndex()
    /// The personal document's snapshot, carried along by every sync; only
    /// the live service has one, so tests never reach a real document.
    public nonisolated let documentSync: PersonalDocumentSync?
    /// `secretary/review_queue.md`, published beside the document.
    public nonisolated let reviewQueueSync: PersonalDocumentSync?
    /// The iPhone's event logs on their way to the Mac; live service only.
    public nonisolated let logSync: DeviceLogSync?

    public init(
        builder: RecordingBundleBuilder = RecordingBundleBuilder(),
        stateStore: SyncStateStore = SyncStateStore(),
        transport: any CloudRecordingSyncTransport,
        documentSync: PersonalDocumentSync? = nil,
        reviewQueueSync: PersonalDocumentSync? = nil,
        logSync: DeviceLogSync? = nil
    ) {
        self.builder = builder
        self.stateStore = stateStore
        self.transport = transport
        self.documentSync = documentSync
        self.reviewQueueSync = reviewQueueSync
        self.logSync = logSync
    }

    /// The app's one sync engine. Every caller must share it: each instance
    /// holds its own `SyncStateStore` and journal sequence, so a second writer
    /// (the Mac app used to make three) could overwrite the first one's progress.
    public static func live(
        containerIdentifier: String = "iCloud.com.micha.wimm"
    ) -> CloudRecordingSyncService? {
        containerIdentifier == defaultContainerIdentifier
            ? sharedLive
            : makeLive(containerIdentifier: containerIdentifier)
    }

    private static let defaultContainerIdentifier = "iCloud.com.micha.wimm"
    private static let sharedLive = makeLive(containerIdentifier: defaultContainerIdentifier)
    /// The live service's container; nil where there is no live sync.
    static var liveContainerIdentifier: String? { sharedLive == nil ? nil : defaultContainerIdentifier }

    /// Work another module hangs on every sync pass (the secretary workspace, which
    /// lives above this module). Registered once at launch; runs after the document.
    private static let companions = OSAllocatedUnfairLock(initialState: [@Sendable () async -> Void]())
    public static func addSyncCompanion(_ companion: @escaping @Sendable () async -> Void) {
        companions.withLock { $0.append(companion) }
    }

    private static func makeLive(containerIdentifier: String) -> CloudRecordingSyncService? {
        #if canImport(CloudKit)
        #if os(macOS)
        guard hasCloudKitEntitlement(containerIdentifier: containerIdentifier) else {
            log("[CloudSync] disabled: missing CloudKit entitlement for \(containerIdentifier)")
            return nil
        }
        #endif
        return CloudRecordingSyncService(
            // The app builds this on its main thread at launch; the ledger is
            // read by the first pass instead.
            stateStore: SyncStateStore(loadsLazily: true),
            transport: CloudKitRecordingSyncTransport(containerIdentifier: containerIdentifier),
            documentSync: PersonalDocumentSync.makeLive(containerIdentifier: containerIdentifier),
            reviewQueueSync: PersonalDocumentSync.makeLive(containerIdentifier: containerIdentifier, channel: .reviewQueue),
            logSync: DeviceLogSync.makeLive(containerIdentifier: containerIdentifier)
        )
        #else
        return nil
        #endif
    }

    #if os(macOS) && canImport(Security)
    private static func hasCloudKitEntitlement(containerIdentifier: String) -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else {
            return false
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return false
        }

        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let signingInfo = info as? [String: Any],
              let entitlements = signingInfo[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else {
            return false
        }

        let services = entitlements["com.apple.developer.icloud-services"] as? [String]
        let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String]
        return services?.contains("CloudKit") == true && containers?.contains(containerIdentifier) == true
    }
    #elseif os(macOS)
    private static func hasCloudKitEntitlement(containerIdentifier: String) -> Bool {
        false
    }
    #endif

    /// Registers for the cloud's silent change pushes. Idempotent; a failure
    /// only means this device falls back to polling.
    public func subscribeToChanges() async {
        do { try await transport.ensureChangeSubscription() }
        catch { log("[CloudSync] push subscription failed: \(error)") }
    }

    public func enqueueNewRecording(_ recordingURL: URL) async throws -> SyncRecordingID {
        let bundle = try builder.build(for: recordingURL, assignSyncID: true)
        try await stateStore.enqueueUpload(
            syncId: bundle.manifest.syncId,
            localURL: recordingURL,
            updatedAt: bundle.manifest.updatedAt
        )
        return bundle.manifest.syncId
    }

    /// Two-way sync. Local edits are queued first, then remote changes are
    /// merged in, then the queue is uploaded — so a note changed on both
    /// devices goes up as the merge of both, not as either side alone.
    /// Returns whether downloading remote changes modified the local library;
    /// callers can avoid rebuilding their derived views after a no-op sync.
    /// `fullScan` reconciles against every cloud record instead of the recent
    /// window — cheap (no assets). `recentOnly` narrows the window to
    /// `quickLookback`, for frequent polls that only need fresh uploads.
    ///
    /// One pass at a time. A call while a pass runs (a push, the background
    /// task, the app, a timer) starts no second pass beside it: a quick pull
    /// the running pass has not reached its download for rides along with
    /// it; anything else waits for one more pass after it, shared by every
    /// caller that arrived meanwhile and doing what all of them asked.
    @discardableResult
    public func syncNow(fullScan: Bool = false, recentOnly: Bool = false) async throws -> Bool {
        let request = SyncRequest(fullScan: fullScan, recentOnly: recentOnly)
        guard syncPassRunning else { return try await runSyncPasses(request) }
        if request.recentOnly, !request.fullScan, !syncPassDownloadStarted {
            return try await awaitSyncPass(followUp: false)
        }
        syncFollowUp = syncFollowUp.map { $0.merged(with: request) } ?? request
        return try await awaitSyncPass(followUp: true)
    }

    /// How many passes so far applied remote changes (see `remoteChangePasses`).
    public func remoteChangeCount() -> UInt64 { remoteChangePasses }

    /// What a caller asked of `syncNow`; requests that wait are merged.
    struct SyncRequest: Equatable, Sendable {
        var fullScan: Bool
        var recentOnly: Bool

        /// One pass that does everything both ask for.
        func merged(with other: SyncRequest) -> SyncRequest {
            SyncRequest(fullScan: fullScan || other.fullScan, recentOnly: recentOnly && other.recentOnly)
        }
    }

    /// Runs the caller's own pass. A follow-up goes to a task of its own:
    /// the caller (a background task with a deadline) waits only for the
    /// pass it asked for, and its cancellation never reaches other callers.
    private func runSyncPasses(_ request: SyncRequest) async throws -> Bool {
        syncPassRunning = true
        let result = await syncPassResult(request)
        if syncFollowUp != nil {
            Task { await self.runSyncFollowUps() }
        } else {
            syncPassRunning = false
        }
        return try result.get()
    }

    private func runSyncFollowUps() async {
        while let next = syncFollowUp {
            syncFollowUp = nil
            syncPassWaiters.merge(syncFollowUpWaiters) { current, _ in current }
            syncFollowUpWaiters = [:]
            _ = await syncPassResult(next)
        }
        syncPassRunning = false
    }

    /// One pass; answers every caller waiting on it.
    private func syncPassResult(_ request: SyncRequest) async -> Result<Bool, Error> {
        syncPassDownloadStarted = false
        let result: Result<Bool, Error>
        do {
            result = .success(try await runSyncPass(fullScan: request.fullScan, recentOnly: request.recentOnly))
        } catch {
            result = .failure(error)
        }
        if case .success(true) = result { remoteChangePasses &+= 1 }
        // Over: whoever comes now needs a pass of its own.
        syncPassDownloadStarted = true
        let waiters = syncPassWaiters
        syncPassWaiters = [:]
        for waiter in waiters.values { waiter.resume(with: result) }
        return result
    }

    /// Waits for the running pass (`followUp` false) or the one after it.
    /// A cancelled caller stops waiting at once; the pass goes on for the rest.
    private func awaitSyncPass(followUp: Bool) async throws -> Bool {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Bool, Error>) in
                if Task.isCancelled {
                    waiter.resume(throwing: CancellationError())
                } else if followUp {
                    syncFollowUpWaiters[id] = waiter
                } else {
                    syncPassWaiters[id] = waiter
                }
            }
        } onCancel: {
            Task { await self.cancelSyncWaiter(id) }
        }
    }

    private func cancelSyncWaiter(_ id: UUID) {
        let waiter = syncPassWaiters.removeValue(forKey: id) ?? syncFollowUpWaiters.removeValue(forKey: id)
        waiter?.resume(throwing: CancellationError())
    }

    /// The pass itself (`syncNow`).
    private func runSyncPass(fullScan: Bool, recentOnly: Bool) async throws -> Bool {
        do {
            try await stateStore.validatePersistence()
            // Notes the share extension made (and usually already sent).
            await adoptShareHandoffs()
            if fullScan { await enqueueUntracked() }
            if !recentOnly || fullScan {
                _ = try await enqueueLocalChangesPersisted(limit: 200)
            }
        } catch {
            // Logs still go: they matter most when note sync fails.
            await logSync?.syncNow()
            throw error
        }
        var downloadError: Error?
        var didApplyRemoteChanges = false
        // From here a quick pull asked for now would miss what this one lists.
        syncPassDownloadStarted = true
        do {
            didApplyRemoteChanges = try await downloadRemoteChanges(fullScan: fullScan, recentOnly: recentOnly)
        } catch {
            downloadError = error
        }
        // After the notes, not before: a fresh note must not wait for logs.
        await logSync?.syncNow()

        try await uploadPending()
        await documentSync?.syncNow()
        await reviewQueueSync?.syncNow()
        if documentSync != nil {
            for companion in Self.companions.withLock({ $0 }) { await companion() }
        }

        if let downloadError {
            throw downloadError
        }
        return didApplyRemoteChanges
    }

    /// Whether the last pass stopped for lack of network (see `SyncNetworkRetry`).
    public func isAwaitingNetwork() -> Bool {
        downloadAwaitsNetwork || uploadAwaitsNetwork
    }

    /// Sends queued tombstones, then queued notes. One pass at a time: a
    /// call while one runs gets one more pass after it (its `pending` list
    /// was read before this call's note was queued), shared by every caller
    /// that arrived meanwhile. Tombstones go out in that pass too.
    public func uploadPending() async throws {
        guard uploadPassRunning else { return try await runUploadPasses() }
        uploadAgain = true
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    waiter.resume(throwing: CancellationError())
                } else {
                    uploadAgainWaiters[id] = waiter
                }
            }
        } onCancel: {
            Task { await self.cancelUploadWaiter(id) }
        }
    }

    /// The caller's own pass; another one goes to a task of its own (see `runSyncPasses`).
    private func runUploadPasses() async throws {
        uploadPassRunning = true
        let result: Result<Void, Error>
        do {
            try await uploadPendingOnce()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        if uploadAgain {
            Task { await self.runUploadReruns() }
        } else {
            uploadPassRunning = false
        }
        try result.get()
    }

    private func runUploadReruns() async {
        while uploadAgain {
            uploadAgain = false
            let waiters = uploadAgainWaiters
            uploadAgainWaiters = [:]
            let result: Result<Void, Error>
            do {
                try await uploadPendingOnce()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            for waiter in waiters.values { waiter.resume(with: result) }
        }
        uploadPassRunning = false
    }

    private func cancelUploadWaiter(_ id: UUID) {
        uploadAgainWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func uploadPendingOnce() async throws {
        try await stateStore.validatePersistence()
        _ = try await flushPendingDeletes()
        // An extension may have been told to wait while this process was not running.
        if uploadThrottledUntil == nil { uploadThrottledUntil = ShareUploadHandoff.throttledUntil() }
        if let until = uploadThrottledUntil {
            let wait = until.timeIntervalSinceNow
            if wait > 0 {
                log("[CloudSync] upload pass skipped: CloudKit asked to retry in \(Int(wait.rounded(.up))) s")
                return
            }
            uploadThrottledUntil = nil
        }
        let pending = Self.uploadOrder(await stateStore.entries(with: [.pendingUpload, .failed]))
        uploadAwaitsNetwork = false
        let pendingURLs = pending.map { FileStore.resolveRelativePath($0.localRelativePath) }
        // A local copy: this loop awaits, and another pass may use the index meanwhile.
        var noteFiles = self.noteFiles
        noteFiles.beginPass(expecting: pendingURLs)
        defer { self.noteFiles = noteFiles }
        for (entry, resolvedURL) in zip(pending, pendingURLs) {
            var localURL = resolvedURL
            if Self.isInTrash(localURL) { continue }
            switch Self.resolveLedgerFile(entry, at: localURL, note: { noteFiles.note(for: localURL) }) {
            case .present:
                break
            case .moved(let url):
                // The file the library shows as this note, not its preview
                // or an old name.
                try await stateStore.enqueueUpload(syncId: entry.syncId, localURL: url, updatedAt: entry.updatedAt)
                localURL = url
            case .settled:
                // Gone from Recordings (a batch trash, a deleted file) after
                // it reached iCloud: there is nothing left to send. It is now
                // what `uploaded` without a file already means — the cloud
                // copy stays and is not downloaded back.
                try await stateStore.markUploaded(entry.syncId, changeTag: entry.cloudChangeTag, updatedAt: entry.updatedAt)
                log("[CloudSync] \(localURL.lastPathComponent) is gone locally, already in iCloud: stopped retrying")
                continue
            case .lost:
                // No file and never uploaded: building it can only throw
                // `missingPrimaryFile` again. Record that once and leave the
                // entry failed for `sync prune-failed`; it is not retried
                // each pass (iPhone 2026-11-26: 8 entries at retry 128). A
                // file that comes back is `.present` or `.moved` again.
                if Self.isMissingFileFailure(entry) { continue }
                try? await stateStore.markFailed(entry.syncId, error: RecordingSyncError.missingPrimaryFile(localURL))
                log("[CloudSync] upload \(entry.syncId): file gone before it reached iCloud; not retried until it is back (sync prune-failed)")
                continue
            }
            // Still being recorded: the growing file went up cut off, or
            // failed ("Asset File Modified") and stopped the pass for every
            // note behind it. It stays queued; finishing it uploads it.
            if CaptureInProgress.contains(localURL) { continue }
            // Never send another record's file under this id: it would
            // overwrite this record in the cloud with someone else's note.
            if Self.isOwnedByAnotherRecord(localURL, syncId: entry.syncId) { continue }
            do {
                let bundle = try builder.build(for: localURL, assignSyncID: true)
                // Read after build: ensureSyncID may have just touched the sidecar.
                let version = Self.localVersion(of: localURL)
                let started = Date()
                let result = try await transport.uploadReporting(bundle: bundle)
                try await stateStore.markUploaded(entry.syncId, changeTag: result.changeTag, updatedAt: Date(), localModifiedAt: version)
                log(Self.transferLine(
                    "uploaded", syncId: entry.syncId,
                    files: result.sent.map { ($0.role, $0.byteSize) },
                    skipped: result.skipped,
                    seconds: Date().timeIntervalSince(started),
                    extra: entry.cloudChangeTag == nil ? "new" : "update"
                ))
            } catch {
                try await stateStore.validatePersistence()
                try? await stateStore.markFailed(entry.syncId, error: error)
                // Full iCloud refuses every upload alike: say it once, stop.
                if Self.isQuotaExceeded(error) {
                    log("[CloudSync] iCloud storage is full (Quota Exceeded): \(pending.count) note(s) wait, first \(localURL.lastPathComponent)")
                    return
                }
                // Without this line a note that never left the device is
                // invisible in both devices' logs. A failure that repeats on
                // every sync is logged on retries 0, 1, 2, 4, 8, …
                if Self.shouldLogFailure(retryCount: entry.retryCount) {
                    log("[CloudSync] upload failed \(localURL.lastPathComponent) (retry \(entry.retryCount)): \(error)")
                }
                // Offline or throttled, every next note fails the same way
                // and a throttle only grows (2026-11-21). The queue keeps
                // them; the next pass — or the network's return — sends them.
                if Self.stopsPass(error) {
                    if Self.isNetworkLoss(error) { uploadAwaitsNetwork = true }
                    var wait = ""
                    if let seconds = Self.retryAfter(error) {
                        uploadThrottledUntil = Date().addingTimeInterval(seconds)
                        ShareUploadHandoff.noteThrottle(until: Date().addingTimeInterval(seconds))
                        wait = ", retry after \(Int(seconds.rounded(.up))) s"
                    }
                    log("[CloudSync] upload pass stopped: CloudKit throttled or network lost; \(pending.count) note(s) in the queue wait\(wait)")
                    return
                }
            }
        }
    }

    enum LedgerFile: Equatable {
        case present
        /// The ledger names another file of the note than the one the
        /// library shows as the note (`FileRepository.noteFiles`): its
        /// screenshot (`{base}.heic` beside `{base}.m4a`) or an old name.
        case moved(URL)
        /// No file, but the record reached iCloud: retrying can only fail.
        case settled
        /// No file and never uploaded: stays failed (`sync prune-failed`).
        case lost
    }

    /// `note` is the file the library lists for this entry's session base.
    /// Before this, a queued note whose file left Recordings failed with
    /// `missingPrimaryFile` on every sync, forever (2026-11-24: 9 entries,
    /// ~11 600 retries each), and a ledger left on a screenshot by an old
    /// backfill sent the screenshot up without the audio (84 notes).
    static func resolveLedgerFile(_ entry: RecordingSyncEntry, at localURL: URL, note: URL?) -> LedgerFile {
        resolveLedgerFile(entry, at: localURL, note: { note })
    }

    /// Evaluates `note` only when the ledger path is missing or a derived preview
    /// image, avoiding a full directory scan when the primary file is in place.
    static func resolveLedgerFile(_ entry: RecordingSyncEntry, at localURL: URL, note: () -> URL?) -> LedgerFile {
        let exists = FileManager.default.fileExists(atPath: localURL.path)
        // Only a file derived from the note (or one that is gone) is left for
        // the note. Two media under one base (`Angebot.pdf` + `Angebot.docx`)
        // are each what they are; sync never swaps one for the other.
        if !exists || FileStore.isDerivedPreviewImage(localURL, sessionBase: FileRepository.canonicalSessionID(for: localURL)),
           let resolved = note(),
           resolved.lastPathComponent != localURL.lastPathComponent,
           !isOwnedByAnotherRecord(resolved, syncId: entry.syncId) {
            return .moved(resolved)
        }
        if exists { return .present }
        return entry.cloudChangeTag != nil ? .settled : .lost
    }

    /// The library's own answer to "which file is the note" for the files a
    /// pass asks about. A directory is read once, as a sweep of its names that
    /// keeps only the files of those notes: listing a folder of 29 000 files
    /// as URLs and grouping all of them cost ~17 MB on every pass.
    ///
    /// The service keeps one index from pass to pass: the ledger names ~1 500
    /// files that are gone, and asking about them swept the folder every two
    /// minutes (and every 15 s for a failed upload whose file is gone). The
    /// answer depends only on which names the directory holds, so a sweep
    /// stands while the directory's own stamp is the one taken before it: any
    /// file added, removed or renamed there (an atomic write too) moves it.
    /// It answers only for the sessions it was built from; a session asked
    /// for the first time sweeps again.
    struct NoteFileIndex {
        private struct Sweep {
            /// The directory's stamp before its names were read; nil when it
            /// could not be taken (never reused).
            let stamp: RecordingSyncMetadata.SidecarStamp?
            /// The session bases whose files were kept; for any other the
            /// sweep has no answer.
            let sessions: Set<String>
            let notes: [String: URL]
        }

        /// The session bases a pass may ask about, per directory: the next
        /// sweep of that directory keeps the files of all of them.
        private var sessions: [String: Set<String>] = [:]
        private var byDirectory: [String: Sweep] = [:]
        /// How many times a directory's names were read (tests).
        private(set) var sweeps = 0

        /// `files`: what the pass may ask about, so that one sweep answers all of it.
        init(for files: [URL] = []) {
            expect(files)
        }

        /// Starts a pass: forgets every directory whose entries changed since
        /// its sweep, then adds what this pass may ask about.
        mutating func beginPass(expecting files: [URL]) {
            byDirectory = byDirectory.filter { key, sweep in
                sweep.stamp != nil && RecordingSyncMetadata.SidecarStamp(path: key) == sweep.stamp
            }
            sessions = sessions.filter { byDirectory[$0.key] != nil }
            expect(files)
        }

        private mutating func expect(_ files: [URL]) {
            for file in files {
                let key = file.deletingLastPathComponent().standardizedFileURL.path
                sessions[key, default: []].insert(FileRepository.canonicalSessionID(for: file))
            }
        }

        mutating func note(for file: URL) -> URL? {
            let directory = file.deletingLastPathComponent()
            let key = directory.standardizedFileURL.path
            let session = FileRepository.canonicalSessionID(for: file)
            // Not "is it expected": `beginPass` adds a new pass's sessions to
            // a kept sweep that never read their files.
            if byDirectory[key]?.sessions.contains(session) != true {
                sessions[key, default: []].insert(session)
                let wanted = sessions[key] ?? [session]
                sweeps += 1
                // Before the names: a change during the sweep makes it stale.
                let stamp = RecordingSyncMetadata.SidecarStamp(path: key)
                byDirectory[key] = Sweep(stamp: stamp, sessions: wanted, notes: Self.noteFiles(in: directory, sessions: wanted))
            }
            // Rebuilt on the ledger's own directory: a listing may come back
            // with symlinks resolved (/private/var), which the ledger cannot
            // store as a library-relative path.
            return byDirectory[key]
                .flatMap { FileRepository.noteFile(for: file, in: $0.notes) }
                .map { directory.appendingPathComponent($0.lastPathComponent, isDirectory: false) }
        }

        /// `FileRepository.noteFiles` over the files of `sessions` only. A
        /// session's files all carry its base, so its group is the one the
        /// whole listing would give.
        private static func noteFiles(in directory: URL, sessions: Set<String>) -> [String: URL] {
            var related: [URL] = []
            LedgerDirectoryScan.forEachName(in: directory.path) { name in
                autoreleasepool {
                    let url = directory.appendingPathComponent(name, isDirectory: false)
                    if sessions.contains(FileRepository.canonicalSessionID(for: url)) { related.append(url) }
                }
            }
            return FileRepository.noteFiles(in: related)
        }
    }

    /// CKError.quotaExceeded (25), matched by domain so this file needs no
    /// CloudKit import.
    static func isQuotaExceeded(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "CKErrorDomain" && ns.code == 25
    }

    /// The entry already failed because its file is gone.
    static func isMissingFileFailure(_ entry: RecordingSyncEntry) -> Bool {
        entry.status == .failed && entry.lastError?.hasPrefix("missingPrimaryFile") == true
    }

    /// One line per note that went up or came down, for measuring how long
    /// notes take between devices: the record id, never a file name or text.
    /// `files` are the ones actually transferred; `skipped` stayed where they
    /// were (unchanged on the other side).
    static func transferLine(
        _ verb: String,
        syncId: SyncRecordingID,
        files: [(role: RecordingBundleFileRole, bytes: UInt64)],
        skipped: Int,
        seconds: TimeInterval,
        extra: String? = nil
    ) -> String {
        let names: [RecordingBundleFileRole: String] = [.metadata: "sidecar", .primary: "original"]
        var parts: [String] = []
        for role in [RecordingBundleFileRole.metadata, .primary, .mini, .screenshot, .attachment, .other] {
            let count = files.filter { $0.role == role }.count
            guard count > 0 else { continue }
            let name = names[role] ?? role.rawValue
            parts.append(count == 1 ? name : "\(name)×\(count)")
        }
        let bytes = files.reduce(UInt64(0)) { $0 + $1.bytes }
        var line = "[CloudSync] \(verb) \(syncId) sent=\(parts.isEmpty ? "none" : parts.joined(separator: "+"))"
            + " files=\(files.count) bytes=\(bytes) skipped=\(skipped)"
            + " seconds=\(String(format: "%.1f", seconds))"
        if let extra { line += " \(extra)" }
        return line
    }

    static func shouldLogFailure(retryCount: Int) -> Bool {
        retryCount <= 0 || retryCount & (retryCount - 1) == 0
    }

    /// The note just made goes first: fresh changes before retries of
    /// failed ones, newest first within each, so a backlog never delays it.
    static func uploadOrder(_ entries: [RecordingSyncEntry]) -> [RecordingSyncEntry] {
        entries.sorted { lhs, rhs in
            let lhsRetry = lhs.status == .failed, rhsRetry = rhs.status == .failed
            if lhsRetry != rhsRetry { return !lhsRetry }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    /// Newest cloud changes are installed first, so a note just recorded on
    /// another device arrives before a long catch-up of older ones.
    static func downloadOrder(_ summaries: [RemoteRecordingSummary]) -> [RemoteRecordingSummary] {
        summaries.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Newest of the primary file and its sidecar — where every local edit
    /// (transcript, card, OCR, attachment list) lands.
    static func localVersion(of primaryURL: URL) -> Date? {
        let fm = FileManager.default
        let dates = [primaryURL, FileStore.metadataURL(forRecordingURL: primaryURL)].compactMap {
            (try? fm.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        return dates.max()
    }

    /// Queues notes edited on this device since they last matched the cloud.
    /// Before this, a note went up once — usually right after recording,
    /// before its transcript existed — and nothing it gained later ever
    /// reached the other device.
    @discardableResult
    public func enqueueLocalChanges(limit: Int = 200) async -> Int {
        do { return try await enqueueLocalChangesPersisted(limit: limit) }
        catch {
            log("[CloudSync] enqueue local changes failed: \(error)")
            return 0
        }
    }

    /// syncNow must not download over local edits whose queue write failed.
    private func enqueueLocalChangesPersisted(limit: Int) async throws -> Int {
        try await stateStore.validatePersistence()
        let entries = await stateStore.entries(with: [.uploaded, .downloaded])
        let found = Self.localEdits(among: entries, limit: limit, noteFiles: &noteFiles)
        // A note being recorded changes every few seconds; it is queued when
        // it is finished (`enqueueNewRecording`), not as it grows.
        let uploads = found.uploads.filter { !CaptureInProgress.contains($0.localURL) }
        try await stateStore.enqueueUploads(uploads, localVersions: found.baselines)
        let enqueued = uploads.count
        if enqueued > 0 { log("[CloudSync] queued \(enqueued) locally changed notes") }
        return enqueued
    }

    /// `FileStore.resolveRelativePath` with the library folder looked up once
    /// per pass; absolute paths and URLs go through the shared resolver as before.
    static func resolveLedgerPath(_ path: String, base: URL) -> URL {
        if path.contains("://") || path.hasPrefix("/") { return FileStore.resolveRelativePath(path) }
        return base.appendingPathComponent(path)
    }

    /// The file's sidecar names a different record. Two cloud records with the
    /// same file name (one PDF imported on both devices) used to install into
    /// one file and then overwrite each other on every sync.
    static func isOwnedByAnotherRecord(_ url: URL, syncId: SyncRecordingID) -> Bool {
        guard let owner = RecordingSyncMetadata.readSyncID(for: url) else { return false }
        return owner != syncId
    }

    /// An upload writes the sidecar's syncId a moment before the ledger entry.
    static let legacyEditSlack: TimeInterval = 5

    /// Queues notes the ledger has never seen: made while sync was off (an
    /// unsigned dev build), by a path that queues nothing itself (the CLI's
    /// `create_note`), or lost between the file and the ledger (a failed
    /// enqueue, a quit). Split-off notes are left out.
    @discardableResult
    public func enqueueUntracked(limit: Int = 200) async -> Int {
        let summary = await RecordingSyncBackfillService(builder: builder, stateStore: stateStore).run(
            options: RecordingSyncBackfillOptions(dryRun: false, limit: limit, onlyUntracked: true, batchSize: limit)
        )
        if summary.enqueued > 0 { log("[CloudSync] queued \(summary.enqueued) notes that were never synced") }
        return summary.enqueued
    }

    /// How far before the last sync an incremental scan reaches back. Builds
    /// before 2026-10-20 stamped a record with the uploader's file time, not
    /// when it reached the server, so "after the last sync" missed every note
    /// uploaded after the other device had synced past its file time. Newer
    /// uploads carry the upload time; the window and the periodic full scan
    /// cover records from older builds.
    static let incrementalLookback: TimeInterval = 14 * 24 * 3600
    /// Uploads now carry their upload time, so a fresh one is always inside a
    /// few minutes of the last sync; the margin covers device clock skew.
    static let quickLookback: TimeInterval = 10 * 60

    @discardableResult
    public func downloadRemoteChanges(fullScan: Bool = false, recentOnly: Bool = false) async throws -> Bool {
        try await stateStore.validatePersistence()
        let state = await stateStore.snapshot()
        let lookback = recentOnly ? Self.quickLookback : Self.incrementalLookback
        let since = fullScan ? nil : state.lastSyncAt.map { $0.addingTimeInterval(-lookback) }
        let scanStartedAt = Date()
        let summaries: [RemoteRecordingSummary]
        do {
            summaries = Self.downloadOrder(try await transport.fetchChangeSummaries(since: since))
            downloadAwaitsNetwork = false
        } catch {
            downloadAwaitsNetwork = Self.isNetworkLoss(error)
            throw error
        }
        var didApplyRemoteChanges = false
        var failures = 0
        var localSyncIDs: [String: URL]?
        for summary in summaries {
            let localEntry = await stateStore.entry(for: summary.syncId)
            if let localEntry, !Self.isNewer(summary.updatedAt, than: localEntry.updatedAt) {
                continue
            }
            do {
                if summary.isDeleted {
                    // A tombstone for a record this device never held changes
                    // nothing here; counting it made Studio reload the whole
                    // library every few minutes (2026-12-03: ~370 a day).
                    if try await applyTombstone(syncId: summary.syncId, updatedAt: summary.updatedAt) {
                        didApplyRemoteChanges = true
                    }
                    continue
                }
                if localEntry == nil {
                    // A note already on disk whose ledger entry was lost:
                    // record it rather than re-installing over local analysis.
                    if localSyncIDs == nil { localSyncIDs = Self.indexLocalSyncIDs() }
                    if let existing = localSyncIDs?[summary.syncId.rawValue] {
                        try await stateStore.markDownloaded(summary.syncId, localURL: existing, updatedAt: summary.updatedAt)
                        continue
                    }
                }
                // Old ledgers can point two records at one file; install the
                // other record beside it instead of over it.
                let existingLocalURL = localEntry
                    .map { FileStore.resolveRelativePath($0.localRelativePath) }
                    .flatMap { Self.isOwnedByAnotherRecord($0, syncId: summary.syncId) ? nil : $0 }
                let started = Date()
                let remote = try await transport.fetchBundle(
                    syncId: summary.syncId,
                    skipping: Self.reusableLocalFile(existingLocalURL: existingLocalURL)
                )
                let primaryURL = try install(remote, existingLocalURL: existingLocalURL)
                // `lag`: from the upload that changed the record to its
                // arrival here — the delay the user feels.
                log(Self.transferLine(
                    "downloaded", syncId: summary.syncId,
                    files: remote.files.map { ($0.descriptor.role, UInt64($0.data.count)) },
                    skipped: max(0, remote.manifest.files.count - remote.files.count),
                    seconds: Date().timeIntervalSince(started),
                    extra: "lag=\(Int(Date().timeIntervalSince(summary.updatedAt).rounded()))"
                ))
                // Stamp with the record's own time: that is what the next scan
                // compares against.
                if let localEntry, [.pendingUpload, .failed].contains(localEntry.status) {
                    // Edited here too: the merged sidecar still has to go up.
                    try await stateStore.enqueueUpload(syncId: summary.syncId, localURL: primaryURL, updatedAt: summary.updatedAt)
                } else {
                    try await stateStore.markDownloaded(
                        summary.syncId,
                        localURL: primaryURL,
                        updatedAt: summary.updatedAt,
                        localModifiedAt: Self.localVersion(of: primaryURL)
                    )
                }
                freshlyDownloaded.append(primaryURL)
                didApplyRemoteChanges = true
            } catch {
                try await stateStore.validatePersistence()
                failures += 1
                log("[CloudSync] download \(summary.syncId) failed: \(error)")
                // Throttled or offline, every next request fails the same way and
                // only prolongs the throttle (2026-11-21: ~13 000 refused requests
                // in 20 minutes after a 4 500-note migration). Stop; the window
                // still covers the rest, so the next sync picks them up.
                if Self.stopsPass(error) {
                    if Self.isNetworkLoss(error) { downloadAwaitsNetwork = true }
                    log("[CloudSync] download pass stopped: CloudKit throttled or network lost; the rest waits for the next sync")
                    break
                }
            }
        }
        // A failed item is retried next time only if the window still covers it.
        if failures == 0 {
            try await stateStore.noteLastSyncAt(scanStartedAt)
        }
        return didApplyRemoteChanges
    }

    /// CloudKit refuses or cannot be reached: the next request would fail
    /// too. Stops a download or an upload pass.
    static func stopsPass(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return [.requestRateLimited, .serviceUnavailable, .zoneBusy,
                .networkFailure, .networkUnavailable].contains(error.code)
    }

    /// How long CloudKit asked to wait before the next request, capped at an
    /// hour; nil when it named no time (the pass just stops, as before).
    static func retryAfter(_ error: Error) -> TimeInterval? {
        guard let seconds = (error as? CKError)?.retryAfterSeconds, seconds > 0 else { return nil }
        return min(seconds, 3600)
    }

    /// The device has no usable network — the case a returning network fixes
    /// (a throttle does not; it waits for the next pass).
    static func isNetworkLoss(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return [.networkFailure, .networkUnavailable].contains(error.code)
    }

    /// The ledger and the manifest store whole-second ISO dates, CloudKit keeps
    /// milliseconds. Compared raw, every record looked newer than its ledger
    /// entry and was re-installed on every scan.
    static func isNewer(_ remote: Date, than local: Date) -> Bool {
        remote.timeIntervalSince1970.rounded(.down) > local.timeIntervalSince1970.rounded(.down)
    }

    /// A file of an already-installed note that is the size the cloud lists
    /// and not older than the cloud's copy needs no download. Size alone is
    /// not enough: a text note edited without changing its byte count (one
    /// digit replaced) never reached the other device. The sidecar always
    /// downloads — it is what changes.
    static func reusableLocalFile(
        existingLocalURL: URL?
    ) -> @Sendable (RecordingBundleManifest, RecordingBundleFile) -> Bool {
        guard let existingLocalURL else { return { _, _ in false } }
        let localBase = existingLocalURL.deletingPathExtension().lastPathComponent
        let directory = existingLocalURL.deletingLastPathComponent()
        return { manifest, descriptor in
            guard descriptor.role != .metadata else { return false }
            let remoteBase = remoteBase(of: manifest)
            guard let name = localFileName(for: descriptor, remoteBase: remoteBase, localBase: localBase) else {
                return false
            }
            let local = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: local.path),
                  attributes[.size] as? UInt64 == descriptor.byteSize,
                  let modified = attributes[.modificationDate] as? Date else { return false }
            // `install` stamps a downloaded file with the cloud's time, so an
            // unchanged file compares equal; a file touched locally is newer.
            return !isNewer(descriptor.modifiedAt, than: modified)
        }
    }

    static func remoteBase(of manifest: RecordingBundleManifest) -> String {
        if !manifest.filenamePrefix.isEmpty { return manifest.filenamePrefix }
        return manifest.files.first(where: { $0.role == .primary })?.fileName.deletingPathExtension ?? ""
    }

    /// How many times the kept `NoteFileIndex` read a directory (tests).
    func noteFileSweeps() -> Int { noteFiles.sweeps }

    /// syncId → primary file for every note in the recordings directory that
    /// carries one. Only built when the cloud lists a record the ledger lacks.
    static func indexLocalSyncIDs() -> [String: URL] {
        RecordingSyncMetadata.loadPersistedCache()
        let directory = FileStore.recordingsDirectory()
        let notes: [URL] = autoreleasepool {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )) ?? []
            return FileRepository.noteFiles(in: files).values.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        var index: [String: URL] = [:]
        for url in notes {
            // Per note: a sidecar that has to be read leaves nothing behind for the next.
            autoreleasepool {
                if let syncId = RecordingSyncMetadata.readSyncID(for: url), index[syncId.rawValue] == nil {
                    index[syncId.rawValue] = url
                }
            }
        }
        return index
    }

    /// Returns the files installed by downloads since the last call and clears
    /// the list, so each downloaded note is handed to post-sync processing once.
    public func drainFreshlyDownloaded() -> [URL] {
        defer { freshlyDownloaded.removeAll() }
        return freshlyDownloaded
    }

    /// Per-note iCloud state for the note lists, from this engine's ledger.
    public func noteCloudStates() async -> NoteCloudStates {
        await stateStore.noteCloudStates()
    }

    /// The same with the ledger revision it was read at; nil while the ledger
    /// is still at `revision` (nothing was queued, sent or received since).
    public func noteCloudStates(unlessAt revision: UInt64?) async -> (states: NoteCloudStates, revision: UInt64)? {
        await stateStore.noteCloudStates(unlessAt: revision)
    }

    /// The ledger could not be read or written. That stays so until the app
    /// starts again, so every pass fails the same way: a caller on a timer
    /// should slow down rather than fail every few seconds.
    public func isLedgerUnusable() async -> Bool {
        do {
            try await stateStore.validatePersistence()
            return false
        } catch {
            return true
        }
    }

    /// The note was just moved to Trash. The syncId is read from the trashed
    /// sidecar (it travels with the note); the ledger keeps `originalURL`.
    /// Returns false for a note that never had a sync id — nothing to tell.
    @discardableResult
    public func markTrashed(trashedURL: URL, originalURL: URL) async throws -> Bool {
        try await markTrashedReporting(trashedURL: trashedURL, originalURL: originalURL) != .noCloudRecord
    }

    /// What became of a trashed note's tombstone.
    public enum TombstoneOutcome: String, Sendable {
        /// iCloud has it.
        case sent
        /// In the ledger as `pendingDelete`; a later sync sends it.
        case queued
        /// The note never had a record in iCloud: nothing to tell.
        case noCloudRecord
    }

    /// `markTrashed`, saying whether the tombstone went up now or waits.
    public func markTrashedReporting(trashedURL: URL, originalURL: URL) async throws -> TombstoneOutcome {
        guard let syncId = RecordingSyncMetadata.readSyncID(for: trashedURL) else { return .noCloudRecord }
        // The note-id fallback names notes that never reached the cloud too;
        // only a sync id in the sidecar or the ledger means a record exists.
        let inLedger = await stateStore.entry(for: syncId) != nil
        // A waiting handoff means an extension sent the note, or was sending
        // it, before this process adopted it.
        let known = RecordingSyncMetadata.readExplicitSyncID(for: trashedURL) != nil
            || ShareUploadHandoff.waiting(for: syncId.rawValue).exists
        guard known || inLedger else { return .noCloudRecord }
        let result = try await markDeleted([(syncId, originalURL)])
        return result.sent > 0 ? .sent : .queued
    }

    /// Queues the tombstones durably first, then tries to send them. Being
    /// offline is not an error here: whatever did not go up stays
    /// `.pendingDelete` and the next `uploadPending` / `syncNow` retries it.
    /// Throws only when the ledger cannot record the deletion.
    @discardableResult
    public func markDeleted(_ deletions: [(syncId: SyncRecordingID, localURL: URL)]) async throws -> (sent: Int, failed: Int) {
        guard !deletions.isEmpty else { return (0, 0) }
        try await stateStore.enqueueDeletions(deletions)
        let ids = Set(deletions.map(\.syncId))
        return try await flushPendingDeletes(only: ids)
    }

    /// A note came back from Trash: send it up again. The upload stamps the
    /// record with a fresh `updatedAt` and `isDeleted = false`, so devices
    /// that applied the tombstone install it again. A restore before the
    /// tombstone left this device simply replaces the queued delete.
    @discardableResult
    public func markRestored(recordingURL: URL) async throws -> Bool {
        guard let syncId = RecordingSyncMetadata.readSyncID(for: recordingURL) else { return false }
        try await stateStore.enqueueUpload(syncId: syncId, localURL: recordingURL)
        return true
    }

    /// Sends queued tombstones. Each one is stamped with the time it actually
    /// goes up: other devices scan "updated since their last sync", and a
    /// delete sent days after it happened must still count as new.
    @discardableResult
    public func flushPendingDeletes(only ids: Set<SyncRecordingID>? = nil) async throws -> (sent: Int, failed: Int) {
        try await stateStore.validatePersistence()
        var sent = 0
        var failed = 0
        for entry in await stateStore.entries(with: [.pendingDelete]) {
            if let ids, !ids.contains(entry.syncId) { continue }
            let stamp = Date()
            do {
                try await transport.markDeleted(syncId: entry.syncId, updatedAt: stamp)
                try await stateStore.markUploaded(entry.syncId, updatedAt: stamp)
                sent += 1
            } catch {
                try await stateStore.validatePersistence()
                try? await stateStore.markDeleteFailed(entry.syncId, error: error)
                failed += 1
                log("[CloudSync] tombstone \(entry.syncId) failed: \(error)")
            }
        }
        return (sent, failed)
    }

    /// A file inside Trash is never sent up as a live note.
    static func isInTrash(_ url: URL) -> Bool {
        isInTrash(url, trashPrefix: trashPathPrefix())
    }

    /// `isInTrash` with the trash folder's prefix (`trashPathPrefix()`)
    /// computed once by the caller.
    static func isInTrash(_ url: URL, trashPrefix: String) -> Bool {
        // Real paths on both sides: `resolvingSymlinksInPath()` drops
        // `/private` only from a path that exists, so a file already gone
        // from Trash did not match its own folder.
        let path = StoragePaths.listingForm(of: url.standardizedFileURL).path
        return path.hasPrefix(trashPrefix)
    }

    /// The trash folder's real path with a trailing `/`.
    static func trashPathPrefix() -> String {
        let trash = StoragePaths.listingForm(of: FileStore.trashDirectory().standardizedFileURL).path
        return trash.hasSuffix("/") ? trash : trash + "/"
    }

    /// Returns whether the tombstone changed anything on this device: a file
    /// moved to Trash or the ledger entry restamped. A record the ledger
    /// never knew changes nothing and is reported as such.
    private func applyTombstone(syncId: SyncRecordingID, updatedAt: Date) async throws -> Bool {
        guard let entry = await stateStore.entry(for: syncId) else { return false }
        let localURL = FileStore.resolveRelativePath(entry.localRelativePath)
        if FileManager.default.fileExists(atPath: localURL.path) {
            _ = RecordingTrashSupport.moveToTrash(file: localURL)
        }
        try await stateStore.markDownloaded(syncId, localURL: localURL, updatedAt: updatedAt)
        return true
    }

    @discardableResult
    private func install(
        _ remote: RemoteRecordingBundle,
        existingLocalURL: URL?
    ) throws -> URL {
        let directory = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // The primary may have been skipped as already present, so name things
        // from the manifest rather than from the files that came down.
        guard let primary = remote.manifest.files.first(where: { $0.role == .primary })
            ?? remote.files.first(where: { $0.descriptor.role == .primary })?.descriptor else {
            throw RecordingSyncError.invalidCloudPayload("bundle has no primary file")
        }

        let remoteBase = Self.remoteBase(of: remote.manifest).isEmpty
            ? primary.fileName.deletingPathExtension
            : Self.remoteBase(of: remote.manifest)
        let primaryExtension = primary.fileName.pathExtension
        let localBase = chooseLocalBase(
            desiredBase: remoteBase,
            primaryExtension: primaryExtension,
            syncId: remote.manifest.syncId,
            existingLocalURL: existingLocalURL
        )

        var nameMap: [String: String] = [:]
        for descriptor in remote.manifest.files + remote.files.map(\.descriptor) {
            guard let localName = Self.localFileName(
                for: descriptor,
                remoteBase: remoteBase,
                localBase: localBase
            ) else {
                // A name that is not a plain file name (a path, `.`, `..`)
                // could write outside the recordings folder: skip that file.
                log("[CloudSync] \(remote.manifest.syncId): skipped unsafe file name in manifest")
                continue
            }
            nameMap[descriptor.fileName] = localName
        }
        guard nameMap[primary.fileName] != nil else {
            throw RecordingSyncError.invalidCloudPayload("primary file name is not a plain file name")
        }

        var primaryURL: URL? = nameMap[primary.fileName].map { directory.appendingPathComponent($0) }
        var attachments: [URL] = []
        for file in remote.files {
            guard let localName = nameMap[file.descriptor.fileName] else { continue }
            let destination = directory.appendingPathComponent(localName)
            if file.descriptor.role == .metadata {
                let data = remappedMetadata(
                    file.data,
                    nameMap: nameMap,
                    syncId: remote.manifest.syncId
                )
                guard let incoming = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw RecordingSyncError.invalidCloudPayload("sidecar \(file.descriptor.fileName) is not a JSON object")
                }
                // Merge, never replace: the remote copy wins key by key,
                // but what only this device wrote (its analysis, OCR) is
                // not in the remote sidecar and must survive an update.
                try FileStore.mutateSidecar(at: destination) { current in
                    let localTranscription = current["transcription"]
                    current.merge(incoming) { _, remote in remote }
                    if let record = localTranscription as? [String: Any] {
                        if let phoneText = incoming["transcription"] as? String {
                            current["transcription"] = Self.mergedTranscription(record, phoneText: phoneText)
                        } else if let remote = incoming["transcription"] as? [String: Any] {
                            current["transcription"] = Self.mergedTranscription(record, remote: remote)
                        }
                    }
                    return true
                }
            } else {
                try file.data.write(to: destination, options: .atomic)
            }
            _ = FileStore.trySetFileDates(
                destination,
                created: remote.manifest.createdAt,
                modified: file.descriptor.modifiedAt
            )
            if file.descriptor.role == .primary {
                primaryURL = destination
            } else if file.descriptor.role == .attachment {
                attachments.append(destination)
            }
        }

        guard let primaryURL, FileManager.default.fileExists(atPath: primaryURL.path) else {
            throw RecordingSyncError.invalidCloudPayload("primary file was not installed")
        }
        try RecordingSyncMetadata.setSyncID(
            remote.manifest.syncId,
            for: primaryURL,
            now: remote.manifest.updatedAt
        )
        // One note = one media: a device that still holds this note unsplit
        // sends `attachments` back. Split it here, the one place sync reads
        // the key, so no other reader has to.
        AttachmentSplitMigration.splitSyncedParent(
            sidecar: FileStore.metadataURL(forRecordingURL: primaryURL),
            library: directory.deletingLastPathComponent()
        )
        // A split-off note arriving after its unsplit parent settles that parent.
        AttachmentSplitMigration.splitParentOfSyncedChild(
            sidecar: FileStore.metadataURL(forRecordingURL: primaryURL),
            library: directory.deletingLastPathComponent()
        )
        // The other old form: files the other device bundled as the note's
        // attachments. Each becomes a note of its own here (or goes, as a
        // byte-identical copy of a file the note keeps).
        AttachFileSplit.splitInstalled(attachments, primary: primaryURL,
                                       library: directory.deletingLastPathComponent())
        return primaryURL
    }

    private func chooseLocalBase(
        desiredBase remoteDesiredBase: String,
        primaryExtension: String,
        syncId: SyncRecordingID,
        existingLocalURL: URL?
    ) -> String {
        let desiredBase: String
        if let existingLocalURL {
            let ledgerBase = existingLocalURL.deletingPathExtension().lastPathComponent
            desiredBase = RecordingIdentity.portableLegacyFileName(ledgerBase)
            if ledgerBase == desiredBase || FileManager.default.fileExists(atPath: existingLocalURL.path) {
                return ledgerBase
            }
        } else {
            desiredBase = RecordingIdentity.portableLegacyFileName(remoteDesiredBase)
        }
        let compactID = syncId.rawValue
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
        let lengths = [8, 12, compactID.count]
        var candidates = [desiredBase]
        for length in lengths where length > 0 {
            let token = String(compactID.prefix(length))
            let short = String(compactID.prefix(min(8, compactID.count)))
            if !short.isEmpty, desiredBase.uppercased().hasSuffix("_\(short)") {
                candidates.append(
                    String(desiredBase.dropLast(short.count)) + token
                )
            } else {
                candidates.append("\(desiredBase)_\(token)")
            }
        }

        for candidate in candidates {
            let primary = FileStore.recordingsDirectory()
                .appendingPathComponent(candidate)
                .appendingPathExtension(primaryExtension)
            let metadata = FileStore.metadataURL(forRecordingURL: primary)
            let primaryExists = FileManager.default.fileExists(atPath: primary.path)
            let metadataExists = FileManager.default.fileExists(atPath: metadata.path)
            if !primaryExists && !metadataExists {
                return candidate
            }
            if RecordingSyncMetadata.readSyncID(for: primary) == syncId {
                return candidate
            }
        }

        let stableBase = candidates.last ?? desiredBase
        var index = 2
        while true {
            let candidate = "\(stableBase)_\(index)"
            let primary = FileStore.recordingsDirectory()
                .appendingPathComponent(candidate)
                .appendingPathExtension(primaryExtension)
            if !FileManager.default.fileExists(atPath: primary.path),
               !FileManager.default.fileExists(
                    atPath: FileStore.metadataURL(forRecordingURL: primary).path
               ) {
                return candidate
            }
            index += 1
        }
    }

    /// A name usable as one file inside the recordings folder: not empty,
    /// not `.`/`..`, and its own last path component (no `/`).
    static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
            && (name as NSString).lastPathComponent == name
    }

    /// The local name for a manifest file, or nil when the manifest's name
    /// (or the name it maps to) is not a plain file name.
    static func localFileName(
        for descriptor: RecordingBundleFile,
        remoteBase: String,
        localBase: String
    ) -> String? {
        let name = descriptor.fileName
        guard isPlainFileName(name) else { return nil }
        let mapped = mappedFileName(name, role: descriptor.role, remoteBase: remoteBase, localBase: localBase)
        return isPlainFileName(mapped) ? mapped : nil
    }

    private static func mappedFileName(
        _ name: String,
        role: RecordingBundleFileRole,
        remoteBase: String,
        localBase: String
    ) -> String {
        if name == remoteBase
            || name.hasPrefix("\(remoteBase).")
            || name.hasPrefix("\(remoteBase)_") {
            return localBase + name.dropFirst(remoteBase.count)
        }

        switch role {
        case .primary:
            return URL(fileURLWithPath: localBase)
                .appendingPathExtension(name.pathExtension)
                .lastPathComponent
        case .metadata:
            return "\(localBase).meta.json"
        case .attachment:
            // Installed under the old name for a moment: `install` splits it at once.
            return "\(localBase)\(AttachFileSplit.marker)\(name)"
        case .screenshot:
            return "\(localBase)_screen_\(name)"
        case .mini, .other:
            return "\(localBase)_\(name)"
        }
    }

    /// The iPhone keeps `transcription` as a plain string: its live text, or
    /// the user's own edit of a text note. Text this Mac already holds is an
    /// echo and changes nothing; new text is the phone's edit and becomes the
    /// transcript, with the replaced run kept in `previousRuns`.
    static func mergedTranscription(_ record: [String: Any], phoneText: String) -> [String: Any] {
        let text = phoneText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Archived runs count too: a phone still holding an edit this Mac
        // already took and since re-transcribed must not bring it back.
        let archived = (record[transcriptionPreviousRunsKey] as? [[String: Any]] ?? []).map { $0["transcript"] }
        let known = ([record["transcript"], record["localTranscript"]] + archived).compactMap {
            ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, !known.contains(text) else { return record }
        var merged = record
        archivePreviousRun(in: &merged, replacingWith: text)
        merged["transcript"] = text
        // Not a model's run any more: the old provider/model would mislabel it.
        merged.removeValue(forKey: "provider")
        merged.removeValue(forKey: "model")
        return merged
    }

    /// Both devices hold a full transcript record. The remote one wins, but a
    /// different local transcript joins its `previousRuns` instead of being
    /// dropped, and an empty remote transcript (no speech, not yet run) never
    /// replaces local text.
    static func mergedTranscription(_ local: [String: Any], remote: [String: Any]) -> [String: Any] {
        func text(_ value: Any?) -> String {
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let remoteText = text(remote["transcript"])
        guard !remoteText.isEmpty else { return text(local["transcript"]).isEmpty ? remote : local }
        // Live text only (a phone still recording or not yet run) never
        // replaces a file run here; it updates this note's live text.
        if TranscriptRuns.isRealtimeCopy(remote), local["provider"] is String {
            var merged = local
            merged["localTranscript"] = remoteText
            return merged
        }
        var archive = local
        archivePreviousRun(in: &archive, replacingWith: remoteText)
        var runs = remote[transcriptionPreviousRunsKey] as? [[String: Any]] ?? []
        var seen = Set(runs.map { text($0["transcript"]) } + [remoteText])
        for run in archive[transcriptionPreviousRunsKey] as? [[String: Any]] ?? []
        where seen.insert(text(run["transcript"])).inserted {
            runs.append(run)
        }
        guard !runs.isEmpty else { return remote }
        trimPreviousRuns(&runs)
        var merged = remote
        merged[transcriptionPreviousRunsKey] = runs
        return merged
    }

    private func remappedMetadata(
        _ data: Data,
        nameMap: [String: String],
        syncId: SyncRecordingID
    ) -> Data {
        guard var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }

        func remapPath(_ raw: String) -> String {
            var result = raw
            for (remoteName, localName) in nameMap.sorted(by: { $0.key.count > $1.key.count }) {
                result = result.replacingOccurrences(of: remoteName, with: localName)
            }
            return result
        }

        let pathKeys: Set<String> = ["recordingURL", "note_file", "url", "audioPath"]
        func remap(_ value: Any, key: String? = nil) -> Any {
            if let string = value as? String, let key, pathKeys.contains(key) {
                return remapPath(string)
            }
            if let dictionary = value as? [String: Any] {
                var result: [String: Any] = [:]
                for (nestedKey, nestedValue) in dictionary {
                    result[nestedKey] = remap(nestedValue, key: nestedKey)
                }
                return result
            }
            if let array = value as? [Any] {
                return array.map { remap($0) }
            }
            return value
        }

        json = remap(json) as? [String: Any] ?? json
        json[RecordingSyncMetadata.syncIdKey] = syncId.rawValue
        json[RecordingSyncMetadata.syncUpdatedAtKey] = wimmSyncDateString(Date())
        if UUID(uuidString: syncId.rawValue) != nil {
            json[RecordingIdentity.metadataKey] = syncId.rawValue
        }
        return (try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? data
    }
}

private extension String {
    var deletingPathExtension: String {
        (self as NSString).deletingPathExtension
    }

    var pathExtension: String {
        (self as NSString).pathExtension
    }
}
