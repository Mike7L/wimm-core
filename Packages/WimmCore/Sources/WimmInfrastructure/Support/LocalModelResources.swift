import Foundation
import Dispatch
import WimmDomain

/// Idle eviction always takes the same permit as inference/loading. Live sessions reserve
/// the permit between refreshes, and a completed split is never interrupted or discarded.
public enum LocalModelResources {
    // Measured on M1: warm model reload ~54 s for only 18–28 MB returned.
    // Keep normal sessions warm. An explicit diagnostic override can opt into idle trimming.
    static let registry: IdleModelRegistry = {
        let requested = ProcessInfo.processInfo.environment["WIMM_MODEL_IDLE_SECONDS"].flatMap(Double.init)
        let enabled = requested.map { $0.isFinite && $0 >= 60 } ?? false
        return IdleModelRegistry(idleSeconds: enabled ? requested! : 300, automaticallyTrim: enabled)
    }()
    static func used(_ id: String, release: @escaping @Sendable () async -> Void) async {
        _ = ModelMemoryPressure.shared
        await registry.record(id, release: release)
    }
    static func touch(_ id: String) async { await registry.touch(id) }
    public static func releaseUnused(force: Bool = false) async throws {
        try await LocalInferenceScheduler.shared.withPermit(priority: force ? .live : .background) {
            let protectLiveASR = await LocalInferenceScheduler.shared.hasLiveSessions
            await registry.evict(force: force, protectedPrefix: protectLiveASR ? "parakeet:" : nil)
        }
    }
    public static func loadedModels() async -> [String] { await registry.ids }

    /// The iPhone app went to the background: models other than Parakeet (the diarizer) are
    /// let go so a long background recording carries a smaller footprint. Parakeet always stays,
    /// so the next recording's live text never waits for a reload. Takes the permit at
    /// background priority: a running split finishes first and is never cut off. No-op on the Mac.
    public static func releaseForBackground() async throws {
        #if os(iOS)
        try await LocalInferenceScheduler.shared.withPermit(priority: .background) {
            _ = await registry.evict(force: true, protectedPrefix: "parakeet:", reason: "app in background")
        }
        #endif
    }

    /// Critical memory pressure: everything idle goes, except what `pressureProtectedPrefix` keeps.
    static func releaseUnderPressure() async throws {
        try await LocalInferenceScheduler.shared.withPermit(priority: .live) {
            let live = await LocalInferenceScheduler.shared.hasLiveSessions
            await registry.evict(force: true, protectedPrefix: pressureProtectedPrefix(liveSession: live),
                                 reason: "memory pressure")
        }
    }

    /// What memory pressure may not unload. On the Mac Parakeet always stays: unloading it
    /// returned about 20 MB (it lives in the helper process) and the next recording's live
    /// text then waited 0.3–134 s for the reload. On the iPhone it lives inside the app,
    /// so only a running live session keeps it.
    static func pressureProtectedPrefix(liveSession: Bool) -> String? {
        #if os(macOS)
        return "parakeet:"
        #else
        return liveSession ? "parakeet:" : nil
        #endif
    }
}

actor IdleModelRegistry {
    struct Entry { var used: Date; let release: @Sendable () async -> Void }
    private var entries: [String: Entry] = [:]
    private var timer: Task<Void, Never>?
    let idleSeconds: TimeInterval
    private let automaticallyTrim: Bool
    init(idleSeconds: TimeInterval = 300, automaticallyTrim: Bool = true) {
        self.idleSeconds = idleSeconds; self.automaticallyTrim = automaticallyTrim
    }
    var ids: [String] { entries.keys.sorted() }
    func record(_ id: String, at date: Date = Date(), release: @escaping @Sendable () async -> Void) {
        entries[id] = Entry(used: date, release: release)
        schedule()
    }
    func touch(_ id: String, at date: Date = Date()) {
        entries[id]?.used = date
        schedule()
    }
    /// Called while the global inference permit is held, including awaits in release callbacks.
    /// Returns the ids it unloaded; each one is a line in the event log.
    @discardableResult
    func evict(force: Bool, now: Date = Date(), protectedPrefix: String? = nil,
               reason: String? = nil) async -> [String] {
        let expired = entries.filter {
            if let protectedPrefix, $0.key.hasPrefix(protectedPrefix) { return false }
            return force || now.timeIntervalSince($0.value.used) >= idleSeconds
        }
        let ids = expired.keys.sorted()
        for id in ids {
            entries.removeValue(forKey: id)
            log("[Models] unloading \(id) (\(reason ?? (force ? "forced" : "idle")))")
            await expired[id]?.release()
        }
        schedule()
        return ids
    }
    private func schedule() {
        timer?.cancel(); timer = nil
        guard automaticallyTrim, let oldest = entries.values.map(\.used).min() else { return }
        let delay = max(1, idleSeconds - Date().timeIntervalSince(oldest))
        timer = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            try? await LocalModelResources.releaseUnused()
        }
    }
}

private final class ModelMemoryPressure: @unchecked Sendable {
    static let shared = ModelMemoryPressure()
    private let source: DispatchSourceMemoryPressure
    private init() {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.critical], queue: .global(qos: .utility))
        source.setEventHandler {
            Task { try? await LocalModelResources.releaseUnderPressure() }
        }
        source.resume()
    }
}
