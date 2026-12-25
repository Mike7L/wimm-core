import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

/// Read-only report of stored transcripts that repeat one phrase (LOOP), stand over
/// silence (SILENCE), leave out whole stretches (SHORT), or that the model itself was
/// unsure of (CONFIDENCE). The core judges; the recordings are decoded here.
///
/// There is deliberately no `--apply`: what to do with a broken transcript is a separate
/// decision (docs/Transcript_Health_Audit.md).
struct AuditTranscripts: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "audit-transcripts",
        abstract: "Report looped, silence-hallucinated and truncated transcripts (read-only)"
    )

    @Option(name: .long, help: "Only transcripts whose model or provider contains this (e.g. gemini, flash-lite)")
    var model: String?

    @Option(name: .long, help: "Loop threshold: share of repeated 6-grams")
    var loopShare: Double = 0.15

    @Option(name: .long, help: "SHORT threshold: fraction of the baseline words per speech-minute")
    var shortRatio: Double = 0.45

    @Option(name: .long, help: "SHORT only for recordings with at least this many speech minutes")
    var minSpeechMinutes: Double = 5

    @Option(name: .long, help: "Baseline words per speech-minute (default: library median)")
    var baseline: Double?

    @Flag(name: .long, help: "Skip audio decoding (LOOP only — fast)")
    var noAudio: Bool = false

    @Option(name: .long, help: "Limit number of notes scanned")
    var limit: Int?

    @Option(name: .long, help: "Write a per-note CSV report to this path")
    var csv: String?

    private struct Heard: Decodable {
        struct File: Decodable { let name: String; let file: String }
        let files: [File]
    }

    private struct Report: Decodable {
        let text: String
        let csv: String
    }

    func validate() throws {
        if let limit, limit < 0 { throw ValidationError("--limit cannot be negative") }
    }

    func run() async throws {
        // Before the recordings are decoded, which takes minutes.
        guard !PrivateMode.isEnabled else {
            throw ValidationError("Private mode: the report quotes transcripts and is refused.")
        }
        let core = try RustCoreLibrary.open()
        var which: [String: Any] = [:]
        which["model"] = model
        which["limit"] = limit
        var request: [String: Any] = [
            "which": which,
            "limits": ["loop_share": loopShare, "short_ratio": shortRatio, "min_speech_minutes": minSpeechMinutes],
        ]
        request["baseline"] = baseline
        if !noAudio {
            let heard: Heard = try core.call("transcripts_to_audit", object: which)
            var sounds: [String: Any] = [:]
            for (file, sound) in zip(heard.files, Self.sounds(of: heard.files.map(\.file))) {
                sounds[file.name] = sound as Any? ?? NSNull()
            }
            request["sounds"] = sounds
        }
        request["private"] = PrivateMode.isEnabled
        let report: Report = try core.call("transcripts_audit", object: request)
        print(report.text)
        if let csv {
            try report.csv.write(to: URL(fileURLWithPath: csv), atomically: true, encoding: .utf8)
            print("CSV → \(csv)")
        }
    }

    /// In the order of `files`; nil for one that cannot be decoded.
    private static func sounds(of files: [String]) -> [[String: Any]?] {
        let folder = FileStore.recordingsDirectory()
        let lock = NSLock()
        nonisolated(unsafe) var sounds = [[String: Any]?](repeating: nil, count: files.count)
        nonisolated(unsafe) var done = 0
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            nonisolated(unsafe) let sound = RecordedSound.measure(folder.appendingPathComponent(files[index]))
            lock.withLock {
                sounds[index] = sound
                done += 1
                if done % 100 == 0 { FileHandle.standardError.write(Data("  …\(done)/\(files.count)\n".utf8)) }
            }
        }
        return sounds
    }
}
