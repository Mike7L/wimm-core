import Foundation
@preconcurrency import AVFoundation
import CryptoKit
import WimmDomain
import WimmInfrastructure
import WimmSecretary

// Real-time input clock with deterministic samples. Never opens a device.
private final class Replay: LiveAudioSource, @unchecked Sendable {
    let chunks: [AVAudioPCMBuffer]
    private let lock = NSLock()
    private var done = false
    private var worst = 0.0
    var completed: Bool { lock.withLock { done } }
    var worstMS: Double { lock.withLock { worst * 1000 } }

    init(_ url: URL) throws {
        let audio = try AVAudioFile(forReading: url)
        let format = audio.processingFormat
        precondition(format.sampleRate == 48000 && format.channelCount == 1)
        chunks = try (0..<200).map { _ in
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
            try audio.read(into: b)
            precondition(b.frameLength == 960)
            return b
        }
    }

    func requestAccess() async throws {}
    func start(bufferHandler: @escaping LiveAudioBufferHandler,
               completionHandler _: @escaping LiveAudioCompletionHandler) throws -> AVAudioFormat {
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let start = ProcessInfo.processInfo.systemUptime
            var maxDelay = 0.0
            for (i, chunk) in chunks.enumerated() {
                let target = start + Double(i) * 0.02
                Thread.sleep(forTimeInterval: max(0, target - ProcessInfo.processInfo.systemUptime))
                bufferHandler(chunk)
                maxDelay = max(maxDelay, ProcessInfo.processInfo.systemUptime - target)
            }
            lock.withLock { worst = maxDelay; done = true }
        }
        return chunks[0].format
    }
    func stop() {}
}

@main
struct CaptureLoad {
    @MainActor static func main() async throws {
        guard StoragePaths.isTestProcess, CommandLine.arguments.count == 3,
              let engine = RustStudioSearch(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        else { exit(2) }
        let root = StoragePaths.baseDirectory()
        let corpus = root.appendingPathComponent("corpus")
        let speech = URL(fileURLWithPath: CommandLine.arguments[2])
        let warm = ParakeetLiveTranscriber()
        try await warm.prepare()
        _ = try await warm.finish()
        var reference: Data?
        for mode in ["warmup", "off", "cold", "shared", "shared", "off", "cold",
                     "off", "cold", "shared", "cold", "shared", "off"] {
            let input = try Replay(speech)
            let capture = CaptureSession(sourceFactory: { input }, liveFactory: { ParakeetLiveTranscriber() },
                                         speechFactory: { SpeechDetector() })
            capture.allowsNoteCardAnalysis = false
            var finalized = false
            capture.onLiveFinalized = { _, _, result in
                if case .success(let text) = result { finalized = !text.isEmpty }
            }
            if mode == "cold" { await engine.evict() }
            let load = Task.detached(priority: .userInitiated) { () throws -> Int in
                if mode == "off" || mode == "warmup" { return 0 }
                var count = 0
                while !input.completed {
                    // Open a new exchange on every pass, including the shared cache refresh.
                    let tools = VikContextTools(document: "", source: speech, isAllowed: { true },
                                                reader: engine.reader(base: corpus, excluding: speech), replies: { _ in [] })
                    let query = count % 2 == 0 ? "маяк" : "парус"
                    let hits = try await tools.read("search_notes", arguments: #"{"query":"\#(query)"}"#)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let page = try decoder.decode(VikContextTools.SearchPage.self, from: Data(hits.utf8))
                    guard page.items.count == 10, let id = page.items.first?.id else { throw CocoaError(.fileReadUnknown) }
                    let body = try await tools.read("read_note", arguments: #"{"id":"\#(id)"}"#)
                    let period = try await tools.read("search_notes", arguments: #"{"since":"2026-01-01","until":"2026-01-01"}"#)
                    let session = try await tools.sessionLog(since: .distantPast)
                    guard body.contains(query), session.contains("библиотека"),
                          try decoder.decode(VikContextTools.SearchPage.self, from: Data(period.utf8)).total == 14000
                    else { throw CocoaError(.fileReadUnknown) }
                    count += 1
                    try await Task.sleep(for: .milliseconds(50))
                }
                return count
            }
            try await Task.sleep(for: .milliseconds(15))
            let start = ProcessInfo.processInfo.systemUptime
            await capture.start()
            guard let url = capture.recordingURL, let timing = capture.lastStartTiming else { exit(3) }
            var liveMS = -1
            while !input.completed {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                if liveMS < 0 && !capture.liveText.isEmpty { liveMS = Int(elapsed * 1000) }
                if elapsed > 10 { exit(4) }
                try await Task.sleep(for: .milliseconds(5))
            }
            await capture.stop()
            let count = try await load.value
            for _ in 0..<500 {
                if finalized { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard liveMS > 0, finalized else { exit(5) }
            let bytes = try Data(contentsOf: url)
            let audio = try AVAudioFile(forReading: url)
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 240000)!
            try audio.read(into: buffer)
            guard buffer.frameLength >= 190000 else { exit(6) }
            let pcm = Data(bytes: buffer.floatChannelData![0], count: Int(buffer.frameLength) * 4)
            let digest = Data(SHA256.hash(data: pcm))
            if reference == nil { reference = digest }
            print("LOAD mode=\(mode) exchanges=\(count) file_ms=\(timing.fileMs) live_ms=\(liveMS) frames=\(buffer.frameLength) bytes=\(bytes.count) identical=\(reference == digest) worst_ms=\(String(format: "%.2f", input.worstMS))")
            fflush(nil)
            guard reference == digest, mode == "off" || mode == "warmup" || count > 0 else { exit(7) }
        }
    }
}
