@preconcurrency import AVFoundation
import Foundation
import WimmInfrastructure

/// One opened input of a capture. CoreAudio can block a call for minutes while
/// a Bluetooth headset switches profile (a restart stuck in
/// `AVAudioEngine.inputNode` on the main actor froze the HUD), so the engine is
/// started and stopped on one serial background queue, never on the main
/// actor, and a start that does not answer in time is given up.
final class CaptureAudioInput: @unchecked Sendable {
    enum Failure: LocalizedError {
        /// The start did not return in time; it keeps running on the queue and
        /// is stopped as soon as it returns.
        case timedOut(Duration)
        /// An earlier start is still queued or stuck in CoreAudio.
        case engineBusy

        var errorDescription: String? {
            switch self {
            case .timedOut(let timeout): return "The microphone did not answer within \(timeout)."
            case .engineBusy: return "The microphone is still busy with an earlier start."
            }
        }
    }

    /// Serial, so a stop always runs after the start it follows.
    private static let queue = DispatchQueue(label: "wimm.capture.audio-engine", qos: .userInitiated)
    private static let pending = PendingWork()

    /// A start is queued or running: a new one would only wait behind it.
    /// Stops are not counted: they are short, and a stuck one makes the next
    /// start time out, which then counts.
    static var isEngineBusy: Bool { pending.isBusy }

    let source: any LiveAudioSource
    private let lock = NSLock()
    private var isOpen = true
    /// `open` queued a start, so `close` owes the engine a stop.
    private var startQueued = false

    init(_ source: any LiveAudioSource) {
        self.source = source
    }

    var microphone: MicrophoneAudioSource? { source as? MicrophoneAudioSource }

    private var accepting: Bool { lock.withLock { isOpen } }

    /// Starts the source on the engine queue. Buffers reach `bufferHandler`
    /// only until `close()`.
    func open(timeout: Duration, bufferHandler: @escaping LiveAudioBufferHandler) async throws -> AVAudioFormat {
        guard Self.pending.tryBegin() else { throw Failure.engineBusy }
        lock.withLock { startQueued = true }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = Reply(continuation)
            Self.queue.async { [self] in
                defer { Self.pending.end() }
                guard accepting else {
                    reply.resume(with: .failure(CancellationError()))
                    return
                }
                reply.resume(with: Result {
                    try source.start(bufferHandler: { [weak self] buffer in
                        guard self?.accepting == true else { return }
                        bufferHandler(buffer)
                    }, completionHandler: { _ in })
                })
            }
            Task {
                try? await Task.sleep(for: timeout)
                reply.resume(with: .failure(Failure.timedOut(timeout)))
            }
        }
    }

    /// Stops the feed at once (no buffer reaches the note after this) and the
    /// engine behind any start still running on the queue. Never blocks.
    func close() {
        let owesStop = lock.withLock {
            defer { isOpen = false }
            return isOpen && startQueued
        }
        guard owesStop else { return }
        let source = self.source
        Self.queue.async { source.stop() }
    }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<AVAudioFormat, Error>?

        init(_ continuation: CheckedContinuation<AVAudioFormat, Error>) {
            self.continuation = continuation
        }

        func resume(with result: Result<AVAudioFormat, Error>) {
            let continuation = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(with: result)
        }
    }

    private final class PendingWork: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var isBusy: Bool { lock.withLock { count > 0 } }

        func tryBegin() -> Bool {
            lock.withLock {
                guard count == 0 else { return false }
                count += 1
                return true
            }
        }

        func end() { lock.withLock { count -= 1 } }
    }
}
