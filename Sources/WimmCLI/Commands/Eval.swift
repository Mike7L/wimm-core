import ArgumentParser
import CryptoKit
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// `wimm-cli eval` — the model-free eval of the read tools (`ToolEval`). `tools` runs
/// the cases (and, with `--replay-vik`, every read Alyona saved) on Alyona's reader and on
/// the read tools of `wimm mcp` against the live library and document, grades them, and keeps the
/// outputs under `AgentState/ToolEval/runs/<stamp>/`. `compare` lists what changed
/// between two runs: run before and right after a change to the tools. No model is
/// called; cases and results hold personal text and stay in the library. `WIMM_CORE_LIBRARY` and
/// `WIMM_MCP_RUST` name other builds of the two (`RustPart`).
struct Eval: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "eval",
        abstract: "Model-free eval of the read tools (Alyona and MCP)",
        subcommands: [Tools.self, Compare.self, SearchLeaks.self]
    )

    static var directory: URL { StoragePaths.baseDirectory().appendingPathComponent("AgentState/ToolEval", isDirectory: true) }

    static func write(_ text: String) {
        FileHandle.standardOutput.write(Data((text.hasSuffix("\n") ? text : text + "\n").utf8))
    }

    struct Tools: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "tools",
            abstract: "Run tool-eval cases on both surfaces and save the outputs"
        )

        @Option(name: .long, help: "Cases (JSON lines). Default: AgentState/ToolEval/cases.jsonl in the library")
        var cases: String?

        @Flag(name: .long, help: "Also replay every read saved in Conversation/vik (no expectations: errors and limits only)")
        var replayVik = false

        @Flag(name: .long, help: "Only the replayed reads, no cases file")
        var replayOnly = false

        @Option(name: .long, help: "Only this surface: vik or mcp")
        var surface: ToolEval.Surface?

        @Option(name: .customLong("case"), help: "Only these case IDs (repeatable)")
        var only: [String] = []

        @Option(name: .long, help: "Run folder (must not exist). Default: AgentState/ToolEval/runs/<stamp>")
        var output: String?

        @Option(name: .long, help: "Personal document (default: WIMM_DOCUMENT, else Studio's)")
        var document: String?

        @Flag(name: .long, help: "Print every outcome, not only the ones that need a look")
        var verbose = false

        func run() async throws {
            guard !PrivateMode.isEnabled else {
                throw ValidationError("Private mode: the tool eval reads note text and is refused.")
            }
            let started = Date()
            var list: [ToolEval.Case] = []
            let casesURL = cases.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? Eval.directory.appendingPathComponent("cases.jsonl")
            if !replayOnly {
                guard FileManager.default.fileExists(atPath: casesURL.path) else {
                    throw ValidationError("No cases at \(casesURL.path); give --cases or use --replay-only.")
                }
                list = try ToolEval.cases(jsonLines: String(contentsOf: casesURL, encoding: .utf8))
            }
            if replayVik || replayOnly { list += Self.replayCases() }
            if !only.isEmpty { list = list.filter { only.contains($0.id) } }
            guard !list.isEmpty else { throw ValidationError("No case to run.") }
            if let bad = list.first(where: { $0.date == nil }) {
                throw ValidationError("case \(bad.id): as_of is not a date: \(bad.asOf)")
            }
            let folder = try Self.runFolder(output, stamp: started)
            let surfaces = surface.map { [$0] } ?? ToolEval.Surface.allCases
            let core = try RustCoreLibrary.open()
            let libraryPath = try RustPart.path(of: "libwimm_core.dylib", setting: RustCoreLibrary.environmentKey)
            let program = surfaces.contains(.mcp) ? try RustPart.path(of: "wimm", setting: MCPRustServer.environmentKey) : nil
            // Now, not after the run: a build meanwhile would replace the files.
            let libraryHash = try Self.hash(ofFile: libraryPath), programHash = try program.map(Self.hash(ofFile:))

            let documentURL = document.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? MCP.personalDocument()
            let documentData = documentURL.flatMap { try? Data(contentsOf: $0) }
            let queue = documentURL.map {
                $0.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("secretary/review_queue.md")
            }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            // Both surfaces read one frozen copy, so an edit during the run cannot split them.
            let frozen = try documentData.map { data -> URL in
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ToolEval-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let copy = dir.appendingPathComponent(documentURL?.lastPathComponent ?? "document.md")
                try data.write(to: copy)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
                return copy
            }
            defer { if let frozen { try? FileManager.default.removeItem(at: frozen.deletingLastPathComponent()) } }
            let runner = ToolEvalRunner(core: core, mcp: program.map { URL(fileURLWithPath: $0) }, document: frozen, reviewQueue: queue)
            let notes = try runner.noteCount()

            var outcomes: [ToolEval.Outcome] = []
            // One surface at a time: a failed read of Alyona's says nothing about MCP.
            for testCase in list {
                for surface in surfaces {
                    do { outcomes += try runner.run(testCase, surfaces: [surface]) }
                    catch let error as ToolEvalRunner.RunError { throw ValidationError(error.localizedDescription) }
                    catch {
                        outcomes.append(ToolEval.Outcome(caseId: testCase.id, surface: surface, status: .error, calls: [],
                                                         missingNoteIds: [], missingText: [], problems: [error.localizedDescription],
                                                         knownGap: testCase.knownGap))
                    }
                }
            }

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = ToolEval.encoder()
            let lines = try outcomes.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("results.jsonl"), atomically: true, encoding: .utf8)
            let run = RunInfo(startedAt: ToolEval.iso(started), cases: replayOnly ? nil : casesURL.path, caseCount: list.count,
                              document: documentURL?.path,
                              documentSHA256: documentData.map(Self.hash), notes: notes, surfaces: surfaces,
                              rustLibrary: libraryPath, rustLibrarySHA256: libraryHash,
                              mcpProgram: program, mcpProgramSHA256: programHash)
            try encoder.encode(run).write(to: folder.appendingPathComponent("run.json"))
            Eval.write(Self.summary(outcomes, verbose: verbose))
            Eval.write("saved: \(folder.path)")
        }

        struct RunInfo: Codable {
            let startedAt: String
            let cases: String?
            let caseCount: Int
            let document: String?
            let documentSHA256: String?
            let notes: Int
            let surfaces: [ToolEval.Surface]
            let rustLibrary, rustLibrarySHA256: String
            let mcpProgram, mcpProgramSHA256: String?
        }

        static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

        static func hash(ofFile path: String) throws -> String { try hash(Data(contentsOf: URL(fileURLWithPath: path))) }

        static func replayCases() -> [ToolEval.Case] {
            let folder = StoragePaths.baseDirectory().appendingPathComponent("Conversation/vik", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
                (try? String(contentsOf: url, encoding: .utf8)).flatMap { ToolEval.replayCase(fileName: url.lastPathComponent, text: $0) }
            }
        }

        /// The run's folder, checked before anything runs and created only when results exist.
        static func runFolder(_ path: String?, stamp date: Date) throws -> URL {
            let folder: URL
            if let path { folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
            else {
                let stamp = DateFormatter(); stamp.locale = Locale(identifier: "en_US_POSIX"); stamp.dateFormat = "yyyyMMdd-HHmmss"
                folder = Eval.directory.appendingPathComponent("runs/\(stamp.string(from: date))", isDirectory: true)
            }
            guard !FileManager.default.fileExists(atPath: folder.path) else { throw ValidationError("\(folder.path) exists") }
            return folder
        }

        static func summary(_ outcomes: [ToolEval.Outcome], verbose: Bool) -> String {
            var lines: [String] = []
            for surface in ToolEval.Surface.allCases {
                let mine = outcomes.filter { $0.surface == surface && $0.status != .skipped }
                guard !mine.isEmpty else { continue }
                let counts = ToolEval.Status.allCases.compactMap { status -> String? in
                    let n = mine.filter { $0.status == status }.count
                    return n > 0 ? "\(status.rawValue) \(n)" : nil
                }
                let calls = mine.flatMap(\.calls)
                let ms = calls.map(\.milliseconds).sorted()
                let median = ms.isEmpty ? 0 : ms[ms.count / 2]
                lines.append("\(surface.rawValue): \(counts.joined(separator: ", ")) — \(calls.count) calls, median \(median) ms")
            }
            let worth: Set<ToolEval.Status> = [.fail, .error, .gapClosed]
            for outcome in outcomes where verbose ? outcome.status != .skipped : worth.contains(outcome.status) {
                var line = "  \(outcome.status.rawValue) \(outcome.caseId) [\(outcome.surface.rawValue)]"
                if !outcome.missingNoteIds.isEmpty { line += " missing ids: \(outcome.missingNoteIds.joined(separator: ", "))" }
                if !outcome.missingText.isEmpty { line += " missing text: \(outcome.missingText.map { "«\($0)»" }.joined(separator: ", "))" }
                if !outcome.problems.isEmpty { line += " — \(outcome.problems.joined(separator: "; "))" }
                lines.append(line)
            }
            return lines.joined(separator: "\n")
        }
    }

    struct Compare: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "compare",
            abstract: "What changed between two tool-eval runs (status and outputs)"
        )

        @Argument(help: "Earlier run folder (or its name under AgentState/ToolEval/runs)")
        var before: String

        @Argument(help: "Later run folder")
        var after: String

        func run() async throws {
            let a = try Self.outcomes(before), b = try Self.outcomes(after)
            let changes = ToolEval.compare(a, b)
            let statusChanges = changes.filter { $0.before != $0.after }
            Eval.write("\(changes.count) case/surface pairs changed; \(statusChanges.count) changed status")
            for change in changes {
                let status = change.before == change.after ? (change.after?.rawValue ?? "—")
                    : "\(change.before?.rawValue ?? "—") → \(change.after?.rawValue ?? "—")"
                let calls = change.changedCalls.isEmpty ? "" : " outputs differ in calls \(change.changedCalls.map { String($0 + 1) }.joined(separator: ","))"
                Eval.write("  \(change.caseId) [\(change.surface.rawValue)] \(status)\(calls)")
            }
        }

        static func outcomes(_ name: String) throws -> [ToolEval.Outcome] {
            var folder = URL(fileURLWithPath: (name as NSString).expandingTildeInPath)
            if !FileManager.default.fileExists(atPath: folder.path) {
                folder = Eval.directory.appendingPathComponent("runs/\(name)")
            }
            let text = try String(contentsOf: folder.appendingPathComponent("results.jsonl"), encoding: .utf8)
            let decoder = ToolEval.decoder()
            return try text.split(separator: "\n").map { try decoder.decode(ToolEval.Outcome.self, from: Data($0.utf8)) }
        }
    }

    /// `wimm-cli eval search-leaks` — Alyona's saved web queries checked for words she had
    /// read in the same exchange. Read-only; prints queries and words.
    struct SearchLeaks: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "search-leaks",
            abstract: "Check Alyona's saved web queries for words read from notes or the document"
        )

        @Option(name: .long, help: "Only exchanges of the last N days")
        var days: Int?

        @Flag(name: .long, help: "Also print queries without a suspect word")
        var all = false

        @Flag(name: .long, help: "Exit with status 1 when a strong suspect is found")
        var strict = false

        func run() throws {
            guard !PrivateMode.isEnabled else {
                throw ValidationError("Private mode: the search audit reads note text and is refused.")
            }
            if let days, days <= 0 { throw ValidationError("--days must be positive") }
            struct Leaks: RustCoreRequest {
                struct Answer: Decodable { let text: String; let strong: Int }
                let op = "alena_leaks"
                let `private` = PrivateMode.isEnabled
                let since: Int64?
                let all: Bool
            }
            let since = days.map { Int64((Date().timeIntervalSince1970 - Double($0) * 86_400) * 1000) }
            let leaks: Leaks.Answer = try RustCoreLibrary.open().call(Leaks(since: since, all: all))
            Eval.write(leaks.text)
            if strict, leaks.strong > 0 { throw ExitCode(1) }
        }
    }
}

extension ToolEval.Surface: ExpressibleByArgument {}
