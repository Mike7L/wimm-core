import Foundation

/// «Работаем вместе» (user's decision 2026-12-02, trial): the user names one task, does
/// it and dictates ordinary notes meanwhile. Those notes are the task's log. No note is
/// sent to a model by itself: Alyona reads the log when she is addressed, and once after
/// every five minutes without speech (`VikWorkPace`). Held in memory only: it ends with
/// the user's word, the panel button, private mode, or Studio quitting.
struct VikWorkSession: Equatable, Sendable {
    let task: String
    /// The date of the note that started it: the log is every note from that moment on.
    let startedAt: Date
}

/// When a check-in is due. Speech resets the count; three check-ins in a row with no
/// speech after them end the session at the next one, so a forgotten session stops paying.
struct VikWorkPace: Equatable, Sendable {
    var lastHeard: Date
    var lastCheckIn: Date?
    var unanswered = 0

    static let silenceBeforeCheckIn: TimeInterval = 300
    static let maxUnanswered = 3

    func quiet(now: Date) -> TimeInterval { now.timeIntervalSince(lastHeard) }
    func isDue(now: Date) -> Bool {
        now.timeIntervalSince(max(lastHeard, lastCheckIn ?? .distantPast)) >= Self.silenceBeforeCheckIn
    }
    var isAbandoned: Bool { unanswered >= Self.maxUnanswered }

    mutating func heard(_ now: Date) { lastHeard = now; unanswered = 0 }
    mutating func checkedIn(_ now: Date) { lastCheckIn = now; unanswered += 1 }
}
