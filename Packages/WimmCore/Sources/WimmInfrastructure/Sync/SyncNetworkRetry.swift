import Foundation
import WimmDomain
#if canImport(Network)
import Network
#endif

/// When to run a sync pass because the network came back. Only a return
/// (no network → network) counts, never a path update while online, and
/// two runs are at least `minimumGap` apart: a flapping Wi-Fi must not turn
/// into a burst of CloudKit requests (the 2026-11-21 throttle).
public struct SyncNetworkRetryGate: Sendable {
    public static let minimumGap: TimeInterval = 60

    private var wasSatisfied: Bool?
    private var lastRunAt: Date?
    private var scheduled = false

    public init() {}

    /// The delay after which to run, or nil when this update needs no run.
    public mutating func pathChanged(satisfied: Bool, now: Date) -> TimeInterval? {
        defer { wasSatisfied = satisfied }
        // The first report is the state at start, not a return.
        guard satisfied, wasSatisfied == false, !scheduled else { return nil }
        scheduled = true
        let sinceLast = lastRunAt.map { now.timeIntervalSince($0) } ?? .infinity
        return max(SyncNetworkRetry.settleDelay, Self.minimumGap - sinceLast)
    }

    /// The scheduled run happened (whether or not a pass was needed).
    public mutating func ran(at now: Date) {
        scheduled = false
        lastRunAt = now
    }
}

/// Watches the network and calls `onReturn` when it comes back, so a pass
/// that stopped offline (`CloudRecordingSyncService.isAwaitingNetwork`) is
/// retried at once rather than at the next push or app launch. The caller
/// decides whether a pass is needed; this only says the network is back.
public final class SyncNetworkRetry: @unchecked Sendable {
    /// A path reports "satisfied" a moment before DNS and TLS work.
    static let settleDelay: TimeInterval = 3

    private let queue = DispatchQueue(label: "wimm.sync.network-retry")
    private var gate = SyncNetworkRetryGate()
    private let onReturn: @Sendable () async -> Void
    #if canImport(Network)
    private var monitor: NWPathMonitor?
    #endif

    public init(onReturn: @escaping @Sendable () async -> Void) {
        self.onReturn = onReturn
    }

    public func start() {
        #if canImport(Network)
        queue.async { [self] in
            guard monitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                self?.pathChanged(satisfied: path.status == .satisfied)
            }
            self.monitor = monitor
            monitor.start(queue: queue)
        }
        #endif
    }

    public func stop() {
        #if canImport(Network)
        queue.async { [self] in
            monitor?.cancel()
            monitor = nil
        }
        #endif
    }

    /// On `queue`.
    private func pathChanged(satisfied: Bool) {
        guard let delay = gate.pathChanged(satisfied: satisfied, now: Date()) else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.gate.ran(at: Date())
            let onReturn = self.onReturn
            Task { await onReturn() }
        }
    }
}
