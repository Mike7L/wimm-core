import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary
@testable import WimmStudio

final class VikContextToolsTests: XCTestCase {
    private let document = "# Документ\n\n## Семья\n\nЖивут в Киле.\n\n## Работа\n\nДругая тема."
    private var current: URL { StoragePaths.baseDirectory().appendingPathComponent("Wimm_2026-11-06_19-00-00_CURRENT.aac") }

    func testReadsSecretaryOutlineSectionAndExactBlocksWithoutChangingDocument() async throws {
        let tools = VikContextTools(document: document, source: current, isAllowed: { true }, files: { [] })
        let outline = try object(await tools.read("document_outline", arguments: "{}"))
        let items = try XCTUnwrap(outline["items"] as? [[String: Any]])
        let family = try XCTUnwrap(items.first { ($0["title"] as? String) == "## Семья" }?["id"] as? String)
        let section = try object(await tools.read("document_section", arguments: "{\"id\":\"\(family)\"}"))
        XCTAssertEqual(section["status"] as? String, "complete")
        let blocks = try XCTUnwrap(section["blocks"] as? [[String: Any]])
        let body = try XCTUnwrap(blocks.first { ($0["text"] as? String)?.contains("Киле") == true }?["id"] as? String)
        let read = try await tools.read("document_blocks", arguments: "{\"ids\":[\"\(body)\",\"b999999\"]}")
        XCTAssertTrue(read.contains("Киле")); XCTAssertFalse(read.contains("Другая тема"))
        XCTAssertEqual(try object(read)["missing"] as? [String], ["b999999"])
        let transcript = await tools.transcript()
        XCTAssertTrue(transcript.contains("document_section")); XCTAssertTrue(transcript.contains("Киле"))
    }

    func testPreviousAndHourExcludeCurrentAndFutureAndReadLegacyLiveEvidence() async throws {
        let dir = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["Wimm_2026-11-06_17-00-00_OLD.txt", "Wimm_2026-11-06_18-30-00_PRIOR.aac",
                     "Wimm_2026-11-06_19-00-00_CURRENT.aac", "Wimm_2026-11-06_19-01-00_FUTURE.txt"]
        let files = names.map { dir.appendingPathComponent($0) }
        try Data("Старое".utf8).write(to: files[0])
        try Data().write(to: files[1])
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: files[1])) { meta in
            meta["transcription"] = ["localTranscript": "Они живут в Киле", "transcript": "Они живут у моря", "provider": "parakeet"]
            return true
        }
        let now = try XCTUnwrap(FileStore.recordingDateFromFileName(files[2])).addingTimeInterval(12)
        let tools = VikContextTools(document: "", source: files[2], asOf: now, isAllowed: { true }, files: { files })
        let list = try object(await tools.read("notes_last_hour", arguments: "{}"))
        XCTAssertEqual(list["total"] as? Int, 1)
        let previous = try await tools.read("previous_note", arguments: "{}")
        XCTAssertTrue(previous.contains("Киле")); XCTAssertTrue(previous.contains("у моря"))
        XCTAssertFalse(previous.contains("Старое"))
        let id = try XCTUnwrap(try object(previous)["id"] as? String)
        let exact = try await tools.read("read_note", arguments: "{\"id\":\"\(id)\"}")
        XCTAssertEqual(try object(exact)["text"] as? String, try object(previous)["text"] as? String)
        let missing = try await tools.read("read_note", arguments: "{\"id\":\"../secret\"}")
        XCTAssertTrue(missing.hasPrefix("not_found"))
    }

    func testSessionLogIsTheNotesSinceTheStartOldestFirstWithHerRepliesAndKeepsTheNewestInBudget() async throws {
        let dir = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["Wimm_2026-11-06_18-00-00_BEFORE.txt", "Wimm_2026-11-06_18-30-00_STEPA.txt",
                     "Wimm_2026-11-06_18-40-00_STEPB.txt", "Wimm_2026-11-06_19-00-00_CURRENT.txt",
                     "Wimm_2026-11-06_19-01-00_FUTURE.txt"]
        let files = names.map { dir.appendingPathComponent($0) }
        for (file, text) in zip(files, ["До работы", "Открыл форму", "Приложил справку", "Алёна, что дальше", "Потом"]) {
            try Data(text.utf8).write(to: file)
        }
        let since = try XCTUnwrap(FileStore.recordingDateFromFileName(files[1]))
        let now = try XCTUnwrap(FileStore.recordingDateFromFileName(files[3])).addingTimeInterval(12)
        let replies: VikContextTools.Replies = { _ in
            [VikReplyLog.Entry(date: since.addingTimeInterval(900), request: "что дальше", answer: "Справка."),
             VikReplyLog.Entry(date: since.addingTimeInterval(-900), request: "раньше", answer: "Старое.")]
        }
        let tools = VikContextTools(document: "", source: files[3], asOf: now, isAllowed: { true },
                                    files: { files }, replies: replies)
        let log = try await tools.sessionLog(since: since)
        let first = try XCTUnwrap(log.range(of: "Открыл форму")), second = try XCTUnwrap(log.range(of: "Приложил справку"))
        XCTAssertTrue(first.lowerBound < second.lowerBound, log)
        XCTAssertTrue(log.contains("ты: «Справка.»"), log)
        for absent in ["До работы", "что дальше»\n", "Потом", "Старое."] { XCTAssertFalse(log.contains(absent), absent) }
        let transcript = await tools.transcript()
        XCTAssertTrue(transcript.contains("work_session_log"))

        let tight = VikContextTools(document: "", source: files[3], asOf: now, isAllowed: { true },
                                    files: { files }, replies: { _ in [] })
        let cut = try await tight.sessionLog(since: since, byteLimit: 40)
        XCTAssertTrue(cut.contains("Приложил справку") && !cut.contains("Открыл форму"), cut)
        XCTAssertTrue(cut.contains("ещё 1 более ранних"), cut)
    }

    func testRevokedReadReturnsNoEvidenceEvenWhenLoaderFinishesLate() async throws {
        let gate = ReadGate()
        let source = current
        let tools = VikContextTools(document: document, source: source, isAllowed: { await gate.allowed },
                                    files: { [source.deletingLastPathComponent().appendingPathComponent("Wimm_2026-11-06_18-59-00_PREV.txt")] },
                                    load: { _ in await gate.load() })
        let task = Task { try await tools.read("previous_note", arguments: "{}") }
        for _ in 0..<200 { if await gate.loading { break }; try await Task.sleep(for: .milliseconds(2)) }
        await gate.revoke()
        do { _ = try await task.value; XCTFail("revoked read must fail") } catch is CancellationError {} 
        let transcript = await tools.transcript()
        XCTAssertTrue(transcript.isEmpty)
    }

    func testPreloadedCarriesOutlineOpenItemsAndTodayNotesAndIsKeptAsEvidence() async throws {
        let dir = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["Wimm_2026-11-05_21-00-00_YESTERDAY.txt", "Wimm_2026-11-06_08-15-00_MORNING.txt",
                     "Wimm_2026-11-06_18-30-00_RECENT.txt", "Wimm_2026-11-06_19-00-00_CURRENT.aac"]
        let files = names.map { dir.appendingPathComponent($0) }
        for (file, text) in zip(files.prefix(3), ["Вчерашнее", "Утром про выплату", "Вечерняя запись"]) {
            try Data(text.utf8).write(to: file)
        }
        let marked = document + "\n\n## Деньги\n\nВыяснить выплату за ноябрь. **[D7]**"
        let now = try XCTUnwrap(FileStore.recordingDateFromFileName(files[3])).addingTimeInterval(10)
        let tools = VikContextTools(document: marked, source: files[3], asOf: now, isAllowed: { true }, files: { files })
        let context = try await tools.preloaded()
        XCTAssertTrue(context.contains("## Семья")); XCTAssertTrue(context.contains("open_items:"))
        XCTAssertTrue(context.contains("Выяснить выплату")); XCTAssertTrue(context.contains("notes_today:"))
        XCTAssertTrue(context.contains("Утром про выплату")); XCTAssertTrue(context.contains("Вечерняя запись"))
        XCTAssertFalse(context.contains("Вчерашнее"))
        let transcript = await tools.transcript()
        XCTAssertTrue(transcript.contains("### document_outline"))
        XCTAssertTrue(transcript.contains("### open_items"))
        XCTAssertTrue(transcript.contains("### notes_today"))
    }

    func testPeriodListingPagesLargerThanKeywordSearchAndRespectsByteLimit() async throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(current))
        let start = calendar.startOfDay(for: asked)
        let notes = (1...60).map { i in
            libraryNote("d\(i)", "Запись \(i) с ключевым словом маяк", at: start.addingTimeInterval(Double(i) * 600))
        }
        let library = RecallLibrary(notes)
        let tools = VikContextTools(document: "", source: current, asOf: asked.addingTimeInterval(5),
                                    isAllowed: { true }, files: { [] }, library: { library })
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let today = day.string(from: start)
        let period = try object(await tools.read("search_notes", arguments: "{\"since\":\"\(today)\"}"))
        let periodItems = try XCTUnwrap(period["items"] as? [[String: Any]])
        XCTAssertEqual(periodItems.count, VikContextTools.periodPageLimit)
        XCTAssertEqual(period["total"] as? Int, 60)
        XCTAssertEqual(period["nextOffset"] as? Int, VikContextTools.periodPageLimit)

        let keyword = try object(await tools.read("search_notes", arguments: "{\"query\":\"маяк\"}"))
        let keywordItems = try XCTUnwrap(keyword["items"] as? [[String: Any]])
        XCTAssertEqual(keywordItems.count, VikContextTools.searchPageLimit)
        XCTAssertEqual(keyword["total"] as? Int, 60)
        XCTAssertEqual(keyword["nextOffset"] as? Int, VikContextTools.searchPageLimit)

        XCTAssertFalse(tools.tools.contains { $0.name == "my_recent_replies" }, "Her memory is attached, not asked for")
    }

    func testDeniedAccessNeverTouchesFiles() async {
        let tools = VikContextTools(document: document, source: current, isAllowed: { false }, files: { XCTFail("must not read"); return [] })
        do { _ = try await tools.preloaded(); XCTFail("must refuse") } catch {}
        do { _ = try await tools.read("notes_last_hour", arguments: "{}"); XCTFail("must refuse") } catch {}
        do { _ = try await tools.read("document_outline", arguments: "{}"); XCTFail("must refuse") } catch {}
    }

    /// 2026-12-02: an empty outline page read like "the document has no headings", not "no document".
    func testMissingDocumentIsNamedByTheOutlineToo() async throws {
        let tools = VikContextTools(document: "", source: current, isAllowed: { true }, files: { [] })
        let outline = try await tools.read("document_outline", arguments: "{}")
        XCTAssertEqual(outline, "not_found: no personal document is open")
    }

    // MARK: - Whole-library search, document search, follow-ups, secretary questions

    private func libraryNote(_ id: String, _ text: String, at date: Date, file: String? = nil) -> RecallNote {
        RecallNote(id: id, date: date, kind: "text", title: nil, summary: nil, text: text,
                   filePath: file ?? "/fixture/\(id).txt")
    }

    func testPastVisitFindsUnnamedOutcomeByDayAndLetsAlyonaReadBeyondPreview() async throws {
        let source = StoragePaths.baseDirectory().appendingPathComponent("Wimm_2026-12-08_19-00-00_CURRENT.aac")
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(source))
        let thursday = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3)))
        let outcome = "Я туда ходил. " + String(repeating: "Была очередь. ", count: 25) + "Сказали ждать до среды."
        let library = RecallLibrary([
            libraryNote("before", "Накануне", at: thursday.addingTimeInterval(-1)),
            libraryNote("visit", outcome, at: thursday.addingTimeInterval(23 * 3600)),
            libraryNote("after", "На следующий день", at: thursday.addingTimeInterval(24 * 3600))
        ])
        let tools = VikContextTools(document: "", source: source, asOf: asked, isAllowed: { true },
                                    files: { [] }, library: { library })
        let context = try await VikModelRequest.pastDayContext(for: "Я был в кассе в прошлый четверг. Что дальше?",
                                                            now: asked, reader: tools)
        XCTAssertTrue(context.contains("2026-12-03"))
        XCTAssertTrue(context.contains("Я туда ходил"))
        XCTAssertFalse(context.contains("Накануне"))
        XCTAssertFalse(context.contains("На следующий день"))
        XCTAssertFalse(context.contains("ждать до среды"))
        let read = try await tools.read("read_note", arguments: #"{"id":"visit"}"#)
        XCTAssertTrue(read.contains("Сказали ждать до среды"))
        let evidence = await tools.transcript()
        XCTAssertTrue(evidence.contains("### search_notes") && evidence.contains("### read_note"))
    }

    func testSearchNotesFindsOlderNotesExcludesCurrentAndReadsThem() async throws {
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(current))
        let library = RecallLibrary([
            libraryNote("old-kiel", "Тётя Роза переехала в Киль весной.", at: asked.addingTimeInterval(-40 * 86400)),
            libraryNote("other", "Купить хлеб.", at: asked.addingTimeInterval(-86400)),
            libraryNote("self", "Алёна, где живёт тётя Роза? Киль?", at: asked, file: current.path),
        ])
        let tools = VikContextTools(document: "", source: current, asOf: asked.addingTimeInterval(5),
                                    isAllowed: { true }, files: { [] }, library: { library })
        let found = try object(await tools.read("search_notes", arguments: "{\"query\":\"Киль\"}"))
        let items = try XCTUnwrap(found["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["id"] as? String }, ["old-kiel"], "The asking note is not its own evidence")
        XCTAssertEqual(found["total"] as? Int, 1)
        let read = try object(await tools.read("read_note", arguments: "{\"id\":\"old-kiel\"}"))
        XCTAssertTrue((read["text"] as? String)?.contains("Тётя Роза") == true)
        let none = try await tools.read("search_notes", arguments: "{\"query\":\"Марсель\"}")
        XCTAssertTrue(none.hasPrefix("not_found"), none)
    }

    func testSearchNotesListsAPeriodWithoutQueryAndRejectsBadDates() async throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(current))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: asked)))
        let library = RecallLibrary([
            libraryNote("y1", "Утро вчера", at: yesterday.addingTimeInterval(9 * 3600)),
            libraryNote("y2", "Вечер вчера", at: yesterday.addingTimeInterval(22 * 3600)),
            libraryNote("before", "Позавчера", at: yesterday.addingTimeInterval(-3600)),
        ])
        let tools = VikContextTools(document: "", source: current, isAllowed: { true }, files: { [] }, library: { library })
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let text = day.string(from: yesterday)
        let listed = try object(await tools.read("search_notes", arguments: "{\"since\":\"\(text)\",\"until\":\"\(text)\"}"))
        XCTAssertEqual((listed["items"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["y2", "y1"])
        let bad = try await tools.read("search_notes", arguments: "{\"since\":\"вчера\"}")
        XCTAssertTrue(bad.hasPrefix("error:"), "A bad date is the model's to fix, not the exchange's end")
        let empty = try await tools.read("search_notes", arguments: "{}")
        XCTAssertTrue(empty.hasPrefix("error:"))
    }

    func testSearchWithoutLibrarySaysWhatToUseInstead() async throws {
        let tools = VikContextTools(document: "", source: current, isAllowed: { true }, files: { [] })
        let result = try await tools.read("search_notes", arguments: "{\"query\":\"Киль\"}")
        XCTAssertTrue(result.contains("notes_last_hour"), result)
    }

    /// Without the Rust core, or when it fails, she says so. No Swift reader steps in.
    func testUnreadableNotesAreSaidAndTheDocumentStillAnswers() async throws {
        let failing = VikContextTools.Reader(
            search: { _, _, _, _, _ in throw NoteReadError(code: "library_unreadable") },
            read: { _, _ in throw NoteReadError(code: "library_unreadable") },
            session: { _, _, _ in throw NoteReadError(code: "library_unreadable") })
        for (reader, code) in [(VikContextTools.Reader.unavailable, "core_missing"), (failing, "library_unreadable")] {
            let said = VikReplyLog.Entry(date: Date(), request: "готово", answer: "Отлично.")
            let tools = VikContextTools(document: document, source: current, isAllowed: { true },
                                        files: { XCTFail("no Swift read"); return [] },
                                        load: { _ in XCTFail("no Swift read"); return RecallLibrary([]) },
                                        library: { XCTFail("no Swift read"); return nil }, reader: reader,
                                        replies: { _ in [said] })
            for (name, arguments) in [("search_notes", #"{"query":"Киль"}"#), ("notes_today", "{}"), ("notes_last_hour", "{}"),
                                      ("previous_note", "{}"), ("read_note", #"{"id":"AB12CD34"}"#)] {
                let result = try await tools.read(name, arguments: arguments)
                XCTAssertTrue(result.hasPrefix("error:") && result.contains(code), "\(name): \(result)")
            }
            let context = try await tools.preloaded()
            XCTAssertTrue(context.contains("## Семья") && context.contains(code), context)
            do {
                _ = try await tools.preloaded(requiringNotes: true)
                XCTFail("a read ahead of the question must be tried again, not kept")
            } catch { XCTAssertEqual((error as? NoteReadError)?.code, code) }
            let log = try await tools.sessionLog(since: .distantPast)
            XCTAssertTrue(log.contains(code) && log.contains("Отлично."), log)
        }
    }

    func testARefusalOrACancellationInTheReaderStillEndsTheExchange() async throws {
        for error in [PrivateModeError.cloudRequestRefused("test") as Error, CancellationError()] {
            let reader = VikContextTools.Reader(search: { _, _, _, _, _ in throw error }, read: { _, _ in throw error },
                                                session: { _, _, _ in throw error })
            let tools = VikContextTools(document: document, source: current, isAllowed: { true }, reader: reader)
            do {
                _ = try await tools.read("search_notes", arguments: #"{"query":"Киль"}"#)
                XCTFail("must throw")
            } catch { XCTAssertFalse(error is NoteReadError) }
            do {
                _ = try await tools.sessionLog(since: .distantPast)
                XCTFail("must throw")
            } catch { XCTAssertFalse(error is NoteReadError) }
            let evidence = await tools.transcript()
            XCTAssertFalse(evidence.contains("search_notes") || evidence.contains("work_session_log"), evidence)
        }
    }

    func testDocumentFindReturnsBlocksWithHeadingPath() async throws {
        let tools = VikContextTools(document: document, source: current, isAllowed: { true }, files: { [] })
        let found = try object(await tools.read("document_find", arguments: "{\"queries\":[\"Киле\"]}"))
        let blocks = try XCTUnwrap(found["blocks"] as? [[String: Any]])
        let hit = try XCTUnwrap(blocks.first { ($0["text"] as? String)?.contains("Киле") == true })
        XCTAssertTrue((hit["path"] as? String)?.contains("Семья") == true)
        let bad = try await tools.read("document_find", arguments: "{\"queries\":[]}")
        XCTAssertTrue(bad.hasPrefix("error:"))
    }

    func testRecentExchangesAreAttachedOldestFirstWithTypedLinesMarked() async throws {
        let asked = Date()
        let entries = [
            VikReplyLog.Entry(date: asked.addingTimeInterval(-60), request: "что делать", answer: "Позвони в кассу. Уже звонил?"),
            VikReplyLog.Entry(date: asked.addingTimeInterval(-900), request: "договор подписал, в кассу иду завтра до двенадцати",
                              answer: "Поняла.", isTyped: true),
            VikReplyLog.Entry(date: asked.addingTimeInterval(-300), request: "Тишина 5 мин.", answer: "Как идёт?", isCheckIn: true),
            VikReplyLog.Entry(date: asked.addingTimeInterval(-30), request: String(repeating: "я", count: 4_000), answer: "Да."),
        ]
        let tools = VikContextTools(document: "", source: current, asOf: asked, isAllowed: { true }, files: { [] },
                                    replies: { _ in entries })
        let context = try await tools.preloaded()
        XCTAssertFalse(context.contains("договор"), "The memory is its own block, not part of the preloaded reads")
        let attached = try await tools.recentExchanges()
        let recent = try XCTUnwrap(attached)
        let lines = recent.split(separator: "\n")
        XCTAssertEqual(lines.count, 3, "A check-in is nobody's exchange")
        XCTAssertTrue(lines[0].contains("(набрано текстом, заметки нет) он: «договор подписал"), String(lines[0]))
        XCTAssertTrue(lines[1].contains("он: «что делать» ты: «Позвони в кассу. Уже звонил?»"), String(lines[1]))
        XCTAssertFalse(lines[1].contains("набрано"))
        XCTAssertTrue(lines[2].contains(String(repeating: "я", count: VikContextTools.exchangeClip) + "…»"), "Clipped, not dropped")
        let saved = await tools.transcript()
        XCTAssertTrue(saved.contains("### recent_exchanges"), "The saved exchange shows what she was given")

        // A work session's block already has its own replies: only the earlier ones are memory.
        let before = try await tools.recentExchanges(excludingSince: asked.addingTimeInterval(-600))
        XCTAssertEqual(before?.split(separator: "\n").count, 1)
        let none = try await VikContextTools(document: "", source: current, asOf: asked, isAllowed: { true }, files: { [] },
                                             replies: { _ in [] }).recentExchanges()
        XCTAssertNil(none)
        let denied = VikContextTools(document: "", source: current, asOf: asked, isAllowed: { false }, files: { [] },
                                     replies: { _ in XCTFail("must not read"); return [] })
        do { _ = try await denied.recentExchanges(); XCTFail("must refuse") } catch {}
    }

    func testReplyLogRoundTripsAndKeepsOnlyTheWindow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vik-replies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let fresh = VikReplyLog.text(date: now.addingTimeInterval(-600), source: "a.m4a", request: "вопрос", answer: "ответ\n\nвторой абзац",
                                     note: "заметка **Алёна:** в тексте", context: "")
        try Data(fresh.utf8).write(to: dir.appendingPathComponent("1.md"))
        let stale = VikReplyLog.text(date: now.addingTimeInterval(-25 * 3600), source: "b.m4a", request: "старый", answer: "старый ответ",
                                     note: "", context: "")
        try Data(stale.utf8).write(to: dir.appendingPathComponent("2.md"))
        try Data("# Чужой файл".utf8).write(to: dir.appendingPathComponent("3.md"))
        // Yesterday evening still counts: a day of memory, typed lines marked.
        let typed = VikReplyLog.text(date: now.addingTimeInterval(-21 * 3600), source: VikReplyLog.typedSource, request: "набрал",
                                     answer: "ок", note: VikReplyLog.noTypedNote, context: "")
        try Data(typed.utf8).write(to: dir.appendingPathComponent("4.md"))
        let checkIn = VikReplyLog.text(date: now.addingTimeInterval(-1200), source: VikWorkSession.checkInSource, request: "Тишина 5 мин.",
                                       answer: "Как идёт?", note: VikWorkSession.noCheckInNote, context: "")
        try Data(checkIn.utf8).write(to: dir.appendingPathComponent("5.md"))
        let entries = VikReplyLog.recent(before: now, directory: dir)
        XCTAssertEqual(entries.map(\.request), ["вопрос", "Тишина 5 мин.", "набрал"])
        XCTAssertEqual(entries.map(\.isTyped), [false, false, true])
        XCTAssertEqual(entries.map(\.isCheckIn), [false, true, false])
        XCTAssertEqual(entries.first?.answer, "ответ\n\nвторой абзац")
    }

    func testSecretaryQuestionsListsOpenQuestionsWithOptions() async throws {
        let queue = """
        # Очередь

        ## Открытые вопросы

        - **Q12.** Когда переезд Розы? [S3]
          - A) Весной
          - B) Летом

        ## Закрытые

        - **Q3.** Старый вопрос.
        """
        let tools = VikContextTools(document: "", source: current, isAllowed: { true }, files: { [] }, reviewQueue: { queue })
        let listed = try object(await tools.read("secretary_questions", arguments: "{}"))
        let items = try XCTUnwrap(listed["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["number"] as? Int }, [12])
        let missing = try await VikContextTools(document: "", source: current, isAllowed: { true }, files: { [] })
            .read("secretary_questions", arguments: "{}")
        XCTAssertTrue(missing.hasPrefix("not_found"))
    }

    /// Open matters come from the same frozen document as the other document tools:
    /// a short listing first, the whole paragraph through document_blocks.
    func testOpenItemsListMarkedParagraphsAsPreviewsAndPage() async throws {
        let long = String(repeating: "Очень длинное дело. ", count: 30)
        let marked = "# Документ\n\n## Деньги\n\nВыяснить, пришла ли выплата за ноябрь. **[D7]**\n\n" +
            "Просто абзац без метки.\n\n## Аренда\n\n\(long)**[D12]**"
        let tools = VikContextTools(document: marked, source: current, isAllowed: { true }, files: { [] })
        let listed = try object(await tools.read("open_items", arguments: "{}"))
        let items = try XCTUnwrap(listed["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["number"] as? Int }, [7, 12])
        XCTAssertEqual(listed["total"] as? Int, 2)
        XCTAssertTrue((items[0]["path"] as? String)?.contains("Деньги") == true)
        XCTAssertEqual((items[1]["preview"] as? String)?.count, VikContextTools.openItemPreview)
        // The preview is not the evidence: the whole paragraph is read by its block ID.
        let id = try XCTUnwrap(items[1]["id"] as? String)
        let whole = try await tools.read("document_blocks", arguments: "{\"ids\":[\"\(id)\"]}")
        XCTAssertTrue(whole.contains("[D12]"))
        let second = try object(await tools.read("open_items", arguments: "{\"offset\":1}"))
        XCTAssertEqual((second["items"] as? [[String: Any]])?.compactMap { $0["number"] as? Int }, [12])
        XCTAssertTrue(second["nextOffset"] == nil || second["nextOffset"] is NSNull)
        let none = try await VikContextTools(document: document, source: current, isAllowed: { true }, files: { [] })
            .read("open_items", arguments: "{}")
        XCTAssertTrue(none.hasPrefix("not_found"))
        XCTAssertTrue(VikModelRequest.prompt.contains("# Совет, что делать"))
    }

    func testDeniedAccessNeverLoadsTheLibrary() async {
        let tools = VikContextTools(document: "", source: current, isAllowed: { false }, files: { [] },
                                    library: { XCTFail("must not load"); return nil })
        do { _ = try await tools.read("search_notes", arguments: "{\"query\":\"x\"}"); XCTFail("must refuse") } catch {}
    }

    private func object(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}

private actor ReadGate {
    var allowed = true
    var loading = false
    private var continuation: CheckedContinuation<RecallLibrary, Never>?
    func load() async -> RecallLibrary {
        loading = true
        return await withCheckedContinuation { continuation = $0 }
    }
    func revoke() { allowed = false; continuation?.resume(returning: RecallLibrary([])); continuation = nil }
}
