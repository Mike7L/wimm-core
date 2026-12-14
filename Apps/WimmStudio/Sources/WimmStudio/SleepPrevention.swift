import Foundation
import Observation

/// Prevents macOS from entering idle system sleep while enabled by the user.
/// Backed by `ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled)`
/// so display sleep remains unaffected and the assertion is released automatically
/// if the process exits.
@Observable
@MainActor
final class SleepPrevention {
    static let defaultsKey = "WimmStudio.keepAwake"
    private static let reason = "Wimm Studio: Keep Mac awake while working"

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults?.set(isEnabled, forKey: Self.defaultsKey)
            syncActivity()
        }
    }

    @ObservationIgnored private var activity: AnyObject?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let beginActivity: (String) -> AnyObject
    @ObservationIgnored private let endActivity: (AnyObject) -> Void

    init(
        defaults: UserDefaults? = .standard,
        beginActivity: @escaping (String) -> AnyObject = { reason in
            ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: reason)
        },
        endActivity: @escaping (AnyObject) -> Void = { token in
            if let token = token as? NSObjectProtocol {
                ProcessInfo.processInfo.endActivity(token)
            }
        }
    ) {
        self.defaults = defaults
        self.beginActivity = beginActivity
        self.endActivity = endActivity
        self.isEnabled = defaults?.bool(forKey: Self.defaultsKey) ?? false
        syncActivity()
    }

    /// Releases the OS power assertion when the app terminates without altering
    /// the saved user preference.
    func shutdown() {
        guard let activity else { return }
        endActivity(activity)
        self.activity = nil
    }

    private func syncActivity() {
        if isEnabled {
            if activity == nil {
                activity = beginActivity(Self.reason)
            }
        } else if let activity {
            endActivity(activity)
            self.activity = nil
        }
    }
}
