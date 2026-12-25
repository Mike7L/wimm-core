import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary

/// The model-free tool eval: case files, grading, replay of saved reads, run comparison
/// and one run over both surfaces on an invented library and document.
final class ToolEvalTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        folder = StoragePaths.baseDirectory().appendingPathComponent("tool-eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        unsetenv("WIMM_PRIVATE_MODE")
    }

    func testCasesReadSnakeCaseSkipCommentsAndRefuseDuplicates() throws {
        let line = #"{"id":"a","as_of":"2026-11-16T14:06:46+01:00","current_note":null,"calls":{"vik":[{"tool":"notes_today","args":{"offset":2}}],"mcp":[]},"expect":{"note_ids":["B5FE"],"text":[]},"known_gap":null}"#
        let cases = try ToolEval.cases(jsonLines: "// header\n\n" + line + "\n")
        XCTAssertEqual(cases.count, 1)
        XCTAssertEqual(cases[0].calls.vik, [ToolEval.Call(tool: "notes_today", args: .object(["offset": .int(2)]))])
        XCTAssertEqual(cases[0].calls.vik[0].args.text, #"{"offset":2}"#, "Integers stay integers for the tools")
        XCTAssertEqual(cases[0].expect.noteIds, ["B5FE"])
        XCTAssertNotNil(cases[0].date)
        XCTAssertThrowsError(try ToolEval.cases(jsonLines: line + "\n" + line))
        XCTAssertThrowsError(try ToolEval.cases(jsonLines: "{\"id\":"))
    }

    func testGradeNamesEveryStatus() {
        func result(_ output: String, error: Bool = false, bytes: Int? = nil) -> ToolEval.CallResult {
            .init(tool: "t", args: "{}", isError: error, bytes: bytes ?? output.utf8.count, output: output, milliseconds: 1)
        }
        let expecting = ToolEval.Case(id: "c", asOf: "2026-11-16", calls: .init(vik: [.init(tool: "t")]),
                                      expect: .init(noteIds: ["ab12cd34"], text: ["Киль"]))
        XCTAssertEqual(ToolEval.grade(expecting, surface: .vik, results: [result("[AB12CD34-0000] живёт в Киле? нет: Киль")]).status, .pass,
                       "IDs match case-insensitively, text literally")
        let missed = ToolEval.grade(expecting, surface: .vik, results: [result("AB12CD34 живёт в Киле")])
        XCTAssertEqual(missed.status, .fail); XCTAssertEqual(missed.missingText, ["Киль"])
        var gap = expecting; gap.knownGap = "lexical search"
        XCTAssertEqual(ToolEval.grade(gap, surface: .vik, results: [result("nothing")]).status, .gapOpen)
        XCTAssertEqual(ToolEval.grade(gap, surface: .vik, results: [result("ab12cd34 Киль")]).status, .gapClosed)
        XCTAssertEqual(ToolEval.grade(expecting, surface: .vik, results: [result("ab12cd34 Киль", error: true)]).status, .error,
                       "An erroring call fails a case even when the text happens to match")
        let replay = ToolEval.Case(id: "r", asOf: "2026-11-16", calls: .init(vik: [.init(tool: "t")]))
        XCTAssertEqual(ToolEval.grade(replay, surface: .vik, results: [result("{}")]).status, .ok)
        XCTAssertEqual(ToolEval.grade(replay, surface: .vik, results: [result("not_found: x", error: true)]).status, .error)
        XCTAssertEqual(ToolEval.grade(replay, surface: .vik, results: [result("{}", bytes: 64_001)]).status, .error,
                       "Over the surface's result limit")
        XCTAssertEqual(ToolEval.grade(replay, surface: .mcp, results: []).status, .skipped)
        XCTAssertEqual(ToolEval.grade(gap, surface: .vik, results: [result("ab12cd34 Киль", error: true)]).status, .error,
                       "A broken tool on a known gap is an error, not a closed gap")
    }

    /// Text that only repeats the arguments, or sits behind JSON escapes, grades as it reads.
    func testGradeIgnoresEchoedArgumentsAndReadsEscapedJSON() {
        func call(_ tool: String, _ output: String) -> ToolEval.CallResult {
            .init(tool: tool, args: "{}", isError: false, bytes: output.utf8.count, output: output, milliseconds: 1)
        }
        let rosa = ToolEval.Case(id: "r", asOf: "2026-11-21", calls: .init(mcp: [.init(tool: "search_notes")]),
                                 expect: .init(text: ["Роза"]))
        XCTAssertEqual(ToolEval.grade(rosa, surface: .mcp, results: [call("search_notes", "No notes match \"Тётя Роза\".")]).status, .fail)
        XCTAssertEqual(ToolEval.grade(rosa, surface: .mcp, results: [call("search_notes", "1 note(s) match \"Роза\":\n\n[ab] Роза здесь")]).status, .pass)
        let echoed = #"{"blocks":[],"reports":[{"query":"Роза","status":"not_found","omittedForBudget":[],"unmatchedTerms":["Роза"]}]}"#
        XCTAssertEqual(ToolEval.grade(rosa, surface: .vik, results: [call("document_find", echoed)]).status, .fail)
        let slash = ToolEval.Case(id: "s", asOf: "2026-11-21", calls: .init(vik: [.init(tool: "document_find")]),
                                  expect: .init(text: ["Az. 123/45"]))
        XCTAssertEqual(ToolEval.grade(slash, surface: .vik, results: [call("document_find", #"{"blocks":[{"id":"b1","text":"Az. 123\/45"}]}"#)]).status, .pass)
    }

    func testReplayKeepsRereadableReadsAndStartsAtTheQuestionNote() throws {
        let saved = """
            # Алёна
            2026-11-21T21:12:00Z
            Источник: Recordings/Wimm_2026-11-21_22-10-53_7F72B1DE.aac

            **Запрос:** где живёт тётя?

            **Алёна:** В Киле.

            ## Текущая заметка

            Алёна, где живёт тётя?

            ## Прочитанный контекст

            ### notes_today {}

            {"items":[],"total":0}

            ### document_section {"id":"b5"}

            {}

            ### search_notes {"query":"Киль","since":"2026-11-01"}

            {"items":[]}

            ### recent_exchanges

            вчера он: «…»

            ### open_code_draft {"task":"x"}

            открыт

            """
        let replay = try XCTUnwrap(ToolEval.replayCase(fileName: "7F72B1DE-AAAA-BBBB-CCCC-DDDDDDDDDDDD.md", text: saved))
        let typed = saved.replacingOccurrences(of: "Recordings/Wimm_2026-11-21_22-10-53_7F72B1DE.aac", with: "текст")
        XCTAssertEqual(ToolEval.replayCase(fileName: "T.md", text: typed)?.date, ToolEval.date("2026-11-21T22:12:00+01:00"),
                       "A typed question ends at its saved reply")
        XCTAssertNil(ToolEval.replayCase(fileName: "T.md", text: typed)?.currentNote)
        XCTAssertEqual(replay.calls.vik.map(\.tool), ["notes_today", "search_notes"],
                       "Block IDs of another document version, code-attached memory and actions are not replayed")
        XCTAssertEqual(replay.calls.vik[1].args, .object(["query": .string("Киль"), "since": .string("2026-11-01")]))
        XCTAssertEqual(replay.currentNote, "Recordings/Wimm_2026-11-21_22-10-53_7F72B1DE.aac")
        XCTAssertEqual(replay.date, FileStore.recordingDateFromFileName(URL(fileURLWithPath: "Wimm_2026-11-21_22-10-53_7F72B1DE.aac")))
        XCTAssertTrue(replay.expect.isEmpty)
        XCTAssertNil(ToolEval.replayCase(fileName: "x.md", text: "# Другое\n"))
    }

    func testCompareReportsStatusAndOutputChanges() {
        func outcome(_ id: String, _ status: ToolEval.Status, _ output: String) -> ToolEval.Outcome {
            .init(caseId: id, surface: .vik, status: status,
                  calls: [.init(tool: "t", args: "{}", isError: false, bytes: output.utf8.count, output: output, milliseconds: 3)],
                  missingNoteIds: [], missingText: [], problems: [], knownGap: nil)
        }
        let before = [outcome("same", .pass, "a"), outcome("output", .pass, "a"), outcome("status", .pass, "a"), outcome("gone", .ok, "a")]
        let after = [outcome("same", .pass, "a"), outcome("output", .pass, "b"), outcome("status", .fail, "a"), outcome("new", .ok, "a")]
        let changes = ToolEval.compare(before, after)
        XCTAssertEqual(changes.map(\.caseId), ["gone", "new", "output", "status"])
        XCTAssertEqual(changes.first { $0.caseId == "output" }?.changedCalls, [0])
        XCTAssertEqual(changes.first { $0.caseId == "status" }?.after, .fail)
        XCTAssertNil(changes.first { $0.caseId == "new" }?.before)
        XCTAssertEqual(changes.first { $0.caseId == "new" }?.changedCalls, [], "Nothing to compare a new case's calls with")
    }

    private static let asked = "2026-11-21T22:10:53+01:00"

    /// The start of the note's id, as a case names it.
    private func note(_ name: String, _ text: String, in recordings: URL) throws -> String {
        let file = recordings.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file.stableUUID.uuidString.prefix(8).lowercased()
    }

    /// The assistant's reader in the real core: evidence is found, nothing after the question, and a miss is an answer.
    func testRunnerReadsAlyonasSurfaceThroughTheCore() throws {
        let recordings = try openTestLibrary()
        let aunt = try note("Wimm_2026-10-12_22-10-53_AB12CD34.txt", "Тётя Роза переехала в Киль весной.", in: recordings)
        let later = try note("Wimm_2026-11-23_22-10-53_FFFF0000.txt", "Киль ещё раз, но позже вопроса.", in: recordings)
        let document = folder.appendingPathComponent("me.md")
        try Data("# Документ\n\n## Семья\n\nТётя Роза живёт в Киле с весны.\n".utf8).write(to: document)
        let runner = ToolEvalRunner(core: try XCTUnwrap(RustCore.current), mcp: nil, document: document, reviewQueue: nil)
        XCTAssertEqual(try runner.noteCount(), 2)
        let testCase = ToolEval.Case(
            id: "aunt", asOf: Self.asked,
            calls: .init(vik: [.init(tool: "search_notes", args: .object(["query": .string("Нигдебыл")])),
                               .init(tool: "search_notes", args: .object(["query": .string("Киль")])),
                               .init(tool: "document_find", args: .object(["queries": .array([.string("Роза")])]))]),
            expect: .init(noteIds: [aunt], text: ["живёт в Киле"]))
        let outcome = try runner.run(testCase, surfaces: [.vik])[0]
        XCTAssertEqual(outcome.status, .pass, "\(outcome.problems) \(outcome.missingNoteIds) \(outcome.missingText)")
        XCTAssertTrue(outcome.calls[0].output.hasPrefix("not_found:"), "A miss among the reads is an answer, not an error")
        XCTAssertFalse(outcome.calls.map(\.output).joined().lowercased().contains(later), "nothing after the question")
    }

    /// The program is spoken to line by line and offered read tools only; one that ends is an error, no empty answer.
    func testRunnerSpeaksToTheProgramAndOffersItNoWrites() throws {
        func program(_ name: String, _ reply: String) throws -> URL {
            let file = folder.appendingPathComponent(name)
            try Data("""
                #!/bin/sh
                while read -r line; do case "$line" in
                *initialize*) echo '{"jsonrpc":"2.0","id":0,"result":{}}';;
                *) \(reply);;
                esac; done
                """.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file
        }
        let core = try XCTUnwrap(RustCore(StubCore.functions, base: folder))
        let testCase = ToolEval.Case(id: "p", asOf: Self.asked, calls: .init(mcp: [.init(tool: "search_notes"), .init(tool: "get_note")]))
        let echo = #"printf '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"%s|%s|%s"}]}}\n' "$*" "$WIMM_MCP_TOOLS" "$WIMM_MCP_PAGE_LIMIT""#
        setenv("WIMM_MCP_PAGE_LIMIT", "5", 1)
        defer { unsetenv("WIMM_MCP_PAGE_LIMIT") }
        let outcome = try ToolEvalRunner(core: core, mcp: program("echo", echo), document: nil, reviewQueue: nil, library: folder)
            .run(testCase, surfaces: [.mcp])[0]
        XCTAssertEqual(outcome.status, .ok, "\(outcome.problems)")
        XCTAssertEqual(outcome.calls.count, 2)
        let parts = outcome.calls[0].output.components(separatedBy: "|")
        XCTAssertEqual(parts, ["--library \(folder.path) mcp", ToolEvalRunner.mcpReadTools.sorted().joined(separator: ","), ""])
        XCTAssertTrue(ToolEvalRunner.mcpReadTools.isDisjoint(with: ["create_note", "mark_notes", "set_pass_boundary", "request_retranscription"]))
        XCTAssertThrowsError(try ToolEvalRunner(core: core, mcp: program("ends", "exit 0"), document: nil, reviewQueue: nil, library: folder)
            .run(testCase, surfaces: [.mcp]))
    }

    /// The real program, with `WIMM_MCP_RUST` as the caller sets it.
    func testRunnerReadsTheAgentsSurfaceThroughABuiltProgram() throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_MCP_RUST"], !path.isEmpty else {
            throw XCTSkip("Set WIMM_MCP_RUST to a built wimm.")
        }
        let recordings = try openTestLibrary()
        let aunt = try note("Wimm_2026-10-12_22-10-53_AB12CD34.txt", "Тётя Роза переехала в Киль весной.", in: recordings)
        let document = folder.appendingPathComponent("me.md")
        try Data("# Документ\n\n## Семья\n\nТётя Роза живёт в Киле с весны.\n".utf8).write(to: document)
        let runner = ToolEvalRunner(core: try XCTUnwrap(RustCore.current), mcp: URL(fileURLWithPath: path), document: document, reviewQueue: nil)
        let read = ToolEval.Case(
            id: "aunt", asOf: Self.asked,
            calls: .init(mcp: [.init(tool: "search_notes", args: .object(["query": .string("Киль")])),
                               .init(tool: "document_find", args: .object(["queries": .array([.string("Роза")])]))]),
            expect: .init(noteIds: [aunt], text: ["живёт в Киле"]))
        let outcome = try runner.run(read, surfaces: [.mcp])[0]
        XCTAssertEqual(outcome.status, .pass, "\(outcome.problems) \(outcome.missingNoteIds) \(outcome.missingText)")

        let before = try FileManager.default.contentsOfDirectory(atPath: recordings.path).sorted()
        let write = ToolEval.Case(id: "w", asOf: Self.asked, calls: .init(mcp: [.init(
            tool: "create_note", args: .object(["title": .string("eval write probe"), "markdown": .string("x")]))]))
        XCTAssertEqual(try runner.run(write, surfaces: [.mcp])[0].status, .error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: recordings.path).sorted(), before, "No note was written")
    }

    func testRunnerRefusesPrivateModeAndABadDate() throws {
        let runner = ToolEvalRunner(core: try XCTUnwrap(RustCore(StubCore.functions, base: folder)), mcp: nil, document: nil, reviewQueue: nil)
        let read = ToolEval.Case(id: "r", asOf: "когда-то", calls: .init(vik: [.init(tool: "notes_today")]))
        XCTAssertThrowsError(try runner.run(read)) { XCTAssertTrue($0 is ToolEvalRunner.RunError, "\($0)") }
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        XCTAssertThrowsError(try runner.run(read)) {
            XCTAssertEqual($0.localizedDescription, ToolEvalRunner.RunError.privateMode.localizedDescription)
        }
    }
}
