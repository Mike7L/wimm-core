import Foundation

/// "Вход молчит" from a metering stream: a recording whose input delivers exact
/// digital silence (AirPods that connected but send nothing, a dead route) for
/// `limitSeconds`. Real room quiet is never this low, so quiet speech pauses
/// never count. The first non-silent reading clears it.
public struct SilentInputTracker: Sendable, Equatable {
    /// Meter readings at or below this are digital silence (AVAudioRecorder floors at −160 dB).
    public static let silentPowerDb: Float = -120
    public let limitSeconds: Double
    public private(set) var silentSeconds: Double = 0

    public init(limitSeconds: Double = 3) {
        self.limitSeconds = limitSeconds
    }

    public var isSilent: Bool { silentSeconds >= limitSeconds }

    /// One meter reading covering `seconds` of input.
    public mutating func feed(powerDb: Float, seconds: Double) {
        if powerDb <= Self.silentPowerDb || !powerDb.isFinite {
            silentSeconds += max(0, seconds)
        } else {
            silentSeconds = 0
        }
    }

    public mutating func reset() { silentSeconds = 0 }
}
