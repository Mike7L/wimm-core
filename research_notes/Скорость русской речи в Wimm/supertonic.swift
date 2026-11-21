import Foundation
import WimmInfrastructure
import FluidAudio
import AVFoundation

@main
struct SupertonicBenchmark {
    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func main() async throws {
        if let value = CommandLine.arguments.dropFirst().first {
            let steps = Int(value)!
            let manager = Supertonic3Manager(vectorEstimator: .aneBucketed(.int4))
            try await manager.initialize()
            let style = try await Supertonic3ResourceDownloader.loadVoiceStyle(Supertonic3Voice(name: "F4")!)
            _ = try await manager.synthesize(text: "Да.", language: "ru", style: style, totalSteps: steps, speed: 1.16)
            try await measure("supertonic-f4-steps-\(steps)") { text in
                try await manager.synthesize(text: text, language: "ru", style: style, totalSteps: steps, speed: 1.16).samples
            }
            return
        }
        let speech = NeuralSpeech.shared
        let voice = NeuralSpeech.Voice("F4")
        let start = now()
        try await speech.prepare(voices: [voice])
        print("prepare_ms,\((now()-start)*1000)")
        try await measure("supertonic-f4") { text in
            try await speech.synthesize(text, voice: voice, speed: 1.16)
        }
    }
    static func measure(_ name: String, synthesize: (String) async throws -> [Float]) async throws {
        print("engine,round,text,full_ms,audio_s,peak")
        let texts = [("short","Да, я слушаю."),("long","Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг.")]
        if let dir = ProcessInfo.processInfo.environment["WIMM_BENCH_SAMPLES"] {
            for round in 1...5 {
                let t = now()
                let first = try await synthesize("Я сохранила заметку.")
                print("\(name),\(round),first-sentence,\((now()-t)*1000),\(Double(first.count)/44100),\(first.lazy.map { abs($0) }.max() ?? 0)")
            }
            let samples = try await synthesize(texts[1].1)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).wav")
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { ptr in
                buffer.floatChannelData![0].update(from: ptr.baseAddress!, count: ptr.count)
            }
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return
        }
        for round in 1...5 {
            for (key,text) in texts {
                let t = now()
                let samples = try await synthesize(text)
                let elapsed = (now()-t)*1000
                let peak = samples.lazy.map { abs($0) }.max() ?? 0
                guard peak.isFinite && peak > 0 else { throw CocoaError(.fileReadCorruptFile) }
                print("\(name),\(round),\(key),\(elapsed),\(Double(samples.count)/44100),\(peak)")
            }
        }
    }
}
