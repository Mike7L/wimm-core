@preconcurrency import AVFoundation
import Foundation

/// Adds the sound the Mac is playing to the microphone buffers of a capture,
/// so the note's one audio file, its live text and the silence split all get
/// the mix. The system side pushes mono samples at `targetRate`; the
/// microphone side pulls exactly as many frames as each of its buffers holds.
final class SystemAudioMixer: @unchecked Sendable {
    /// Held back before mixing starts, so uneven delivery from the system side
    /// does not leave holes in the middle of a sound.
    static let primeSeconds = 0.1
    /// More than this waiting means the microphone stopped pulling: the oldest
    /// sound is dropped instead of being mixed in late.
    static let maxBufferedSeconds = 1.0

    private let lock = NSLock()
    private var pending: [Float] = []
    private var rate: Double = 0
    private var primed = false

    /// The microphone's sample rate, learned from its buffers; 0 before the first one.
    var targetRate: Double { lock.withLock { rate } }

    var bufferedFrames: Int { lock.withLock { pending.count } }

    /// Samples at another rate than the current microphone's are dropped: the
    /// caller converts to `targetRate` and may race a microphone switch.
    func append(_ samples: [Float], rate sourceRate: Double) {
        lock.lock(); defer { lock.unlock() }
        guard rate > 0, sourceRate == rate, !samples.isEmpty else { return }
        pending.append(contentsOf: samples)
        let limit = Int(rate * Self.maxBufferedSeconds)
        if pending.count > limit { pending.removeFirst(pending.count - limit) }
        if pending.count >= Int(rate * Self.primeSeconds) { primed = true }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pending.removeAll(keepingCapacity: true)
        primed = false
    }

    /// Adds the waiting system sound to every channel of `buffer`, in place.
    /// A buffer that is not 32-bit float is left as it is.
    func mix(into buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        let frames = Int(buffer.frameLength)
        lock.lock(); defer { lock.unlock() }
        if rate != format.sampleRate {
            rate = format.sampleRate
            pending.removeAll(keepingCapacity: true)
            primed = false
        }
        guard primed, frames > 0, format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData else { return }
        let count = min(frames, pending.count)
        guard count > 0 else { return }
        let channelCount = Int(format.channelCount)
        let stride = format.isInterleaved ? channelCount : 1
        pending.withUnsafeBufferPointer { system in
            for channel in 0..<channelCount {
                let data = format.isInterleaved ? channels[0] + channel : channels[channel]
                for i in 0..<count {
                    data[i * stride] = max(-1, min(1, data[i * stride] + system[i]))
                }
            }
        }
        pending.removeFirst(count)
        if pending.isEmpty { primed = false }
    }
}
