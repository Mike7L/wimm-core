import AppKit
import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// The slice of `CloudRecordingSyncService` Studio drives; a seam for tests.
protocol StudioSyncService: Sendable {
    func subscribeToChanges() async
    func syncNow(fullScan: Bool, recentOnly: Bool) async throws -> Bool
    func enqueueNewRecording(_ recordingURL: URL) async throws -> SyncRecordingID
    func uploadPending() async throws
    func drainFreshlyDownloaded() async -> [URL]
    func noteCloudStates() async -> NoteCloudStates
    /// The same, unless the ledger is still at `revision`: then nil, and
    /// nothing is rebuilt.
    func noteCloudStates(unlessAt revision: UInt64?) async -> (states: NoteCloudStates, revision: UInt64)?
    /// The last pass stopped because the network was gone.
    func isAwaitingNetwork() async -> Bool
    /// The ledger cannot be read or written, so every pass fails the same way.
    func isLedgerUnusable() async -> Bool
}

extension StudioSyncService {
    func noteCloudStates(unlessAt revision: UInt64?) async -> (states: NoteCloudStates, revision: UInt64)? {
        (await noteCloudStates(), (revision ?? 0) &+ 1)
    }
    func isAwaitingNetwork() async -> Bool { false }
    func isLedgerUnusable() async -> Bool { false }
}

extension CloudRecordingSyncService: StudioSyncService {}

/// Desktop↔iPhone sync for Studio. The engine is the app's one shared
/// `CloudRecordingSyncService.live()` (never a second instance: each holds its
/// own ledger); this class only decides *when* it runs, as Wimm's Reader does:
/// at launch, on a timer, when the app comes to the front, and shortly after a
/// note is saved here.
///
/// Downloaded notes go to `onDownloaded` (Studio queues a local file run for
/// recordings that arrived without one); no other post-download processing.
@MainActor @Observable
final class StudioCloudSync {
    /// Pushes are low priority and Apple may delay or drop them, so a cheap
    /// poll of the last few minutes caps how long an iPhone note can wait.
    static let pollInterval: TimeInterval = 15
    static let incrementalScanInterval: TimeInterval = 120
    static let fullScanInterval: TimeInterval = 30 * 60
    static let activationMinGap: TimeInterval = 30

    private(set) var isSyncing = false
    private(set) var lastSyncAt: Date?
    private(set) var lastError: String?
    /// Whether each note reached iCloud (the note list's badge); nil until
    /// first read and while sync is off. Asked for after every pass and
    /// upload, rebuilt only when the ledger changed since.
    private(set) var cloudStates: NoteCloudStates?
    var isAvailable: Bool { service != nil }

    @ObservationIgnored private let service: (any StudioSyncService)?
    /// Light mode shows no note list, so nothing reads the badges: the ledger
    /// is not walked for them after every pass and `cloudStates` stays nil.
    @ObservationIgnored private let tracksCloudStates: Bool
    @ObservationIgnored private let uploadDelay: Duration
    /// How long after `start` the launch pass begins. It walks the whole
    /// library; the first seconds belong to the app coming up and to a
    /// recording started right away. A note saved meanwhile goes up at once
    /// (`noteChanged`), and a push is still pulled.
    @ObservationIgnored private let launchDelay: Duration
    /// The ledger revision `cloudStates` was built from.
    @ObservationIgnored private var cloudStatesRevision: UInt64?
    /// Passes in a row that failed on an unusable ledger (`pollDelay`).
    @ObservationIgnored private(set) var ledgerFailures = 0
    @ObservationIgnored private let onRemoteChanges: @MainActor () -> Void
    @ObservationIgnored private let onDownloaded: @MainActor ([URL]) -> Void
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingUploads: Set<URL> = []
    @ObservationIgnored private var lastPullAt: Date?
    /// A quick pull asked for while a pass ran (a push, the sync button);
    /// it runs as soon as that pass ends.
    @ObservationIgnored private var quickPullRequested = false
    /// A full pass asked for while another pass ran (the launch pass behind a
    /// push's pull, the half-hour one); it runs as soon as that pass ends.
    @ObservationIgnored private var fullPassRequested = false
    /// The running pass is a full one: a full pass asked for now adds nothing.
    @ObservationIgnored private var runningFullPass = false
    @ObservationIgnored private var followUpTask: Task<Void, Never>?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    /// Runs a pass when the network comes back after one stopped offline
    /// (a Mac that slept with the lid closed, a lost Wi-Fi), instead of
    /// waiting for the next poll that happens to find the network.
    @ObservationIgnored private var networkRetry: SyncNetworkRetry?

    /// `service` is nil when this build carries no CloudKit entitlement
    /// (`CloudRecordingSyncService.live()` says so in the log); sync then stays
    /// off and every call is a no-op.
    init(service: (any StudioSyncService)? = CloudRecordingSyncService.live(),
         uploadDelay: Duration = .seconds(2),
         onRemoteChanges: @escaping @MainActor () -> Void,
         onDownloaded: @escaping @MainActor ([URL]) -> Void = { _ in },
         tracksCloudStates: Bool = true,
         launchDelay: Duration = .seconds(5)) {
        self.service = service
        self.tracksCloudStates = tracksCloudStates
        self.uploadDelay = uploadDelay
        self.launchDelay = launchDelay
        self.onRemoteChanges = onRemoteChanges
        self.onDownloaded = onDownloaded
    }

    func start() {
        guard service != nil, pollTask == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.activate() }
        }
        let retry = SyncNetworkRetry { [weak self] in
            await self?.networkReturned()
        }
        retry.start()
        networkRetry = retry
        // The launch pass follows shortly, so coming to the front before it
        // starts no pass of its own (as when the pass began at once).
        lastPullAt = Date()
        // Nobody waits for the timer's passes: they and all they await (the
        // ledger, the library scans, CloudKit) run below anything the user
        // started. A saved note, a push and the sync button keep their own
        // tasks, and a caller of higher priority raises a pass it waits behind.
        let launchDelay = self.launchDelay
        pollTask = Task(priority: .utility) { [weak self] in
            // The badges need not wait for the first full pass.
            await self?.refreshCloudStates()
            try? await Task.sleep(for: launchDelay)
            guard !Task.isCancelled else { return }
            await self?.sync(fullScan: true)
            var lastFullScan = Date()
            var lastIncrementalScan = Date()
            while !Task.isCancelled {
                let delay = self?.pollDelay ?? Self.pollInterval
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                // Records from older builds carry their file time, not their
                // upload time, so only a full pass is sure to see them.
                let full = Date().timeIntervalSince(lastFullScan) >= Self.fullScanInterval
                if full { lastFullScan = Date() }
                let recentOnly = !full
                    && Date().timeIntervalSince(lastIncrementalScan) < Self.incrementalScanInterval
                if !recentOnly { lastIncrementalScan = Date() }
                await self.sync(fullScan: full, recentOnly: recentOnly)
            }
        }
    }

    /// Instant sync: CloudKit pushes a silent notification on every change.
    /// Polling remains the fallback.
    func subscribeToPushes() {
        guard let service else { return }
        NSApp.registerForRemoteNotifications()
        Task { await service.subscribeToChanges() }
    }

    /// CloudKit's query index lags a save by seconds, so the pull right after
    /// a push often misses the record that caused it: pull again shortly after.
    static let pushFollowUps: [Duration] = [.seconds(5), .seconds(20)]

    /// A push can land mid-sync; remember it and pull again right after.
    func pushReceived() async {
        guard service != nil else { return }
        await pullForPush()
        followUpTask?.cancel()
        followUpTask = Task { [weak self] in
            for delay in Self.pushFollowUps {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.pullForPush()
            }
        }
    }

    private func pullForPush() async {
        if isSyncing { quickPullRequested = true; return }
        await sync(fullScan: false, recentOnly: true)
    }

    /// The sync button: what just arrived first (a quick pull of the newest
    /// uploads, then the library refreshes), the full reconciliation after.
    /// Pressed mid-pass, the quick pull runs right when that pass ends.
    func syncRequested() async {
        guard service != nil else { return }
        if isSyncing { quickPullRequested = true; return }
        await sync(fullScan: false, recentOnly: true)
        await sync(fullScan: true)
    }

    /// The network is back: retry only if the last pass stopped without it.
    func networkReturned() async {
        guard let service, await service.isAwaitingNetwork() else { return }
        log("[CloudSync] network is back: retrying the pass that stopped offline")
        if isSyncing { quickPullRequested = true; return }
        await sync(fullScan: false)
    }

    func stop() {
        networkRetry?.stop(); networkRetry = nil
        pollTask?.cancel(); pollTask = nil
        uploadTask?.cancel(); uploadTask = nil
        followUpTask?.cancel(); followUpTask = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    /// One two-way pass. Runs never overlap: a full pass asked for during a
    /// lesser one follows it (the launch pass behind a push's pull must not
    /// wait half an hour), anything else is dropped. Returns whether remote
    /// changes were applied to the library.
    @discardableResult
    func sync(fullScan: Bool, recentOnly: Bool = false) async -> Bool {
        guard service != nil else { return false }
        guard !isSyncing else {
            if fullScan, !runningFullPass { fullPassRequested = true }
            return false
        }
        isSyncing = true
        defer { isSyncing = false; runningFullPass = false }
        quickPullRequested = false
        var next: (full: Bool, recentOnly: Bool)? = (fullScan, recentOnly)
        var applied = false
        while let pass = next {
            runningFullPass = pass.full
            if pass.full { fullPassRequested = false }
            applied = await runPass(fullScan: pass.full, recentOnly: pass.recentOnly) || applied
            // A full pass also pulls what a quick one would.
            if fullPassRequested {
                next = (true, false)
            } else if quickPullRequested {
                next = (false, true)
            } else {
                next = nil
            }
            quickPullRequested = false
        }
        return applied
    }

    private func runPass(fullScan: Bool, recentOnly: Bool) async -> Bool {
        guard let service else { return false }
        lastPullAt = Date()
        var applied = false
        do {
            applied = try await service.syncNow(fullScan: fullScan, recentOnly: recentOnly)
            lastError = nil
            lastSyncAt = Date()
            ledgerFailures = 0
        } catch {
            lastError = error.localizedDescription
            if await service.isLedgerUnusable() {
                // The same failure until the app starts again: said on
                // failures 1, 2, 3, 5, 9…, not every pass (a full disk once
                // got this line 10 000 times in three days).
                if Self.shouldLogLedgerFailure(after: ledgerFailures) {
                    log("[CloudSync] sync failed, ledger unusable until relaunch (\(ledgerFailures + 1) in a row): \(error)")
                }
                ledgerFailures += 1
            } else {
                ledgerFailures = 0
                log("[CloudSync] sync failed: \(error)")
            }
        }
        // Drained every pass, failed ones too, so the hand-off list cannot grow.
        let downloaded = await service.drainFreshlyDownloaded()
        if !downloaded.isEmpty { onDownloaded(downloaded) }
        await refreshCloudStates()
        if applied {
            log("[CloudSync] remote changes applied")
            onRemoteChanges()
        }
        return applied
    }

    /// The wait before the timer's next pass: the poll interval, doubled for
    /// every pass in a row that failed on an unusable ledger, up to the full
    /// pass's half hour. Such a pass cannot succeed in this process.
    var pollDelay: TimeInterval { Self.pollDelay(afterLedgerFailures: ledgerFailures) }

    static func pollDelay(afterLedgerFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return pollInterval }
        // 2^7 × 15 s is already past the cap.
        return min(pollInterval * TimeInterval(1 << min(failures, 7)), fullScanInterval)
    }

    static func shouldLogLedgerFailure(after earlier: Int) -> Bool {
        earlier <= 0 || earlier & (earlier - 1) == 0
    }

    func activate() async {
        if let lastPullAt, Date().timeIntervalSince(lastPullAt) < Self.activationMinGap { return }
        await sync(fullScan: false)
    }

    /// A note was created or edited here. Saves arrive in bursts (a recording
    /// reports once when the audio is durable and again with its final text),
    /// so uploads wait a moment and go together.
    func noteChanged(_ file: URL) {
        guard service != nil else { return }
        pendingUploads.insert(file)
        guard uploadTask == nil else { return }
        uploadTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.uploadDelay)
            guard !Task.isCancelled else { return }
            await self.flushUploads()
        }
    }

    func flushUploads() async {
        uploadTask = nil
        guard let service else { return }
        let files = pendingUploads
        pendingUploads.removeAll()
        for file in files {
            do { _ = try await service.enqueueNewRecording(file) }
            catch { log("[CloudSync] enqueue failed for \(file.lastPathComponent): \(error)") }
        }
        do { try await service.uploadPending() }
        catch { log("[CloudSync] upload failed: \(error)") }
        // The upload may have merged another device's edit first.
        let merged = await service.drainFreshlyDownloaded()
        if !merged.isEmpty {
            onDownloaded(merged)
            onRemoteChanges()
        }
        await refreshCloudStates()
    }

    func refreshCloudStates() async {
        guard tracksCloudStates, let service else { return }
        // nil: the ledger is where the last read left it. A quiet poll used to
        // rebuild all 10 700 badges and compare them here, on the main actor.
        guard let read = await service.noteCloudStates(unlessAt: cloudStatesRevision) else { return }
        cloudStatesRevision = read.revision
        if read.states != cloudStates { cloudStates = read.states }
    }
}
