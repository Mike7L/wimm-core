#if os(macOS)
@preconcurrency import AVFoundation
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import WimmDomain

/// The sound the Mac is playing (a call, a video), taken with ScreenCaptureKit
/// under the screen-recording permission Studio already uses for screenshots,
/// and handed to a `SystemAudioMixer` at the microphone's sample rate.
/// Studio's own sounds (HUD cues, spoken replies) are left out.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Failure: LocalizedError {
        case noDisplay

        var errorDescription: String? { "No display to take the system sound from." }
    }

    private static let sampleRate = 48_000

    private let mixer: SystemAudioMixer
    private let queue = DispatchQueue(label: "wimm.capture.system-audio", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock<SCStream?>(initialState: nil)
    /// Used only on `queue`.
    private var converter: AVAudioConverter?

    init(mixer: SystemAudioMixer) {
        self.mixer = mixer
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw Failure.noDisplay }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = Self.sampleRate
        configuration.channelCount = 1
        // The stream cannot run without video: keep it as small and rare as allowed.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        // Frames are thrown away; without an output the system logs each one as dropped.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        state.withLock { $0 = stream }
    }

    func stop() {
        guard let stream = state.withLock({ stream -> SCStream? in
            defer { stream = nil }
            return stream
        }) else { return }
        mixer.reset()
        Task { try? await stream.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let description = sampleBuffer.formatDescription else { return }
        let targetRate = mixer.targetRate
        guard targetRate > 0 else { return }
        let sourceFormat = AVAudioFormat(cmAudioFormatDescription: description)
        try? sampleBuffer.withAudioBufferList { list, _ in
            guard let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, bufferListNoCopy: list.unsafePointer),
                  let samples = mono(source, at: targetRate) else { return }
            mixer.append(samples, rate: targetRate)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("[Capture] system audio stopped: \(error.localizedDescription)")
        state.withLock { if $0 === stream { $0 = nil } }
        mixer.reset()
    }

    private func mono(_ source: AVAudioPCMBuffer, at rate: Double) -> [Float]? {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: 1, interleaved: false) else { return nil }
        if source.format == target, let data = source.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: Int(source.frameLength)))
        }
        if converter?.inputFormat != source.format || converter?.outputFormat != target {
            converter = AVAudioConverter(from: source.format, to: target)
        }
        guard let converter else { return nil }
        let capacity = ceil(Double(source.frameLength) * rate / source.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else { return nil }
        let supplied = OSAllocatedUnfairLock(initialState: false)
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            let alreadySupplied = supplied.withLock { supplied in
                defer { supplied = true }
                return supplied
            }
            inputStatus.pointee = alreadySupplied ? .noDataNow : .haveData
            return alreadySupplied ? nil : source
        }
        guard status != .error, output.frameLength > 0, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}
#endif
