import Foundation
import WimmDomain

#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

public typealias LiveAudioBufferHandler = @Sendable (AVAudioPCMBuffer) -> Void
public typealias LiveAudioCompletionHandler = @Sendable (Error?) -> Void

public protocol LiveAudioSource: Sendable {
    func requestAccess() async throws
    func start(
        bufferHandler: @escaping LiveAudioBufferHandler,
        completionHandler: @escaping LiveAudioCompletionHandler
    ) throws -> AVAudioFormat
    func stop()
}

public final class MicrophoneAudioSource: @unchecked Sendable {
    private let audioEngine: AVAudioEngine
    public let preferredDeviceUID: String?
    public var isRunning: Bool { audioEngine.isRunning }
    /// The device the engine was bound to by the last successful `start` (nil
    /// before). Read once there: `audioEngine.inputNode` queries CoreAudio on
    /// every access and can block for minutes while a headset switches profile.
    public var inputDevice: RecordingInputDevice? {
        inputOption.map { RecordingInputDevice(name: $0.name, transport: $0.transport) }
    }
    public var inputOption: AudioInputOption? { boundLock.withLock { boundOption } }
    private let boundLock = NSLock()
    private var boundOption: AudioInputOption?

    private let permissionRequester: @Sendable () async -> Bool

    public init(
        audioEngine: AVAudioEngine = AVAudioEngine(),
        preferredDeviceUID: String? = nil,
        permissionRequester: @escaping @Sendable () async -> Bool = {
            await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        }
    ) {
        self.audioEngine = audioEngine
        self.preferredDeviceUID = preferredDeviceUID
        self.permissionRequester = permissionRequester
    }
}

extension MicrophoneAudioSource: LiveAudioSource {
    public func requestAccess() async throws {
        guard await permissionRequester() else {
            throw NSError(
                domain: "MicrophoneAudioSource",
                code: 2001,
                userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied"]
            )
        }
    }

    public func start(
        bufferHandler: @escaping LiveAudioBufferHandler,
        completionHandler _: @escaping LiveAudioCompletionHandler
    ) throws -> AVAudioFormat {
        let inputNode = audioEngine.inputNode
        #if os(macOS)
        if let preferredDeviceUID {
            if let targetID = RecordingInputDeviceInspector.deviceID(forUID: preferredDeviceUID) {
                try Self.bindInputDevice(targetID, on: inputNode)
            } else {
                log("[Capture] preferred input \(preferredDeviceUID) unavailable; using system default")
            }
        }
        #endif
        // The device's own format. The node's `outputFormat` is cached from the
        // device the engine first saw: with a headset as the system input it
        // keeps the other device's rate (24 kHz against 48 kHz) for as long as
        // the engine lives, and a tap in that format is refused.
        var format = inputNode.inputFormat(forBus: 0)

        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MicrophoneAudioSource", code: 2003,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone input format unavailable"])
        }
        var option = RecordingInputDeviceInspector.currentOption(inputNode: inputNode)
        #if os(macOS)
        // AirPods bound while in their 48 kHz music profile switch to the
        // 24 kHz headset profile only once the engine runs, and the node keeps
        // the old rate: the tap then gets silence or every 10 ms twice
        // (25.11, reproduced 27.11). Run once with a discarding tap, wait for
        // the switch, then tap the settled rate.
        if Self.mayChangeRateOnStart(transport: option?.transport, sampleRate: format.sampleRate) {
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in }
            audioEngine.prepare()
            try audioEngine.start()
            let started = Date()
            while Date().timeIntervalSince(started) < Self.rateSettleTimeout,
                  inputNode.inputFormat(forBus: 0).sampleRate == format.sampleRate {
                Thread.sleep(forTimeInterval: 0.05)
            }
            audioEngine.stop()
            let settled = inputNode.inputFormat(forBus: 0)
            log(String(format: "[Capture] %@ settled from %.0f Hz to %.0f Hz after %.2fs",
                       option?.name ?? "input", format.sampleRate, settled.sampleRate,
                       Date().timeIntervalSince(started)))
            if settled.sampleRate > 0, settled.channelCount > 0 { format = settled }
        }
        #endif
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            bufferHandler(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
        option = RecordingInputDeviceInspector.currentOption(inputNode: inputNode) ?? option
        #if os(macOS)
        // All three must agree; a tap faster than the device repeats every piece of sound.
        // The macOS mic mode is per app; Voice Isolation gates pauses to digital
        // zero and tears words (Studio notes from 20.11 on).
        log(String(format: "[Capture] microphone started: %@ tap=%.0f Hz node=%.0f Hz device=%@ ch=%d mode=%@",
                   option?.name ?? "unknown input", format.sampleRate,
                   inputNode.outputFormat(forBus: 0).sampleRate,
                   Self.deviceSampleRate(of: inputNode).map { String(format: "%.0f Hz", $0) } ?? "unknown",
                   Int(format.channelCount), Self.microphoneModeName(AVCaptureDevice.activeMicrophoneMode)))
        #endif
        boundLock.withLock { boundOption = option }
        return format
    }

    public func stop() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    /// How long a start waits for a Bluetooth headset to leave its music rate
    /// (AirPods switched within 0.25 s on 27.11). A later switch is caught by
    /// the capture's tempo check, so this stays short: speech before the
    /// microphone runs is lost.
    static let rateSettleTimeout: TimeInterval = 0.6

    /// Pure: a Bluetooth input above the headset-profile rates (8/16/24 kHz)
    /// is still in its music profile and drops its rate once capture runs.
    public static func mayChangeRateOnStart(transport: String?, sampleRate: Double) -> Bool {
        transport == "bluetooth" && sampleRate > 24_000
    }

    #if os(macOS)
    static func microphoneModeName(_ mode: AVCaptureDevice.MicrophoneMode) -> String {
        switch mode {
        case .standard: "standard"
        case .voiceIsolation: "voiceIsolation"
        case .wideSpectrum: "wideSpectrum"
        @unknown default: "unknown"
        }
    }

    /// The rate the bound device itself runs at now, asked from CoreAudio and not from the engine.
    private static func deviceSampleRate(of inputNode: AVAudioInputNode) -> Double? {
        guard let unit = inputNode.audioUnit else { return nil }
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                   kAudioUnitScope_Global, 0, &device, &size) == noErr,
              device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &rateSize, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    private static func bindInputDevice(_ deviceID: AudioDeviceID, on inputNode: AVAudioInputNode) throws {
        guard let unit = inputNode.audioUnit else {
            throw NSError(domain: "MicrophoneAudioSource", code: 2004,
                          userInfo: [NSLocalizedDescriptionKey: "Audio unit unavailable for device selection"])
        }
        var current = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        if AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                kAudioUnitScope_Global, 0, &current, &size) == noErr,
           current == deviceID {
            return
        }
        var mutableID = deviceID
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &mutableID,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Failed to bind input audio device (\(status))"])
        }
    }
    #endif
}

public final class FixtureAudioSource: @unchecked Sendable {
    private let fileURL: URL
    private let chunkFrameCount: AVAudioFrameCount
    private let interChunkDelayNanoseconds: UInt64
    private let queue = DispatchQueue(label: "wimm.fixture-audio-source")
    private var producerTask: Task<Void, Never>?

    public init(
        fileURL: URL,
        chunkFrameCount: AVAudioFrameCount = 1024,
        interChunkDelayNanoseconds: UInt64 = 40_000_000
    ) {
        self.fileURL = fileURL
        self.chunkFrameCount = chunkFrameCount
        self.interChunkDelayNanoseconds = interChunkDelayNanoseconds
    }
}

extension FixtureAudioSource: LiveAudioSource {
    public func requestAccess() async throws {}

    public func start(
        bufferHandler: @escaping LiveAudioBufferHandler,
        completionHandler: @escaping LiveAudioCompletionHandler
    ) throws -> AVAudioFormat {
        let audioFile = try AVAudioFile(forReading: fileURL)
        let format = audioFile.processingFormat

        producerTask?.cancel()
        producerTask = Task {
            do {
                while !Task.isCancelled {
                    if audioFile.framePosition >= audioFile.length {
                        completionHandler(nil)
                        return
                    }
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrameCount) else {
                        throw NSError(
                            domain: "FixtureAudioSource",
                            code: 2002,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to allocate audio buffer"]
                        )
                    }
                    try audioFile.read(into: buffer, frameCount: chunkFrameCount)
                    if buffer.frameLength == 0 {
                        completionHandler(nil)
                        return
                    }
                    bufferHandler(buffer)
                    if interChunkDelayNanoseconds > 0 {
                        try await Task.sleep(nanoseconds: interChunkDelayNanoseconds)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                completionHandler(error)
            }
        }

        return format
    }

    public func stop() {
        producerTask?.cancel()
        producerTask = nil
    }
}

#else

public protocol LiveAudioSource: Sendable {
    func requestAccess() async throws
    func start(
        bufferHandler: @escaping @Sendable (Data) -> Void,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) throws
    func stop()
}

#endif
