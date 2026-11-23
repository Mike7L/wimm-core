import AVFoundation
import XCTest
@testable import WimmDocumentUI

final class SystemAudioMixerTests: XCTestCase {
    private func buffer(rate: Double = 48_000, channels: AVAudioChannelCount = 1, frames: Int, value: Float) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(channels) {
            for i in 0..<frames { buffer.floatChannelData![channel][i] = value }
        }
        return buffer
    }

    func testNothingIsMixedBeforeTheMicrophoneRateIsKnown() {
        let mixer = SystemAudioMixer()
        mixer.append([Float](repeating: 0.5, count: 10_000), rate: 48_000)
        XCTAssertEqual(mixer.bufferedFrames, 0)
    }

    func testSystemSoundIsAddedToEveryChannelOncePrimed() {
        let mixer = SystemAudioMixer()
        mixer.mix(into: buffer(channels: 2, frames: 480, value: 0))
        XCTAssertEqual(mixer.targetRate, 48_000)

        // Under the priming amount: held back.
        mixer.append([Float](repeating: 0.25, count: 2_400), rate: 48_000)
        let early = buffer(channels: 2, frames: 480, value: 0.1)
        mixer.mix(into: early)
        XCTAssertEqual(early.floatChannelData![0][0], 0.1, accuracy: 1e-6)

        mixer.append([Float](repeating: 0.25, count: 2_400), rate: 48_000)
        let mixed = buffer(channels: 2, frames: 480, value: 0.1)
        mixer.mix(into: mixed)
        XCTAssertEqual(mixed.floatChannelData![0][479], 0.35, accuracy: 1e-6)
        XCTAssertEqual(mixed.floatChannelData![1][0], 0.35, accuracy: 1e-6)
        XCTAssertEqual(mixer.bufferedFrames, 4_320)
    }

    func testMixIsClampedAndAShortRestLeavesTheTailUntouched() {
        let mixer = SystemAudioMixer()
        mixer.mix(into: buffer(frames: 10, value: 0))
        mixer.append([Float](repeating: 0.9, count: 4_800), rate: 48_000)
        mixer.mix(into: buffer(frames: 4_700, value: 0))
        let last = buffer(frames: 480, value: 0.5)
        mixer.mix(into: last)
        XCTAssertEqual(last.floatChannelData![0][0], 1, accuracy: 1e-6)
        XCTAssertEqual(last.floatChannelData![0][99], 1, accuracy: 1e-6)
        XCTAssertEqual(last.floatChannelData![0][100], 0.5, accuracy: 1e-6)
        XCTAssertEqual(mixer.bufferedFrames, 0)
    }

    func testOldSoundIsDroppedWhenTheMicrophoneStopsPulling() {
        let mixer = SystemAudioMixer()
        mixer.mix(into: buffer(frames: 10, value: 0))
        mixer.append([Float](repeating: 0.1, count: 100_000), rate: 48_000)
        XCTAssertEqual(mixer.bufferedFrames, 48_000)
    }

    func testAMicrophoneRateChangeDropsSoundAtTheOldRate() {
        let mixer = SystemAudioMixer()
        mixer.mix(into: buffer(frames: 10, value: 0))
        mixer.append([Float](repeating: 0.1, count: 9_600), rate: 48_000)
        let other = buffer(rate: 16_000, frames: 160, value: 0)
        mixer.mix(into: other)
        XCTAssertEqual(other.floatChannelData![0][0], 0)
        XCTAssertEqual(mixer.bufferedFrames, 0)
        mixer.append([Float](repeating: 0.1, count: 100), rate: 48_000)
        XCTAssertEqual(mixer.bufferedFrames, 0)
    }
}
