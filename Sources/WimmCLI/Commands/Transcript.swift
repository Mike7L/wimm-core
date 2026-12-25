import ArgumentParser
import Foundation
import WimmInfrastructure
import WimmDomain
import WimmTranscription

struct Transcript: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Transcript tools",
        subcommands: [TranscriptRetranscribe.self, TranscriptClearNoSpeech.self, TranscriptDrainQueue.self]
    )
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Works off the retranscriptions agents asked for over MCP
/// (`request_retranscription`), one at a time, then exits. The MCP server
/// starts it detached, so a long queue outlives the agent's session; a second
/// worker started meanwhile sees the lock and leaves. One process for the
/// whole queue also means Parakeet loads (and compiles) its model once.
struct TranscriptDrainQueue: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "drain-queue",
        abstract: "Run the retranscriptions requested over MCP (started by `wimm-cli mcp`)"
    )

    func run() async throws {
        try RustCoreLibrary.openToWrite()
        let done = try await RetranscriptionWorker.drain { entry, outcome in
            let name = URL(fileURLWithPath: entry.file).lastPathComponent
            if let outcome {
                print("[\(ISO8601.now)] \(name): \(outcome.failed ? "FAILED " : "")\(outcome.summary)")
            } else {
                print("[\(ISO8601.now)] \(name) via \(entry.model)…")
            }
        }
        guard let done else {
            print("Another retranscription worker is running.")
            return
        }
        print("[\(ISO8601.now)] Queue empty after \(done) request(s).")
    }
}

/// Retranscribes one note found by id, the way `get_note` finds it. Dry-run
/// unless `--apply`; a cloud model in private mode is refused before any upload.
struct TranscriptRetranscribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retranscribe",
        abstract: "Retranscribe a note by id or file name (dry-run by default)"
    )

    @Argument(help: "Note id, an unambiguous prefix of it, or the note's file name")
    var note: String

    @Option(name: .long, help: "Hear model, e.g. parakeet:ultra or gemini-3-flash-preview (default: the Settings hear model)")
    var model: String?

    @Option(name: .long, help: "Spoken language hint")
    var lang: String = "Auto"

    @Flag(name: .long, help: "Run the transcription (default: report only)")
    var apply: Bool = false

    /// Changes nothing. `wimm` and its HUD (Rust, `transcribe.rs`) pass it with every file run
    /// and discard the output, so refusing it would leave their recordings without a transcript unnoticed.
    @Flag(name: .long, help: .hidden)
    var noAnalyze: Bool = false

    func run() async throws {
        struct Found: Decodable { let id: String, file: String, kind: String }
        let found: Found
        do { found = try RustCoreLibrary.open().ask("note_resolve", ["reference": note]) } catch let refusal as CoreRefusal {
            throw ValidationError(refusal.reason)
        }
        let noteFile = URL(fileURLWithPath: found.file)
        guard found.kind == "audio" else {
            throw ValidationError("[\(found.id)] is not audio (\(found.kind)) — nothing to transcribe.")
        }
        let selectedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? Config.transcribeModel

        print("retranscribe — \(apply ? "APPLY" : "DRY-RUN")")
        print("  note    [\(found.id)] \(noteFile.lastPathComponent)")
        print("  model   \(selectedModel)\(ParakeetModel.isParakeet(selectedModel) ? " (on-device)" : " (cloud)")")
        print("  current \(NoteRetranscription.storedWordCount(file: noteFile)) words")
        if let refusal = NoteRetranscription.privateModeRefusal(model: selectedModel) {
            print(refusal)
            throw ExitCode.failure
        }
        guard apply else {
            print("Nothing written; pass --apply to run it.")
            return
        }
        let outcome = await NoteRetranscription.run(file: noteFile, model: selectedModel, language: lang)
        print("\(outcome.failed ? "FAILED " : "")\(outcome.summary)")
        if outcome.failed { throw ExitCode.failure }
    }
}

/// Clears a transcript a fresh retranscription confirmed as made up over
/// silence. `transcript retranscribe` cannot do it: an empty result never replaces
/// earlier text (`recordRunSuccess`). Dry-run unless `--apply`.
struct TranscriptClearNoSpeech: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-no-speech",
        abstract: "Clear transcripts confirmed as made up over silence (dry-run by default)"
    )

    @Argument(help: "Audio recordings whose transcript to clear")
    var paths: [String]

    @Option(name: .long, help: "Reason stored in the sidecar")
    var reason: String = "confirmed_no_speech"

    @Flag(name: .long, help: "Write the change (default: report only)")
    var apply: Bool = false

    func run() async throws {
        let files = paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        if apply { try RustCoreLibrary.openToWrite(files) }
        print("clear-no-speech — \(apply ? "APPLY" : "DRY-RUN")")
        var cleared = 0, skipped = 0, missing = 0
        for file in files {
            guard FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path) else {
                print("  missing  \(file.lastPathComponent)")
                missing += 1
                continue
            }
            switch try HallucinatedTranscriptClearing.clear(file, reason: reason, apply: apply) {
            case .cleared(let text):
                cleared += 1
                let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(80)
                print("  clear    \(file.lastPathComponent)  (\(NoteRetranscription.wordCount(text)) words) \"\(preview)\"")
            case .skippedUserEdited:
                skipped += 1
                print("  skip     \(file.lastPathComponent)  (card text edited by hand)")
            case .skippedAlreadyEmpty:
                skipped += 1
                print("  skip     \(file.lastPathComponent)  (already empty)")
            }
        }
        print("cleared=\(cleared)\(apply ? "" : " (dry-run)") skipped=\(skipped) missing=\(missing)")
    }
}
