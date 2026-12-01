import ArgumentParser
import AVFoundation
import Foundation
import WimmDomain
import WimmInfrastructure

/// Live Parakeet text for a recorder in another process (the Rust port): mono 32-bit float PCM,
/// little-endian, on stdin; one JSON object per line on stdout. Without `--rate` the first
/// float on stdin is the sample rate, so a helper can load the model before the recorder knows
/// its microphone.
/// `{"ready":true}` once the model is loaded, `{"text":…}` whenever the live text changed,
/// `{"final":…}` after stdin closed, `{"error":…}` when Parakeet is unavailable.
/// The same `ParakeetLiveTranscriber` Studio records with; writes nothing to the library.
struct Live: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "live",
        abstract: "Live Parakeet text for audio piped to stdin (mono float32 PCM in, JSON lines out)"
    )

    @Option(name: .long, help: "Sample rate of the input, Hz (default: the first float32 on stdin)")
    var rate: Double?

    @Option(name: .long, help: "Transcription language (Auto, ru, en, …)")
    var language: String = "Auto"

    func run() async throws {
        var format: AVAudioFormat?
        if let rate {
            guard let given = Self.format(rate) else {
                throw ValidationError("--rate must be between 8000 and 192000")
            }
            format = given
        }
        let transcriber = ParakeetLiveTranscriber(modelIdentifier: ParakeetModel.ultra, language: language)
        do {
            try await transcriber.prepare()
        } catch {
            Self.emit(["error": error.localizedDescription])
            throw ExitCode.failure
        }
        Self.emit(["ready": true])

        let input = FileHandle.standardInput
        let bytesPerSample = MemoryLayout<Float>.size
        var carry = Data()
        var sinceRefresh = 0.0
        do {
            while true {
                let chunk = input.availableData
                if chunk.isEmpty { break }
                carry.append(chunk)
                if format == nil {
                    guard carry.count >= bytesPerSample else { continue }
                    let header = carry.prefix(bytesPerSample).withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
                    carry.removeFirst(bytesPerSample)
                    guard let given = Self.format(Double(header)) else {
                        Self.emit(["error": "the stream does not start with a sample rate between 8000 and 192000"])
                        throw ExitCode.failure
                    }
                    format = given
                }
                guard let format else { continue }
                let rate = format.sampleRate
                let count = carry.count / bytesPerSample
                guard count > 0 else { continue }
                let whole = count * bytesPerSample
                let samples = Self.samples16k(carry.prefix(whole), count: count, format: format)
                carry.removeFirst(whole)
                await transcriber.append(samples)
                sinceRefresh += Double(count) / rate
                guard sinceRefresh >= 1 else { continue }
                sinceRefresh = 0
                if let text = try await transcriber.refresh() {
                    Self.emit(["text": text])
                }
            }
            Self.emit(["final": try await transcriber.finish()])
        } catch let exit as ExitCode {
            throw exit
        } catch {
            Self.emit(["error": error.localizedDescription])
            throw ExitCode.failure
        }
    }

    private static func format(_ rate: Double) -> AVAudioFormat? {
        guard rate >= 8_000, rate <= 192_000 else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
    }

    private static func samples16k(_ data: Data, count: Int, format: AVAudioFormat) -> [Float] {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return [] }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            UnsafeMutableRawPointer(channel).copyMemory(from: raw.baseAddress!, byteCount: count * MemoryLayout<Float>.size)
        }
        return ParakeetLiveTranscriber.samples16k(from: buffer)
    }

    private static func emit(_ object: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
        line.append(0x0A)
        FileHandle.standardOutput.write(line)
    }
}
