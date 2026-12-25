import Foundation
import os
import WimmDomain
#if os(macOS) && canImport(Security)
import Security
#endif

/// Runs the synchronization of notes: when a pass runs, one at a time, and the talk with iCloud. What is queued,
/// sent, merged, installed and deleted, and the ledger itself, are the Rust core's (`Rust/crates/wimm-core/src/sync.rs`).
public actor CloudRecordingSyncService {
    private let core: RustCore
    private let cloud: any SyncCloud
    /// Files that downloads installed, until a caller drains them: a note made on another device may still need its
    /// text or a card.
    private var freshlyDownloaded: [URL] = []
    /// The last download or upload stopped because the network was gone (`SyncNetworkRetry`).
    private var downloadAwaitsNetwork = false
    private var uploadAwaitsNetwork = false
    /// One `syncNow` pass at a time: a push, the background task and the app each ask for theirs.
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
    /// An upload took in another device's version first; the next `syncNow` reports it.
    private var mergedWhileSending = false
    private var syncFollowUpWaiters: [UUID: CheckedContinuation<Bool, Error>] = [:]
    /// One `uploadPending` pass at a time; a call meanwhile asks for one
    /// more pass after it (`uploadAgain`) and waits for that one.
    private var uploadPassRunning = false
    private var uploadAgain = false
    private var uploadAgainWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    /// The personal document's snapshot, carried along by every sync; only
    /// the live service has one, so tests never reach a real document.
    public nonisolated let documentSync: PersonalDocumentSync?
    /// `secretary/review_queue.md`, published beside the document.
    public nonisolated let reviewQueueSync: PersonalDocumentSync?
    /// The iPhone's event logs on their way to the Mac; live service only.
    public nonisolated let logSync: DeviceLogSync?

    public init(
        core: RustCore, cloud: any SyncCloud, documentSync: PersonalDocumentSync? = nil,
        reviewQueueSync: PersonalDocumentSync? = nil, logSync: DeviceLogSync? = nil
    ) {
        self.core = core
        self.cloud = cloud
        self.documentSync = documentSync
        self.reviewQueueSync = reviewQueueSync
        self.logSync = logSync
    }

    /// The app's one sync engine: its passes must not run beside each other. nil without the entitlement or the core.
    public static func live() -> CloudRecordingSyncService? { sharedLive }

    private static let containerIdentifier = "iCloud.com.micha.wimm"
    private static let sharedLive = makeLive()
    /// The live service's container; nil where there is no live sync.
    static var liveContainerIdentifier: String? { sharedLive == nil ? nil : containerIdentifier }

    /// Work another module hangs on every sync pass (the secretary workspace, which
    /// lives above this module). Registered once at launch; runs after the document.
    private static let companions = OSAllocatedUnfairLock(initialState: [@Sendable () async -> Void]())
    public static func addSyncCompanion(_ companion: @escaping @Sendable () async -> Void) {
        companions.withLock { $0.append(companion) }
    }

    private static func makeLive() -> CloudRecordingSyncService? {
        #if canImport(CloudKit)
        #if os(macOS)
        guard hasCloudKitEntitlement(containerIdentifier: containerIdentifier) else {
            log("[CloudSync] disabled: missing CloudKit entitlement for \(containerIdentifier)")
            return nil
        }
        #endif
        guard let core = RustCore.current else {
            log("[CloudSync] disabled: no core")
            return nil
        }
        let device: String
        do { device = try SyncDevice.id(core) } catch {
            log("[CloudSync] disabled: \(error)")
            return nil
        }
        return CloudRecordingSyncService(
            core: core,
            cloud: CloudKitSyncCloud(containerIdentifier: containerIdentifier),
            documentSync: PersonalDocumentSync.makeLive(deviceID: device, containerIdentifier: containerIdentifier),
            reviewQueueSync: PersonalDocumentSync.makeLive(deviceID: device, containerIdentifier: containerIdentifier, channel: .reviewQueue),
            logSync: DeviceLogSync.makeLive(core: core, containerIdentifier: containerIdentifier)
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
        do { try await cloud.subscribe() }
        catch { log("[CloudSync] push subscription failed: \(error)") }
    }

    /// Queues a note that is finished, under its sync id.
    public func enqueueNewRecording(_ recordingURL: URL) async throws {
        let _: Empty = try core.sync(SyncAdd(file: recordingURL.lastPathComponent))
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
            try queueLocal(untracked: fullScan, edits: !recentOnly || fullScan)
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
        defer { mergedWhileSending = false }
        return didApplyRemoteChanges || mergedWhileSending
    }

    /// Queues what the extensions left, notes the ledger has never seen and notes edited here. A note being recorded
    /// is queued when it is finished.
    private func queueLocal(untracked: Bool, edits: Bool) throws {
        let done: SyncDone = try core.sync(SyncQueue(untracked: untracked, edits: edits, capturing: CaptureInProgress.all()))
        tell(done.log)
    }

    private func downloadRemoteChanges(fullScan: Bool, recentOnly: Bool) async throws -> Bool {
        let window: SyncWindow.Answer = try core.sync(SyncWindow(full: fullScan, recent: recentOnly))
        let changes: [SyncSummary]
        do {
            changes = try await cloud.changes(since: window.since.map { Date(timeIntervalSince1970: Double($0) / 1000) })
            downloadAwaitsNetwork = false
        } catch {
            downloadAwaitsNetwork = try downloadFailed(nil, error).awaits_network
            throw error
        }
        let unseen: SyncUnseen.Answer = try core.sync(SyncUnseen(summaries: changes))
        tell(unseen.log ?? [])
        var changed = false
        var failed = false
        for summary in unseen.notes {
            do {
                if try await receive(summary) { changed = true }
            } catch {
                failed = true
                let failure = try downloadFailed(summary.id, error)
                if failure.awaits_network { downloadAwaitsNetwork = true }
                if failure.stops { break }
            }
        }
        // What failed is listed again only while the window still covers it.
        if !failed { let _: Empty = try core.sync(SyncWindowDone(started: window.started)) }
        return changed
    }

    private func downloadFailed(_ id: String?, _ error: Error) throws -> SyncFailure {
        let failure: SyncFailure = try core.sync(SyncDownloadFailed(id: id, error: SyncCloudError(error)))
        tell(failure.log)
        return failure
    }

    /// Takes one version of a record in. Returns whether it changed anything here.
    private func receive(_ summary: SyncSummary) async throws -> Bool {
        var step: SyncReceived = try core.sync(SyncReceive(summary: summary))
        tell(step.log ?? [])
        guard step.fetch_head == true else { return step.done?.changed ?? false }
        guard let head = try await cloud.head(of: summary.id) else { throw SyncError.noRecord }
        step = try core.sync(SyncFiles(summary: summary, head: head))
        // Deleted since it was listed.
        if step.deleted == true { step = try core.sync(SyncReceive(summary: head.summary)) }
        while let wanted = step.fetch, let receipt = step.receipt {
            let assets = try await cloud.assets(wanted, of: summary.id)
            step = try withExtendedLifetime(assets) {
                try core.sync(SyncArrived(receipt: receipt, assets: assets.files, tag: assets.tag))
            }
            tell(step.log ?? [])
        }
        if let file = step.done?.file { freshlyDownloaded.append(URL(fileURLWithPath: file)) }
        return step.done?.changed ?? false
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
        let box: SyncOutbox.Answer = try core.sync(SyncOutbox())
        tell(box.log)
        guard box.wait == nil else { return }
        uploadAwaitsNetwork = false
        for id in box.deletes {
            do {
                try await sendDelete(id)
            } catch {
                if try uploadFailed(id, .delete, error).stops { return }
            }
        }
        for id in box.notes {
            do {
                try await send(id)
            } catch {
                if try uploadFailed(id, .note, error).stops { return }
            }
        }
    }

    private func uploadFailed(_ id: String, _ step: SyncUploadFailed.Step, _ error: Error) throws -> SyncFailure {
        // An answer of the core itself is no answer of iCloud: the ledger may be unusable.
        if error is NoteReadError { throw error }
        let failure: SyncFailure = try core.sync(SyncUploadFailed(id: id, step: step, error: SyncCloudError(error)))
        tell(failure.log)
        if failure.awaits_network { uploadAwaitsNetwork = true }
        return failure
    }

    /// Sends a queued note. Another version in iCloud is taken in first, and the result of both is sent.
    private func send(_ id: String) async throws {
        for _ in 0...2 {
            let ready: SyncReady.Answer = try core.sync(SyncReady(id: id, capturing: CaptureInProgress.all()))
            tell(ready.log)
            guard ready.is_ready else { return }
            let head = try await cloud.head(of: id)
            let next: SyncNext = try core.sync(SyncNextUpload(id: id, head: head))
            tell(next.log ?? [])
            var unseen = next.changed
            if let plan = next.save {
                tell(plan.log)
                if let saved = try await cloud.save(plan, as: id, over: head) {
                    let done: SyncDone = try core.sync(SyncSent(receipt: plan.receipt, tag: saved.tag))
                    return tell(done.log)
                }
                // Another device saved between the two requests.
                unseen = try await cloud.head(of: id)?.summary
            }
            guard let unseen else { return }
            if try await receive(unseen) {
                mergedWhileSending = true
                remoteChangePasses &+= 1
            }
        }
        throw SyncError.keepsChanging
    }

    /// Whether iCloud has the deletion now.
    @discardableResult
    private func sendDelete(_ id: String) async throws -> Bool {
        let head = try await cloud.head(of: id)
        let next: SyncNext = try core.sync(SyncNextDelete(id: id, head: head))
        tell(next.log ?? [])
        guard let plan = next.save else {
            // Saved elsewhere after the delete here: that is judged first, as in a download.
            if let changed = next.changed { _ = try await receive(changed) }
            return false
        }
        guard try await cloud.save(plan, as: id, over: head) != nil else { throw SyncError.keepsChanging }
        let done: SyncDone = try core.sync(SyncDeleteSent(receipt: plan.receipt))
        tell(done.log)
        return true
    }

    /// Sends one deletion without waiting for a pass. What does not go now is sent by a later one.
    @discardableResult
    func sendDeleteNow(_ id: String) async -> Bool {
        do {
            return try await sendDelete(id)
        } catch {
            _ = try? uploadFailed(id, .delete, error)
            return false
        }
    }

    /// Returns the files installed by downloads since the last call and clears
    /// the list, so each downloaded note is handed to post-sync processing once.
    public func drainFreshlyDownloaded() -> [URL] {
        defer { freshlyDownloaded.removeAll() }
        return freshlyDownloaded
    }

    /// Per-note iCloud state for the note lists; nil while the ledger is still at `revision`.
    public func noteCloudStates(unlessAt revision: UInt64? = nil) async -> (states: NoteCloudStates, revision: UInt64)? {
        guard let answer: SyncStates.Answer = try? core.sync(SyncStates(unless: revision)),
              let revision = answer.revision else { return nil }
        return (NoteCloudStates(answer), revision)
    }

    /// The ledger could not be read or written. That stays so until the app
    /// starts again, so every pass fails the same way: a caller on a timer
    /// should slow down rather than fail every few seconds.
    public func isLedgerUnusable() async -> Bool {
        do {
            let _: Empty = try core.sync(SyncCheck())
            return false
        } catch {
            return true
        }
    }

    private func tell(_ lines: [String]) {
        for line in lines { log(line) }
    }
}
