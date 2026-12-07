import XCTest
@preconcurrency import AVFoundation
@testable import WimmDocumentUI
import WimmInfrastructure

/// A commanded start flushes what the engine heard before the file existed into the note,
/// but that sound (mostly the start cue) must not count as speech for the silence split.
final class SilenceGatePreRollTests: XCTestCase {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    private func buffer(loud: Bool, seconds: Double = 0.05) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { data[i] = loud ? sin(Float(i) / 8) * 0.3 : 0 }
        return buffer
    }

    private func gateWithLoudPreRoll() -> SilenceGate {
        let gate = SilenceGate(policy: SilenceSplitPolicy(), store: SampleStore())
        gate.startWaitingForOwner()
        for _ in 0..<10 { gate.process(buffer(loud: true)) }
        return gate
    }

    private func sink() throws -> AudioFileSink {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preroll-\(UUID().uuidString).m4a")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try AudioFileSink(url: url, format: format)
    }

    func testACommandedStartDoesNotCountTheFlushedCueAsSpeech() throws {
        let gate = gateWithLoudPreRoll()
        let flushed = gate.activateFromPreRoll(with: try sink(), countsAsSpeech: false)
        XCTAssertEqual(flushed, 0.5, accuracy: 0.01, "the early sound is still written into the note")
        for _ in 0..<20 { gate.process(buffer(loud: false)) }
        XCTAssertNil(gate.quietAfterSpeech(), "quiet after the cue alone must not arm a send")
        XCTAssertNil(gate.pendingSend())
        gate.process(buffer(loud: true))
        gate.process(buffer(loud: false))
        XCTAssertNotNil(gate.quietAfterSpeech(), "speech after the file is attached still counts")
        _ = gate.finish()
    }

    func testAnOwnerOrWakeFlushStillCountsAsSpeech() throws {
        let gate = gateWithLoudPreRoll()
        gate.activateFromPreRoll(with: try sink())
        gate.process(buffer(loud: false))
        XCTAssertNotNil(gate.quietAfterSpeech())
        _ = gate.finish()
    }
}
