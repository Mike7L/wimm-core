#if os(iOS)
import AVFoundation
import Speech
import WimmDomain
import WimmInfrastructure

/// Microphone and Алёна's voice in one voice-processing engine, as on the tablet
/// Алёна: the phone cancels her own voice, so the user can cut in by speaking.
/// Speech is synthesized into buffers and played through the engine; the
/// system synthesizer's own output would bypass echo cancellation.
@MainActor
final class AlenaVoiceIO {
    /// Receives microphone buffers on the audio thread.
    final class MicSink: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        private var muted = false

        func set(_ request: SFSpeechAudioBufferRecognitionRequest?) { lock.withLock { self.request = request } }
        func setMuted(_ value: Bool) { lock.withLock { muted = value } }
        func append(_ buffer: AVAudioPCMBuffer) {
            let target = lock.withLock { muted ? nil : request }
            target?.append(buffer)
        }
    }

    let sink = MicSink()
    /// False when the phone refused voice processing: then the microphone is
    /// muted while she speaks and only «Стоп» interrupts her.
    private(set) var echoCancelling = false
    private(set) var running = false
    var isSpeaking: Bool { speech != nil }
    /// Called when the engine stops on its own (a route change it could not survive).
    var onFailure: (() -> Void)?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let synthesizer = AVSpeechSynthesizer()
    private let playFormat = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
    private var converter: AVAudioConverter?
    private var priorCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var observer: NSObjectProtocol?

    /// The reply now being played: its text, where each word starts in the
    /// played audio, and how much of it has been played.
    private struct Speech {
        let id: UUID
        let text: String
        var marks: [(frame: AVAudioFramePosition, end: Int)] = []
        var scheduled: AVAudioFramePosition = 0
        var played: AVAudioFramePosition = 0
        var synthesized = false
        let done: () -> Void
    }
    private var speech: Speech?

    func start() throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        priorCategory = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            let input = engine.inputNode
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
                echoCancelling = true
            } catch {
                echoCancelling = false
                log("[IOSAlena] voice_processing_unavailable \(error.localizedDescription)")
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [sink] buffer, _ in sink.append(buffer) }
            engine.prepare()
            try engine.start()
            player.play()
            running = true
        } catch {
            stop()
            throw error
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recover() }
        }
        log("[IOSAlena] audio_started echo_cancelling=\(echoCancelling)")
    }

    func stop() {
        stopSpeaking()
        sink.set(nil)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        if engine.attachedNodes.contains(player) { engine.detach(player) }
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        running = false
        guard let (category, mode, options) = priorCategory else { return }
        priorCategory = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(category, mode: mode, options: options)
    }

    /// A route change (headphones, Bluetooth) stops the engine; start it again or give up.
    private func recover() {
        guard running, !engine.isRunning else { return }
        do {
            try engine.start()
            player.play()
            log("[IOSAlena] audio_restarted")
        } catch {
            log("[IOSAlena] audio_failed \(error.localizedDescription)")
            onFailure?()
        }
    }

    /// Speaks `text`; `done` runs once the last word has been played, never after a stop.
    func speak(_ text: String, done: @escaping () -> Void) {
        stopSpeaking()
        let id = UUID()
        speech = Speech(id: id, text: text, done: done)
        if !echoCancelling { sink.setMuted(true) }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice
        synthesizer.write(utterance) { [weak self] buffer in
            let pcm = buffer as? AVAudioPCMBuffer
            Task { @MainActor in self?.synthesized(pcm, id: id) }
        } toMarkerCallback: { [weak self] markers in
            let ends = markers.filter { $0.mark == .word }.map { $0.textRange.location + $0.textRange.length }
            Task { @MainActor in self?.marked(ends, id: id) }
        }
    }

    /// Stops at once. Returns what the listener had heard of the reply; nil when she was silent or that is unknown.
    @discardableResult
    func stopSpeaking() -> String? {
        guard let current = speech else { return nil }
        speech = nil
        synthesizer.stopSpeaking(at: .immediate)
        player.stop()
        if running { player.play() }
        sink.setMuted(false)
        let heard = current.marks.last(where: { $0.frame <= current.played })?.end ?? 0
        return try? AlenaWords(core: RustCore.shared, surface: .phone).heard(of: current.text, utf16Offset: heard)
    }

    private func marked(_ ends: [Int], id: UUID) {
        guard let frame = speech?.scheduled, speech?.id == id else { return }
        speech?.marks += ends.map { (frame: frame, end: $0) }
    }

    private func synthesized(_ buffer: AVAudioPCMBuffer?, id: UUID) {
        guard speech?.id == id else { return }
        guard let buffer, buffer.frameLength > 0, let converted = convert(buffer) else {
            speech?.synthesized = true
            finishIfPlayed()
            return
        }
        speech?.scheduled += AVAudioFramePosition(converted.frameLength)
        let frames = AVAudioFramePosition(converted.frameLength)
        player.scheduleBuffer(converted, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.played(frames, id: id) }
        }
    }

    private func played(_ frames: AVAudioFramePosition, id: UUID) {
        guard speech?.id == id else { return }
        speech?.played += frames
        finishIfPlayed()
    }

    private func finishIfPlayed() {
        guard let current = speech, current.synthesized, current.played >= current.scheduled else { return }
        speech = nil
        sink.setMuted(false)
        current.done()
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == playFormat { return buffer }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: playFormat)
        }
        guard let converter else { return nil }
        let ratio = playFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && output.frameLength > 0 ? output : nil
    }

    /// The best Russian voice installed: premium, then enhanced, then the default.
    static var voice: AVSpeechSynthesisVoice? {
        let russian = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "ru-RU" }
        return russian.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "ru-RU")
    }
}
#endif
