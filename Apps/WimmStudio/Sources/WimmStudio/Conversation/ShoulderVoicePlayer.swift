@preconcurrency import AVFoundation
import Foundation
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

extension ShoulderSpeaker {
    static let angelVoiceKey = "WimmStudio.shouldersAngelVoice"
    static let demonVoiceKey = "WimmStudio.shouldersDemonVoice"
    static let speedMultiplierKey = "WimmStudio.shouldersSpeedMultiplier"
    static let autoRecordAfterTurnKey = "WimmStudio.shouldersAutoRecordAfterTurn"

    var defaultVoiceChoice: TTSVoiceChoice {
        .tera(defaultTeraVoice)
    }

    var defaultTeraVoice: TeraSpeech.Voice {
        self == .angel ? .ruF2 : .ruM5
    }

    /// Unified TTS choice stored in UserDefaults (`WimmStudio.shouldersAngelVoice` /
    /// `WimmStudio.shouldersDemonVoice`): TeraTTSv2 or a system voice.
    var voiceChoice: TTSVoiceChoice {
        let key = self == .angel ? Self.angelVoiceKey : Self.demonVoiceKey
        return TTSVoiceChoice.parse(UserDefaults.standard.string(forKey: key), default: defaultVoiceChoice)
    }

    var selectedVoiceID: String {
        voiceChoice.rawID
    }

    /// The TeraTTSv2 voice this speaker reads with when a neural voice is used.
    var teraVoice: TeraSpeech.Voice {
        if case .tera(let voice) = voiceChoice { return voice }
        return defaultTeraVoice
    }

    /// +10% quicker than before (was 1.05 / 1.10 -> 1.16 / 1.21), scaled by optional multiplier.
    var neuralSpeed: Float {
        let base: Float = self == .angel ? 1.16 : 1.21
        let rawMult = UserDefaults.standard.object(forKey: Self.speedMultiplierKey) as? Double ?? 1.0
        let mult = Float(max(0.75, min(1.6, rawMult)))
        return base * mult
    }
}

/// Reads angel-and-demon lines in the on-device TeraTTSv2 voices. Lines are
/// synthesized one after another as they arrive, so the next one is ready while
/// the current one plays.
@MainActor
final class ShoulderVoicePlayer {
    /// A line started playing (its index in the dialogue).
    var onLineStarted: ((Int) -> Void)?
    /// The playing line and how much of its speech has been heard, 0...1; about
    /// twenty times a second while a line plays. Quiet at the line's ends is left out.
    var onLineProgress: ((Int, Double) -> Void)?
    /// Everything queued has been played.
    var onIdle: (() -> Void)?
    /// The queue could not synthesize or play a line. Hosts may show the text.
    var onFailure: (() -> Void)?
    /// TeraTTSv2 is loaded and warmed; until then the system voice reads.
    private(set) var isReady = false

    /// The engine with its player. Building it asks the system for its audio components, and a
    /// launch waited up to a second for them (2026-12-26): `prepare` builds it off the main
    /// thread, and a line that comes before that builds it itself.
    private final class Output: @unchecked Sendable {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let format = AVAudioFormat(standardFormatWithSampleRate: TeraSpeech.sampleRate, channels: 1)!

        init() {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
    }

    private var output: Output?
    private var preparing: Task<Void, Never>?
    /// Bumped by `stop()`; work from an older generation is dropped.
    private var generation = 0
    /// The last line's synthesis, which the next one waits for to keep the order.
    private var chain: Task<Void, Never>?
    private var synthesizing = 0
    /// When the model last produced audio here; see `warmUp()`.
    private var lastSynthesis = Date.distantPast
    /// Quiet time after which the next line is expected to be slow.
    private static let coldAfter: TimeInterval = 120
    /// Lines on the player's timeline, in order, with the frame each one starts at.
    /// The playing line is read from the player's clock, not from buffer callbacks:
    /// `.dataPlayedBack` arrived late or never, and the window kept showing the
    /// angel while the demon was already talking (2026-11-03).
    /// `speech` is where the line's voice starts and ends, for `onLineProgress`.
    private var timeline: [(index: Int, start: AVAudioFramePosition, speech: Range<AVAudioFramePosition>)] = []
    /// Where the last scheduled line ends, in player frames.
    private var cursor: AVAudioFramePosition = 0
    private var announced: Int?
    private var ticker: Timer?
    /// Breath between two lines.
    private static let pause = 0.12

    /// Loads TeraTTSv2 in the background (downloads once if needed, never in private mode).
    func prepare() {
        guard !isReady, preparing == nil, TeraSpeech.canPrepare else { return }
        preparing = Task { [weak self] in
            do {
                try await TeraSpeech.shared.prepare()
                if self?.output == nil {
                    let built = await Task.detached { Output() }.value
                    if let self, self.output == nil { self.output = built }
                }
                self?.isReady = true
                self?.lastSynthesis = Date()
            } catch {
                log("[ShoulderVoice] TeraSpeech unavailable, system voice stays: \(error.localizedDescription)")
                self?.preparing = nil
            }
        }
    }

    /// Runs a throwaway phrase when the model has been quiet for a while: after a long
    /// silence the system may have unloaded it (measured 2026-11-10). Call it when a reply
    /// is on its way, not on a timer.
    func warmUp() {
        guard isReady, synthesizing == 0, Date().timeIntervalSince(lastSynthesis) > Self.coldAfter else { return }
        lastSynthesis = Date()
        let serial = generation
        let previous = chain
        // In the chain, so a line that arrives meanwhile waits instead of competing.
        chain = Task { [weak self] in
            await previous?.value
            let started = Date()
            _ = try? await TeraSpeech.shared.synthesize("Проверка голоса.", speed: TeraSpeech.defaultSpeed)
            log(String(format: "[ShoulderVoice] TeraSpeech warm-up after quiet: %.2fs", Date().timeIntervalSince(started)))
            guard let self, self.generation == serial else { return }
            self.lastSynthesis = Date()
        }
    }

    func enqueue(_ text: String, speaker: ShoulderSpeaker, index: Int,
                 voice: TeraSpeech.Voice? = nil, speed: Float? = nil) {
        let resolvedVoice = voice ?? speaker.teraVoice
        let resolvedSpeed = speed ?? speaker.neuralSpeed
        enqueueSamples(index: index, label: "TeraSpeech(\(resolvedVoice.rawValue))") {
            try await TeraSpeech.shared.synthesize(text, voice: resolvedVoice, speed: resolvedSpeed)
        }
    }

    private func enqueueSamples(index: Int, label: String,
                                synthesize: @escaping @Sendable () async throws -> [Float]) {
        let serial = generation
        let previous = chain
        synthesizing += 1
        chain = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == serial, !Task.isCancelled else { return }
            let started = Date()
            var samples: [Float] = []
            do {
                samples = try await synthesize()
            } catch {
                log("[ShoulderVoice] \(label) line \(index) not synthesized: \(error.localizedDescription)")
            }
            guard self.generation == serial, !Task.isCancelled else { return }
            self.synthesizing -= 1
            self.lastSynthesis = Date()
            log(String(format: "[ShoulderVoice] %@ line %d: %.2fs for %.1fs of audio", label, index,
                       Date().timeIntervalSince(started), Double(samples.count) / TeraSpeech.sampleRate))
            if samples.isEmpty { self.onFailure?(); self.finishIfIdle() }
            else { self.play(samples, index: index) }
        }
    }

    func stop() {
        generation += 1
        chain?.cancel()
        chain = nil
        synthesizing = 0
        resetTimeline()
        output?.player.stop()
        output?.engine.stop()
    }

    private func play(_ samples: [Float], index: Int) {
        let output = output ?? Output()
        self.output = output
        let (engine, player, format) = (output.engine, output.player, output.format)
        let frames = samples.count + Int(TeraSpeech.sampleRate * Self.pause)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else {
            onFailure?()
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        channel.initialize(repeating: 0, count: frames)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                log("[ShoulderVoice] audio engine did not start: \(error.localizedDescription)")
                onFailure?()
                finishIfIdle()
                return
            }
        }
        // The player keeps running between turns; a new line starts now or after the last one.
        // A small margin keeps the start from landing in the already-rendered past.
        let now = player.isPlaying ? (renderedFrame(heard: false) ?? cursor) + AVAudioFramePosition(format.sampleRate * 0.05) : 0
        if !player.isPlaying { resetTimeline() }
        let start = max(cursor, now)
        let voiced = VikSpokenWords.voicedRange(of: samples)
        timeline.append((index, start, start + AVAudioFramePosition(voiced.lowerBound)
                            ..< start + AVAudioFramePosition(voiced.upperBound)))
        cursor = start + AVAudioFramePosition(frames)
        player.scheduleBuffer(buffer, at: AVAudioTime(sampleTime: start, atRate: format.sampleRate))
        if !player.isPlaying { player.play() }
        startTicker()
        tick()
    }

    /// The player's rendered position; `heard` subtracts the output latency to get what is audible now.
    private func renderedFrame(heard: Bool = true) -> AVAudioFramePosition? {
        guard let output, let node = output.player.lastRenderTime, node.isSampleTimeValid,
              let time = output.player.playerTime(forNodeTime: node) else { return nil }
        guard heard else { return time.sampleTime }
        let latency = AVAudioFramePosition((output.engine.outputNode.presentationLatency * output.format.sampleRate).rounded())
        return time.sampleTime - latency
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        guard !timeline.isEmpty else { return }
        let frame = renderedFrame() ?? 0
        if frame >= cursor {
            // Everything scheduled has been heard.
            timeline = []
            announced = nil
            finishIfIdle()
            return
        }
        guard let current = timeline.last(where: { $0.start <= frame }) ?? timeline.first else { return }
        if current.index != announced {
            announced = current.index
            onLineStarted?(current.index)
        }
        // `announced` is cleared when a callback above stopped the player.
        guard let onLineProgress, announced == current.index else { return }
        let span = max(1, current.speech.upperBound - current.speech.lowerBound)
        onLineProgress(current.index, min(1, max(0, Double(frame - current.speech.lowerBound) / Double(span))))
    }

    private func resetTimeline() {
        ticker?.invalidate()
        ticker = nil
        timeline = []
        cursor = 0
        announced = nil
    }

    private func finishIfIdle() {
        guard timeline.isEmpty, synthesizing == 0 else { return }
        ticker?.invalidate()
        ticker = nil
        onIdle?()
    }
}
