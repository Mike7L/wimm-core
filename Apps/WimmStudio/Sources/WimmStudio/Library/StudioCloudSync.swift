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
    /// The last pass stopped because the network was gone.
    func isAwaitingNetwork() async -> Bool
}

extension StudioSyncService {
    func isAwaitingNetwork() async -> Bool { false }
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
    /// first read and while sync is off. Reread after every pass and upload.
    private(set) var cloudStates: NoteCloudStates?
    var isAvailable: Bool { service != nil }

    @ObservationIgnored private let service: (any StudioSyncService)?
    /// Light mode shows no note list, so nothing reads the badges: the ledger
    /// is not walked for them after every pass and `cloudStates` stays nil.
    @ObservationIgnored private let tracksCloudStates: Bool
    @ObservationIgnored private let uploadDelay: Duration
    @ObservationIgnored private let onRemoteChanges: @MainActor () -> Void
    @ObservationIgnored private let onDownloaded: @MainActor ([URL]) -> Void
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingUploads: Set<URL> = []
    @ObservationIgnored private var lastPullAt: Date?
    /// A quick pull asked for while a pass ran (a push, the sync button);
    /// it runs as soon as that pass ends.
    @ObservationIgnored private var quickPullRequested = false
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
         tracksCloudStates: Bool = true) {
        self.service = service
        self.tracksCloudStates = tracksCloudStates
        self.uploadDelay = uploadDelay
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
        pollTask = Task { [weak self] in
            // The badges need not wait for the first full pass.
            await self?.refreshCloudStates()
            await self?.sync(fullScan: true)
            var lastFullScan = Date()
            var lastIncrementalScan = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pollInterval))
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

    /// One two-way pass. Runs never overlap. Returns whether remote changes
    /// were applied to the library.
    @discardableResult
    func sync(fullScan: Bool, recentOnly: Bool = false) async -> Bool {
        guard service != nil, !isSyncing else { return false }
        isSyncing = true
        defer { isSyncing = false }
        quickPullRequested = false
        var applied = await runPass(fullScan: fullScan, recentOnly: recentOnly)
        while quickPullRequested {
            quickPullRequested = false
            applied = await runPass(fullScan: false, recentOnly: true) || applied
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
        } catch {
            lastError = error.localizedDescription
            log("[CloudSync] sync failed: \(error)")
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
        await refreshCloudStates()
    }

    func refreshCloudStates() async {
        guard tracksCloudStates, let service else { return }
        let states = await service.noteCloudStates()
        if states != cloudStates { cloudStates = states }
    }
}
