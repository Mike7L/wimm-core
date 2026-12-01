import XCTest
import AVFoundation
@testable import WimmDocumentUI
import WimmInfrastructure

@MainActor
final class CaptureMicrophoneRetryTests: XCTestCase {
    private let formatRefusal = NSError(domain: "com.apple.coreaudio.avfaudio", code: 560_226_676)

    func testFormatRefusalIsRecognizedAndExplained() {
        XCTAssertEqual(CaptureSession.fourCC(560_226_676), "!dat")
        XCTAssertNil(CaptureSession.fourCC(-50))
        XCTAssertTrue(CaptureSession.isFormatRefusal(formatRefusal))
        XCTAssertTrue(CaptureSession.isFormatRefusal(NSError(domain: "MicrophoneAudioSource", code: 2003)))
        XCTAssertFalse(CaptureSession.isFormatRefusal(NSError(domain: "MicrophoneAudioSource", code: 2001)))

        let message = CaptureSession.microphoneMessage(for: formatRefusal, device: "Test Headset")
        XCTAssertTrue(message.contains("«Test Headset»"))
        XCTAssertFalse(message.contains("560226676"))
        XCTAssertFalse(CaptureSession.microphoneMessage(for: formatRefusal, device: nil).contains("  "))
        XCTAssertTrue(CaptureSession.describe(formatRefusal).contains("'!dat'"))
    }

    /// AirPods bound in their 48 kHz music profile drop to 24 kHz once the
    /// engine runs; only such an input waits for the rate to settle.
    func testOnlyABluetoothInputAtMusicRateWaitsForItsRate() {
        XCTAssertTrue(MicrophoneAudioSource.mayChangeRateOnStart(transport: "bluetooth", sampleRate: 48_000))
        XCTAssertTrue(MicrophoneAudioSource.mayChangeRateOnStart(transport: "bluetooth", sampleRate: 44_100))
        XCTAssertFalse(MicrophoneAudioSource.mayChangeRateOnStart(transport: "bluetooth", sampleRate: 24_000))
        XCTAssertFalse(MicrophoneAudioSource.mayChangeRateOnStart(transport: "bluetooth", sampleRate: 16_000))
        XCTAssertFalse(MicrophoneAudioSource.mayChangeRateOnStart(transport: "builtIn", sampleRate: 48_000))
        XCTAssertFalse(MicrophoneAudioSource.mayChangeRateOnStart(transport: "usb", sampleRate: 48_000))
        XCTAssertFalse(MicrophoneAudioSource.mayChangeRateOnStart(transport: nil, sampleRate: 48_000))
    }

    func testStartRetriesWhileTheInputRefusesItsFormat() async {
        let attempts = AttemptCounter(failures: 2, error: formatRefusal)
        let capture = CaptureSession(sourceFactory: { RetryTestMicrophone(counter: attempts) },
                                     liveFactory: { RetryTestASR() })
        capture.allowsNoteCardAnalysis = false
        defer { capture.finishForTermination() }

        await capture.start()

        XCTAssertEqual(capture.phase, .recording)
        XCTAssertNil(capture.errorMessage)
        XCTAssertEqual(attempts.count, 3)
    }

    func testStartReportsAReadableMessageAfterTheWindow() async {
        let attempts = AttemptCounter(failures: .max, error: formatRefusal)
        let capture = CaptureSession(sourceFactory: { RetryTestMicrophone(counter: attempts) },
                                     liveFactory: { RetryTestASR() })
        capture.allowsNoteCardAnalysis = false
        capture.microphoneRetryWindow = .milliseconds(300)
        defer { capture.finishForTermination() }

        await capture.start()

        XCTAssertEqual(capture.phase, .idle)
        XCTAssertGreaterThan(attempts.count, 1)
        XCTAssertTrue(capture.errorMessage?.contains("не принял формат") == true, capture.errorMessage ?? "nil")
    }

    /// A start stuck in CoreAudio (a headset switching profile) used to block
    /// the main actor and freeze the HUD. Now it is given up, reported, and the
    /// stuck engine is stopped once it returns.
    func testStuckStartDoesNotBlockTheMainActor() async throws {
        let stuck = StuckMicrophone()
        let capture = CaptureSession(sourceFactory: { stuck },
                                     liveFactory: { RetryTestASR() })
        capture.allowsNoteCardAnalysis = false
        capture.microphoneStartTimeout = .milliseconds(200)
        capture.microphoneRetryWindow = .milliseconds(100)
        defer { capture.finishForTermination() }

        let ticks = MainTicks()
        let ticker = Task { @MainActor in
            while !Task.isCancelled { ticks.count += 1; try? await Task.sleep(for: .milliseconds(20)) }
        }
        await capture.start()
        ticker.cancel()

        XCTAssertEqual(capture.phase, .idle)
        XCTAssertTrue(capture.errorMessage?.contains("не отвечает") == true, capture.errorMessage ?? "nil")
        XCTAssertGreaterThan(ticks.count, 3, "the main actor was blocked while the microphone started")
        XCTAssertTrue(CaptureAudioInput.isEngineBusy)
        XCTAssertEqual(stuck.stops, 0)

        // A second start does not queue behind the stuck one.
        await capture.start()
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(stuck.starts, 1)

        stuck.release()
        for _ in 0..<100 where stuck.stops == 0 || CaptureAudioInput.isEngineBusy {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(stuck.stops, 1, "the abandoned start must be stopped when it returns")
        XCTAssertFalse(CaptureAudioInput.isEngineBusy)
    }

    /// A headset mic at 8/16/24 kHz used to leave a 0-byte .aac: the encoder
    /// refuses 96 kbps there. The file is written at 48 kHz instead.
    func testHeadsetSampleRatesStillWriteAudio() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for rate in [8_000.0, 16_000, 24_000, 48_000] {
            let url = dir.appendingPathComponent("\(Int(rate)).aac")
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let sink = try AudioFileSink(url: url, format: format)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            buffer.frameLength = 1024
            for chunk in 0..<Int(rate / 1024) * 2 {
                for i in 0..<1024 { buffer.floatChannelData![0][i] = sin(Float(chunk * 1024 + i) / 8) * 0.3 }
                sink.write(buffer)
            }
            sink.finish()
            let read = try AVAudioFile(forReading: url)
            XCTAssertGreaterThan(read.fileFormat.sampleRate, 44_000, "\(rate)")
            XCTAssertGreaterThan(Double(read.length) / read.fileFormat.sampleRate, 1.5, "\(rate) Hz wrote too little")
        }
        XCTAssertEqual(AudioFileSink.fileSampleRate(forInput: 24_000), 48_000)
        XCTAssertEqual(AudioFileSink.fileSampleRate(forInput: 44_100), 44_100)
    }

    func testLevelMeterCountsTimeWithoutBuffers() throws {
        let meter = LevelMeter()
        meter.resetSilence()
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertGreaterThan(meter.secondsWithoutBuffers, 0.04)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        buffer.frameLength = 256
        meter.update(buffer)
        XCTAssertLessThan(meter.secondsWithoutBuffers, 0.04)
    }

    /// A headset whose rate the engine got wrong delivers every 10 ms piece
    /// twice: two seconds of audio per second. The meter must show that, and
    /// show 1 for a live microphone.
    func testLevelMeterMeasuresDeliveryPace() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240)!
        buffer.frameLength = 240 // 10 ms

        func pace(buffersPerTick: Int) -> Double? {
            let meter = LevelMeter()
            meter.resetSilence()
            let start = ContinuousClock.now
            for tick in 0...400 { // 4 s in 10 ms steps
                for _ in 0..<buffersPerTick { meter.update(buffer, at: start + .milliseconds(10 * tick)) }
                if tick == 200 { XCTAssertNil(meter.deliveryPace, "no reading before a full window") }
            }
            return meter.deliveryPace
        }

        XCTAssertEqual(try XCTUnwrap(pace(buffersPerTick: 1)), 1, accuracy: 0.02)
        let doubled = try XCTUnwrap(pace(buffersPerTick: 2))
        XCTAssertEqual(doubled, 2, accuracy: 0.04)
        XCTAssertGreaterThan(doubled, CaptureSession.overrunPace)

        let meter = LevelMeter()
        let start = ContinuousClock.now
        for tick in 0...400 { meter.update(buffer, at: start + .milliseconds(10 * tick)) }
        XCTAssertNotNil(meter.deliveryPace)
        meter.resetSilence()
        XCTAssertNil(meter.deliveryPace, "a restarted microphone is measured from scratch")
    }
}

private final class AttemptCounter: @unchecked Sendable {
    let failures: Int
    let error: Error
    private(set) var count = 0
    init(failures: Int, error: Error) { self.failures = failures; self.error = error }
    func next() -> Bool { count += 1; return count > failures }
}

private struct RetryTestMicrophone: LiveAudioSource {
    let counter: AttemptCounter
    func requestAccess() async throws {}
    func start(bufferHandler: @escaping LiveAudioBufferHandler,
               completionHandler: @escaping LiveAudioCompletionHandler) throws -> AVAudioFormat {
        guard counter.next() else { throw counter.error }
        return AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }
    func stop() {}
}

@MainActor private final class MainTicks { var count = 0 }

private final class StuckMicrophone: LiveAudioSource, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _starts = 0, _stops = 0
    var starts: Int { lock.withLock { _starts } }
    var stops: Int { lock.withLock { _stops } }
    func release() { gate.signal() }
    func requestAccess() async throws {}
    func start(bufferHandler: @escaping LiveAudioBufferHandler,
               completionHandler: @escaping LiveAudioCompletionHandler) throws -> AVAudioFormat {
        lock.withLock { _starts += 1 }
        gate.wait()
        return AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }
    func stop() { lock.withLock { _stops += 1 } }
}

private actor RetryTestASR: CaptureLiveTranscribing {
    func prepare() async throws {}
    func append(_ samples: [Float]) {}
    func refresh() async throws -> String? { nil }
    func finish() async throws -> String { "" }
}
