#if os(iOS)
import UIKit
import WimmInfrastructure

/// Keeps a speaker split alive on the iPhone. The split after a Parakeet run is detached from
/// the processing job, so the job's own background time no longer covers it: without this a
/// split already computing was frozen with the app and its result lost.
@MainActor
enum SpeakerSplitBackgroundTime {
    static func install() {
        SpeakerTurnsBackfill.runGate = { SpeakerSplitGate.shared.allowsWork() }
        SpeakerTurnsBackfill.backgroundTimeHolder = { name, expired in
            let token = await MainActor.run {
                let token = Token()
                token.begin(name, expired: expired)
                return token
            }
            return { await token.end() }
        }
    }

    @MainActor
    final class Token {
        private var id: UIBackgroundTaskIdentifier = .invalid

        func begin(_ name: String, expired: @escaping @Sendable () -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                // The work is cancelled; the time must be handed back right here, or iOS kills the app.
                expired()
                MainActor.assumeIsolated { self?.end() }
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}

/// When speaker split work may run on the iPhone: the app is in front and no note records.
/// In the background the diarizer failed after a whole Parakeet re-read, and beside a recording
/// the split took every core. Set on the main actor (scene phase, the recorder's `isRecording`),
/// read from the split's own tasks; in memory only, a lock and two Bools, so setting it at a
/// recording's start costs capture nothing.
final class SpeakerSplitGate: @unchecked Sendable {
    static let shared = SpeakerSplitGate()

    private let lock = NSLock()
    private var isActive = false
    private var isCapturing = false
    private var workLeft = false

    func setActive(_ value: Bool) {
        lock.lock(); isActive = value; lock.unlock()
    }

    func setCapturing(_ value: Bool) {
        lock.lock(); isCapturing = value; lock.unlock()
    }

    /// In front and not recording.
    var isIdleForeground: Bool {
        lock.lock(); defer { lock.unlock() }
        return isActive && !isCapturing
    }

    /// Like `isIdleForeground`, but a "no" is remembered: split work was left (a deferred
    /// split, a paused pass), so the next idle activation runs the catch-up again.
    func allowsWork() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let allowed = isActive && !isCapturing
        if !allowed { workLeft = true }
        return allowed
    }

    func noteWorkLeft() {
        lock.lock(); workLeft = true; lock.unlock()
    }

    /// Whether work was left since the last call; clears it.
    func takeWorkLeft() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let left = workLeft
        workLeft = false
        return left
    }
}

/// Catches up splits that never landed (the app was killed mid-split, the diarizer failed, or
/// the split was deferred because the app was in the background or recording). One pass per
/// launch, plus another whenever the last one left work (`SpeakerSplitGate`). Only while the
/// hear model is Parakeet (otherwise the iPhone would download the models unasked), only in
/// front with no recording, never on a warm phone or in Low Power Mode.
@MainActor
enum SpeakerSplitCatchUp {
    /// A pass ran this launch; another runs only when work was left since.
    private static var started = false
    private static var task: Task<Void, Never>?

    /// Called on activation and when a recording ends.
    static func runOnceIfNeeded() {
        let gate = SpeakerSplitGate.shared
        guard task == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              ParakeetModel.isParakeet(Config.transcribeModel),
              deviceIsCool(), gate.isIdleForeground,
              !started || gate.takeWorkLeft() else { return }
        // What was left before this pass is in its list; only what this pass leaves counts.
        _ = gate.takeWorkLeft()
        started = true
        let language = UserDefaults.standard.string(forKey: DefaultsKey.transcriptionLanguage) ?? "Auto"
        let mayContinue: @Sendable () -> Bool = {
            guard deviceIsCool() else {
                gate.noteWorkLeft()
                return false
            }
            return gate.allowsWork()
        }
        task = Task.detached(priority: .utility) {
            // Out of the launch: sync, the share inbox and the queue go first.
            try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
            if !Task.isCancelled, mayContinue() {
                await SpeakerTurnsBackfill.runPending(languages: [language], mayContinue: mayContinue)
            }
            if Task.isCancelled { gate.noteWorkLeft() }
            await MainActor.run { Self.task = nil }
        }
    }

    /// The app left the foreground: no new candidate starts. A split already computing goes
    /// on under its own background time; the gate makes its failure there an interruption.
    static func cancel() {
        task?.cancel()
    }

    /// The catch-up re-reads whole recordings with two models: never on a warm phone or in
    /// Low Power Mode. A launch that skips it leaves `started` unset, so a later activation tries.
    nonisolated static func deviceIsCool() -> Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && info.thermalState == .nominal
    }
}
#endif
