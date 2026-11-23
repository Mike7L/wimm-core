#if os(iOS)
import AVFoundation

/// What an `AVAudioSession.interruptionNotification` said, decoupled from
/// `userInfo` so the policy below is testable.
enum AudioInterruptionEvent: Equatable {
    case began
    case ended(shouldResume: Bool)

    init?(_ userInfo: [AnyHashable: Any]?) {
        guard let raw = userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        switch type {
        case .began:
            self = .began
        case .ended:
            let options = (userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            self = .ended(shouldResume: options.contains(.shouldResume))
        @unknown default:
            return nil
        }
    }
}

/// A phone call (or Siri, an alarm) closes the current note as if the user
/// pressed stop: an AAC file left paused through a long call is unreadable if
/// iOS kills the app meanwhile. After the call a new note starts, unless the
/// user chose "Не начинать" on the call screen, iOS does not allow resuming, or
/// the user already acted. The recording screen has no pause (decision 14), so
/// a pause no longer decides the restart.
enum AudioInterruptionPolicy {
    enum Action: Equatable {
        case none
        /// Finish the current note; `restartAfter` is remembered for `.ended`.
        case finish(restartAfter: Bool)
        case startNewRecording
    }

    /// Seconds before each attempt to start the new note: iOS can refuse the
    /// microphone for a moment after the call lets go of it.
    static let restartRetryDelays: [TimeInterval] = [0, 1, 3]

    /// A restart iOS refused in the background is tried again when the app is
    /// opened this soon after the call. Later, a recording that starts by
    /// itself would be a surprise.
    static let foregroundRetryWindow: TimeInterval = 120

    static func retriesOnForeground(failedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(failedAt) <= foregroundRetryWindow
    }

    static func action(
        for event: AudioInterruptionEvent, isRecording: Bool, restartPending: Bool, userDeclinedRestart: Bool
    ) -> Action {
        switch event {
        case .began:
            guard isRecording else { return .none }
            return .finish(restartAfter: true)
        case .ended(let shouldResume):
            guard restartPending, !userDeclinedRestart, !isRecording, shouldResume else { return .none }
            return .startNewRecording
        }
    }
}

/// What the call screen shows: the note the call closed and whether a new note
/// will start when the call ends.
struct CallInterruption: Identifiable, Equatable {
    let id = UUID()
    let noteURL: URL
    let preview: String
    let startedAt: Date?
    let duration: TimeInterval?
    let callStartedAt = Date()
    /// The user tapped "Не начинать".
    var declinesRestart = false
    /// The call is over and no new note started.
    var callEnded = false
}
#endif
