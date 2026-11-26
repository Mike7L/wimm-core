import Foundation
import WimmInfrastructure

/// Remembers that the launch-time one-note-one-media split last ran without
/// changing anything, so the next launches skip it (`WimmiOSApp.splitOldAttachFiles`).
/// It runs again with a new build (new code may split what the old one left)
/// or after `maxAge`, so the log keeps showing what is left — the evidence for
/// deleting the migration.
struct LaunchSplitGate {
    static let maxAge: TimeInterval = 7 * 24 * 3600
    static let key = "launchSplitIdle"

    let defaults: UserDefaults
    let build: String

    static var currentBuild: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let number = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(number))"
    }

    func isDue(now: Date) -> Bool {
        guard let stored = defaults.dictionary(forKey: Self.key),
              stored["build"] as? String == build,
              let at = stored["at"] as? Date else { return true }
        return now.timeIntervalSince(at) >= Self.maxAge || now < at
    }

    func record(idle: Bool, now: Date) {
        if idle {
            defaults.set(["build": build, "at": now], forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// Only files left where they are (or marks that stay): nothing was split, removed or moved.
    static func changedNothing(_ report: AttachFileSplit.Report) -> Bool {
        report.failed == 0
            && report.byAction.keys.allSatisfy { $0 == "left" }
            && report.markMoves.allSatisfy { $0.to == nil }
    }
}
