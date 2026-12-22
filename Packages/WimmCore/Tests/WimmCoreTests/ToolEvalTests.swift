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
        let saved = VikReplyLog.text(
            date: try XCTUnwrap(ToolEval.date("2026-11-21T22:12:00+01:00")),
            source: "Recordings/Wimm_2026-11-21_22-10-53_7F72B1DE.aac", request: "где живёт тётя?", answer: "В Киле.",
            note: "Алёна, где живёт тётя?",
            context: """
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
            """)
        let replay = try XCTUnwrap(ToolEval.replayCase(fileName: "7F72B1DE-AAAA-BBBB-CCCC-DDDDDDDDDDDD.md", text: saved))
        let typed = saved.replacingOccurrences(of: "Recordings/Wimm_2026-11-21_22-10-53_7F72B1DE.aac", with: VikReplyLog.typedSource)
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

    /// 2026-12-09: two notes of the same second swapped places between runs (the library's
    /// load order varies), so a run compared with itself changed and offset pages could overlap.
    func testSameSecondNotesKeepOneOrderInListsAndSearch() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let notes = ["C", "A", "B"].map {
            RecallNote(id: "\($0)0000000-0000-0000-0000-000000000000", date: at, kind: "text",
                       title: nil, summary: nil, text: "Киль", filePath: "/fixture/\($0).txt")
        }
        for order in [notes, notes.reversed(), [notes[1], notes[2], notes[0]]] {
            let library = RecallLibrary(order)
            XCTAssertEqual(NoteRecall.recentPage(library, limit: 3).notes.map { $0.id.prefix(1) }, ["A", "B", "C"])
            XCTAssertEqual(NoteRecall.searchPage(library, query: "Киль", limit: 3).hits.map { $0.note.id.prefix(1) }, ["A", "B", "C"])
            XCTAssertEqual(NoteRecall.recentPage(library, offset: 2, limit: 1).notes.map { $0.id.prefix(1) }, ["C"])
        }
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

    /// One case, both surfaces, same invented library and document: each finds the note and the paragraph.
    func testRunnerReadsTheSameEvidenceOnBothSurfaces() async throws {
        let document = folder.appendingPathComponent("docs/me.md")
        try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# Документ\n\n## Семья\n\nТётя Роза живёт в Киле с весны.\n\n## Работа\n\nДругая тема.\n"
            .write(to: document, atomically: true, encoding: .utf8)
        let asked = try XCTUnwrap(ToolEval.date("2026-11-21T22:10:53+01:00"))
        let library = RecallLibrary([
            RecallNote(id: "AB12CD34-1111-2222-3333-444455556666", date: asked.addingTimeInterval(-40 * 86400), kind: "text",
                       title: nil, summary: nil, text: "Тётя Роза переехала в Киль весной.", filePath: "/fixture/a.txt"),
            RecallNote(id: "FFFF0000-1111-2222-3333-444455556666", date: asked.addingTimeInterval(86400), kind: "text",
                       title: nil, summary: nil, text: "Киль ещё раз, но позже вопроса.", filePath: "/fixture/later.txt"),
        ])
        let runner = ToolEvalRunner(document: document, reviewQueue: nil, library: { library },
                                    files: { [] }, load: { _ in RecallLibrary([]) }, baseDirectory: folder)
        let testCase = ToolEval.Case(
            id: "aunt", asOf: "2026-11-21T22:10:53+01:00",
            calls: .init(vik: [.init(tool: "search_notes", args: .object(["query": .string("Нигдебыл")])),
                               .init(tool: "search_notes", args: .object(["query": .string("Киль")])),
                               .init(tool: "document_find", args: .object(["queries": .array([.string("Роза")])]))],
                         mcp: [.init(tool: "search_notes", args: .object(["query": .string("Киль"), "until": .string("2026-11-21T22:10")])),
                               .init(tool: "document_find", args: .object(["queries": .array([.string("Роза")])]))]),
            expect: .init(noteIds: ["ab12cd34"], text: ["живёт в Киле"]))
        let outcomes = try await runner.run(testCase)
        XCTAssertEqual(outcomes.map(\.surface), [.vik, .mcp])
        XCTAssertTrue(outcomes[0].calls[0].output.hasPrefix("not_found:"), "A miss among the reads is an answer, not an error")
        for outcome in outcomes {
            XCTAssertEqual(outcome.status, .pass, "\(outcome.surface): \(outcome.problems) \(outcome.missingNoteIds) \(outcome.missingText)")
            XCTAssertFalse(outcome.calls.map(\.output).joined().contains("FFFF0000"), "\(outcome.surface): nothing after the question")
        }
    }

    /// With a reader every note read of Alyona goes through it, and its failure is no Swift answer.
    func testRunnerReadsNotesThroughTheGivenReader() async throws {
        let asked = try XCTUnwrap(ToolEval.date("2026-11-21T22:10:53+01:00"))
        let swift = RecallLibrary([
            RecallNote(id: "FFFF0000-1111-2222-3333-444455556666", date: asked.addingTimeInterval(-86400), kind: "text",
                       title: nil, summary: nil, text: "Киль, прочитанный через Swift.", filePath: "/fixture/a.txt"),
        ])
        func runner(_ search: @escaping VikContextTools.Search) -> ToolEvalRunner {
            ToolEvalRunner(document: nil, reviewQueue: nil, library: { swift }, files: { [] }, load: { _ in swift },
                           reader: { source in
                               XCTAssertEqual(source.lastPathComponent, "question.txt")
                               return .init(search: search, read: { _, _ in nil },
                                            session: { _, _, _ in throw CocoaError(.featureUnsupported) })
                           }, baseDirectory: folder)
        }
        let testCase = ToolEval.Case(
            id: "reader", asOf: "2026-11-21T22:10:53+01:00", currentNote: "question.txt",
            calls: .init(vik: [.init(tool: "search_notes", args: .object(["query": .string("Киль")]))]),
            expect: .init(noteIds: ["ab12cd34"]))
        let found = VikContextTools.Listing(id: "AB12CD34-1111-2222-3333-444455556666", date: asked.addingTimeInterval(-3600),
                                            kind: "text", speech: nil, preview: "Киль через Rust")
        let outcome = try await runner { _, _, _, _, _ in .init(items: [found], total: 1) }.run(testCase, surfaces: [.vik])[0]
        XCTAssertEqual(outcome.status, .pass, "\(outcome.problems) \(outcome.missingNoteIds)")
        XCTAssertFalse(outcome.calls[0].output.contains("FFFF0000"))

        do {
            let failed = try await runner { _, _, _, _, _ in throw CocoaError(.fileReadCorruptFile) }.run(testCase, surfaces: [.vik])[0]
            XCTAssertNotEqual(failed.status, .pass)
            XCTAssertFalse(failed.calls.contains { $0.output.contains("FFFF0000") }, "No Swift answer in its place")
        } catch is CocoaError {}
    }

    func testRunnerRefusesWritesAndPrivateMode() async throws {
        let runner = ToolEvalRunner(document: nil, reviewQueue: nil, library: { RecallLibrary([]) },
                                    files: { [] }, load: { _ in RecallLibrary([]) }, baseDirectory: folder)
        let recordings = FileStore.recordingsDirectory()
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? [])
        let write = ToolEval.Case(id: "w", asOf: "2026-11-21", calls: .init(mcp: [.init(
            tool: "create_note", args: .object(["title": .string("eval write probe"), "markdown": .string("x")]))]))
        let outcome = try await runner.run(write, surfaces: [.mcp])[0]
        XCTAssertEqual(outcome.status, .error)
        XCTAssertTrue(outcome.calls[0].output.contains("disabled"), outcome.calls[0].output)
        XCTAssertEqual(Set((try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []), before, "No note was written")

        setenv("WIMM_PRIVATE_MODE", "1", 1)
        do {
            _ = try await runner.run(write)
            XCTFail("Private mode must refuse")
        } catch let error as ToolEvalRunner.RunError {
            XCTAssertEqual(error.localizedDescription, ToolEvalRunner.RunError.privateMode.localizedDescription)
        }
    }
}
