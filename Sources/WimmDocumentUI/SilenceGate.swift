@preconcurrency import AVFoundation
import Foundation
import WimmInfrastructure

/// Routes microphone buffers on the audio thread into the current note's file and the live
/// sample store, and tells the main actor (through `events`) when `SilenceSplitter` says the
/// note should be sent. The main actor answers with an ordinary `send()`, which swaps the file.
///
/// In owner-voice-only standby (`waitingForOwner`), nothing is written to disk or `SampleStore`:
/// buffers stay in a bounded in-memory pre-roll ring while `OwnerVoiceWindowTracker` emits
/// voiced 16 kHz windows through `ownerChecks`. Once the owner's voice matches, `activateFromPreRoll`
/// flushes the pre-roll into the newly created library note so the owner's first words are kept.
/// A commanded start uses the same path: the pre-roll is armed before the microphone opens and
/// flushed by `activateFromPreRoll` when the note's file is attached, so no sound heard between
/// engine start and file attach is lost.
final class SilenceGate: @unchecked Sendable {
    struct OwnerCheckRequest: Sendable {
        let generation: UInt64
        let samples16k: [Float]
    }

    private struct PreRollChunk {
        let buffer: AVAudioPCMBuffer
        let samples16k: [Float]
        let rms: Float
        let seconds: Double
    }

    let events: AsyncStream<UInt64>
    let ownerChecks: AsyncStream<OwnerCheckRequest>
    private let continuation: AsyncStream<UInt64>.Continuation
    private let ownerCheckContinuation: AsyncStream<OwnerCheckRequest>.Continuation
    private let lock = NSLock()
    private let store: SampleStore
    private var splitter: SilenceSplitter
    private var ownerTracker: OwnerVoiceWindowTracker
    private let preRollMaxSeconds: Double
    private var preRoll: [PreRollChunk] = []
    private var preRollDuration = 0.0
    private var waitingForOwner = false
    private var sink: AudioFileSink?
    private var speechRevision: UInt64 = 0
    private var isQuiet = true
    private var heardSpeech = false
    private var quietFor = 0.0
    private let quietRMS: Float
    private let closeAfterSeconds: Double
    private let speech: (any SpeechDetecting)?

    init(
        policy: SilenceSplitPolicy,
        store: SampleStore,
        speech: (any SpeechDetecting)? = nil,
        ownerGatePolicy: OwnerVoiceGatePolicy = OwnerVoiceGatePolicy()
    ) {
        self.store = store
        self.speech = speech
        quietRMS = policy.quietRMS
        closeAfterSeconds = policy.closeAfterSeconds
        preRollMaxSeconds = max(0.5, ownerGatePolicy.preRollSeconds)
        splitter = SilenceSplitter(policy: policy)
        ownerTracker = OwnerVoiceWindowTracker(policy: ownerGatePolicy)
        (events, continuation) = AsyncStream.makeStream()
        (ownerChecks, ownerCheckContinuation) = AsyncStream.makeStream(
            of: OwnerCheckRequest.self,
            bufferingPolicy: .bufferingNewest(1)
        )
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let seconds = buffer.format.sampleRate > 0 ? Double(buffer.frameLength) / buffer.format.sampleRate : 0
        let rms = Self.rms(buffer)
        lock.lock(); defer { lock.unlock() }
        let samples = ParakeetLiveTranscriber.samples16k(from: buffer)
        speech?.feed(samples)
        if waitingForOwner {
            isQuiet = rms < quietRMS
            if isQuiet { quietFor += seconds } else { quietFor = 0 }
            if let copy = Self.copyBuffer(buffer) {
                preRoll.append(PreRollChunk(buffer: copy, samples16k: samples, rms: rms, seconds: seconds))
                preRollDuration += seconds
                while preRollDuration > preRollMaxSeconds, preRoll.count > 1 {
                    preRollDuration -= preRoll.removeFirst().seconds
                }
            }
            let vadSpeech: Bool? = speech.flatMap { $0.isAvailable ? $0.isSpeech : nil }
            if let window = ownerTracker.feed(samples16k: samples, rms: rms, seconds: seconds, vadSpeech: vadSpeech) {
                ownerCheckContinuation.yield(OwnerCheckRequest(generation: ownerTracker.generation, samples16k: window))
            }
            return
        }
        isQuiet = rms < quietRMS
        if isQuiet { quietFor += seconds } else { speechRevision &+= 1; heardSpeech = true; quietFor = 0 }
        sink?.write(buffer)
        store.append(samples)
        if splitter.feed(rms: rms, seconds: seconds) { continuation.yield(speechRevision) }
    }

    /// New speech or a new file revokes a queued silence event.
    func isCurrentSilence(_ revision: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !waitingForOwner && isQuiet && speechRevision == revision
    }

    var isWaitingForOwner: Bool {
        lock.lock(); defer { lock.unlock() }
        return waitingForOwner
    }

    func isWaitingForOwner(generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return waitingForOwner && ownerTracker.generation == generation
    }

    /// Quiet seconds elapsed since the last sound while in owner-standby mode.
    var quietSecondsWhileWaiting: Double {
        lock.lock(); defer { lock.unlock() }
        return waitingForOwner && isQuiet ? quietFor : 0
    }

    /// How long the current note has been quiet since its last speech; nil before
    /// any speech. A reading for hosts that need a shorter pause than the split.
    func quietAfterSpeech() -> (seconds: Double, revision: UInt64)? {
        lock.lock(); defer { lock.unlock() }
        return !waitingForOwner && heardSpeech && isQuiet ? (quietFor, speechRevision) : nil
    }

    /// The quiet that will send the current note: seconds already spent and the
    /// seconds that send it. Nil while nothing is pending or splitting is off.
    func pendingSend() -> (quiet: Double, total: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard !waitingForOwner, closeAfterSeconds > 0, heardSpeech, isQuiet else { return nil }
        return (min(quietFor, closeAfterSeconds), closeAfterSeconds)
    }

    /// First turn of a recording in owner-voice-only mode: stays in memory until the owner speaks.
    func startWaitingForOwner() {
        lock.lock(); defer { lock.unlock() }
        waitingForOwner = true
        sink = nil
        preRoll.removeAll(); preRollDuration = 0
        heardSpeech = false; quietFor = 0; isQuiet = true
        speechRevision &+= 1
        splitter.restart()
        ownerTracker.reset()
    }

    /// Owner's voice matched (or mode was turned off / explicit anchor started): opens `newSink`
    /// and flushes the buffered pre-roll into both the file and live `SampleStore`.
    /// `countsAsSpeech: false` (a commanded start) keeps the flushed sound out of the silence
    /// split: the gap before the file is attached mostly holds the start cue, and a note with
    /// nothing but the cue must never be sent.
    @discardableResult
    func activateFromPreRoll(with newSink: AudioFileSink, countsAsSpeech: Bool = true) -> Double {
        lock.lock(); defer { lock.unlock() }
        let flushedDuration = preRollDuration
        var trailingQuiet = 0.0
        for chunk in preRoll.reversed() {
            if chunk.rms < quietRMS { trailingQuiet += chunk.seconds }
            else { break }
        }
        let hadSound = countsAsSpeech && preRoll.contains { $0.rms >= quietRMS }
        let lastQuiet = countsAsSpeech ? (preRoll.last.map { $0.rms < quietRMS } ?? true) : true
        sink = newSink
        waitingForOwner = false
        speechRevision &+= 1
        for chunk in preRoll {
            newSink.write(chunk.buffer)
            store.append(chunk.samples16k)
        }
        preRoll.removeAll(); preRollDuration = 0
        heardSpeech = hadSound
        quietFor = hadSound ? trailingQuiet : 0
        isQuiet = lastQuiet
        splitter.restart()
        if hadSound {
            splitter.seedAfterSpeech(trailingQuiet: trailingQuiet)
        }
        ownerTracker.reset()
        return flushedDuration
    }

    /// A send in owner-voice-only mode: returns the previous file and puts the gate back in standby.
    func enterWaitingForOwner() -> AudioFileSink? {
        lock.lock(); defer { lock.unlock() }
        let old = sink
        sink = nil
        waitingForOwner = true
        preRoll.removeAll(); preRollDuration = 0
        heardSpeech = false; quietFor = 0; isQuiet = true
        speechRevision &+= 1
        splitter.restart()
        ownerTracker.reset()
        return old
    }

    /// A send (manual or by silence): swap files, count silence from scratch. Returns the previous file.
    func swap(to newSink: AudioFileSink) -> AudioFileSink? {
        lock.lock(); defer { lock.unlock() }
        let old = sink
        sink = newSink
        waitingForOwner = false
        preRoll.removeAll(); preRollDuration = 0
        heardSpeech = false; quietFor = 0; isQuiet = true
        speechRevision &+= 1
        splitter.restart()
        ownerTracker.reset()
        return old
    }

    /// No more silence or owner-check events. The open file stays writable until `finish()`.
    func endEvents() {
        continuation.finish()
        ownerCheckContinuation.finish()
    }

    /// Recording ended; returns the open file.
    func finish() -> AudioFileSink? {
        lock.lock(); defer { lock.unlock() }
        let old = sink
        sink = nil
        waitingForOwner = false
        preRoll.removeAll(); preRollDuration = 0
        continuation.finish()
        ownerCheckContinuation.finish()
        return old
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = buffer.frameLength
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }
        for index in 0..<srcList.count {
            let bytes = Int(srcList[index].mDataByteSize)
            if bytes > 0, let src = srcList[index].mData, let dst = dstList[index].mData {
                memcpy(dst, src, bytes)
                dstList[index].mDataByteSize = srcList[index].mDataByteSize
            }
        }
        return copy
    }

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        return (sum / Float(buffer.frameLength)).squareRoot()
    }
}
