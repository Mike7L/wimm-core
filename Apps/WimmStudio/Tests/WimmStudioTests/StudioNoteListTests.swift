import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

@MainActor
final class StudioNoteListTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, month: Int = 11) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    private func note(_ name: String, at date: Date, text: String = "") -> Note {
        let file = URL(fileURLWithPath: "/tmp/studio-note-list/\(name)")
        return Note(id: UUID(), index: 0, fileURL: file, fileCreated: date, start: 0, end: 0,
                    text: text, isFailed: false,
                    metadataURL: FileStore.metadataURL(forRecordingURL: file), hasRaw: false)
    }

    private func entry(_ name: String, at date: Date, text: String = "") -> StudioLibraryNote {
        StudioLibraryNote(note(name, at: date, text: text))
    }

    func testNotesGroupByDayNewestFirstAndRowsKeepTheirNoteIDs() {
        // `RecentNotes.allNotes` order: oldest first.
        let notes = [
            entry("a.m4a", at: date(19, 9)),
            entry("b.txt", at: date(20, 8)),
            entry("c.png", at: date(20, 23)),
            entry("d.pdf", at: date(21, 0)),
        ]
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(list.days.map(\.start), [date(21, 0), date(20, 0), date(19, 0)])
        XCTAssertEqual(list.days.map { $0.notes.map(\.fileURL.lastPathComponent) },
                       [["d.pdf"], ["c.png", "b.txt"], ["a.m4a"]])
        XCTAssertEqual(list.days.flatMap(\.notes).map(\.id), notes.reversed().map(\.id))
        XCTAssertEqual(list.count, 4)
    }

    func testFilterKeepsOneNoteContentKind() {
        let notes = [
            entry("voice.m4a", at: date(20, 9)),
            entry("typed.md", at: date(20, 10)),
            entry("log.csv", at: date(20, 11)),
            entry("photo.heic", at: date(21, 9)),
            entry("scan.pdf", at: date(21, 10)),
        ]
        func names(_ filter: StudioNoteList.Filter) -> [String] {
            StudioNoteList(notes: notes, filter: filter, calendar: calendar).days
                .flatMap(\.notes).map(\.fileURL.lastPathComponent)
        }
        XCTAssertEqual(names(.audio), ["voice.m4a"])
        XCTAssertEqual(names(.text), ["typed.md"])
        XCTAssertEqual(names(.image), ["photo.heic"])
        XCTAssertEqual(names(.pdf), ["scan.pdf"])
        XCTAssertEqual(names(.document), ["log.csv"], "NoteContent: csv is a document, not a typed note")
        XCTAssertEqual(names(.all).count, 5)
        // A filter that empties a day drops the day.
        XCTAssertEqual(StudioNoteList(notes: notes, filter: .image, calendar: calendar).days.map(\.start), [date(21, 0)])
    }

    func testMarkFilterKeepsNotesWithThatSecretaryMarkOrCitation() {
        let notes = [
            entry("kept.m4a", at: date(20, 9)),
            entry("hiss.m4a", at: date(20, 10)),
            entry("waiting.m4a", at: date(20, 11)),
            entry("broken.m4a", at: date(20, 12)),
            entry("fresh.m4a", at: date(21, 9)),
            entry("scan.pdf", at: date(21, 10)),
        ]
        let marks: [String: AgentMarkStore.Mark.Status] = [
            "kept.m4a": .applied, "hiss.m4a": .noise, "waiting.m4a": .pending, "broken.m4a": .failed, "scan.pdf": .noise,
        ]
        let cited: Set<String> = ["kept.meta.json"]
        func names(_ mark: StudioNoteList.Mark, filter: StudioNoteList.Filter = .all) -> [String] {
            StudioNoteList(notes: notes, filter: filter, mark: mark, marks: marks, cited: cited, calendar: calendar)
                .days.flatMap(\.notes).map(\.fileURL.lastPathComponent)
        }
        XCTAssertEqual(names(.all).count, 6)
        XCTAssertEqual(names(.noise), ["scan.pdf", "hiss.m4a"])
        XCTAssertEqual(names(.noise, filter: .audio), ["hiss.m4a"], "kind and mark combine")
        XCTAssertEqual(names(.applied), ["kept.m4a"])
        XCTAssertEqual(names(.pending), ["waiting.m4a"])
        XCTAssertEqual(names(.failed), ["broken.m4a"])
        XCTAssertEqual(names(.unmarked), ["fresh.m4a"])
        XCTAssertEqual(names(.cited), ["kept.m4a"])
    }

    func testTrashNotesListTheTrashFolderOnly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioTrashNotesTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "gone".write(to: root.appendingPathComponent("Wimm_2026-11-20_09-00-00.txt"), atomically: true, encoding: .utf8)
        try "{}".write(to: root.appendingPathComponent("orphan.meta.json"), atomically: true, encoding: .utf8)
        let trash = StudioTrashNotes(directory: root)
        await trash.reload()
        XCTAssertEqual(trash.notes.map(\.fileURL.lastPathComponent), ["Wimm_2026-11-20_09-00-00.txt"])
        XCTAssertFalse(trash.isLoading)
    }

    func testANamedSetReplacesTheKindAndMarkFilters() {
        let notes = [
            entry("voice.m4a", at: date(20, 9)),
            entry("typed.md", at: date(20, 10)),
            entry("photo.heic", at: date(21, 9)),
        ]
        let list = StudioNoteList(notes: notes, filter: .audio, mark: .applied, only: ["typed.md", "photo.heic", "gone.m4a"],
                                  calendar: calendar)
        XCTAssertEqual(list.days.flatMap(\.notes).map(\.fileURL.lastPathComponent), ["photo.heic", "typed.md"],
                       "a pass's notes are shown whole, whatever the list was filtered to; a deleted note is simply absent")
        XCTAssertEqual(StudioNoteList(notes: notes, filter: .all, only: [], calendar: calendar).count, 0)
    }

    /// A note opened from elsewhere (timeline, document, HUD) opens in its row even
    /// when the filters leave it out: it is listed in its day, outside the count.
    func testTheOpenNoteIsListedEvenOutsideTheFilters() {
        let notes = [
            entry("a.m4a", at: date(19, 9)),
            entry("b.txt", at: date(20, 8)),
            entry("c.m4a", at: date(20, 23)),
        ]
        let typed = notes[1]
        let plain = StudioNoteList(notes: notes, filter: .audio, calendar: calendar)
        XCTAssertFalse(plain.ids.contains(typed.id))
        XCTAssertNil(plain.addedOpenNote)

        let list = StudioNoteList(notes: notes, filter: .audio, open: typed, calendar: calendar)
        XCTAssertEqual(list.days.map { $0.notes.map(\.fileURL.lastPathComponent) }, [["c.m4a", "b.txt"], ["a.m4a"]])
        XCTAssertEqual(list.addedOpenNote, typed.id)
        XCTAssertEqual(list.count, 2, "The added note is not one of the filter's notes")

        // A note the filters keep is not added twice.
        let kept = StudioNoteList(notes: notes, filter: .all, open: typed, calendar: calendar)
        XCTAssertNil(kept.addedOpenNote)
        XCTAssertEqual(kept.count, 3)

        // A note that is not in the source at all (the Trash, a note just made) is listed too.
        let fresh = entry("d.md", at: date(21, 7))
        let added = StudioNoteList(notes: notes, filter: .all, open: fresh, calendar: calendar)
        XCTAssertEqual(added.days.first?.notes.map(\.id), [fresh.id])
    }

    /// The open note's day stays shown past the page: new notes on top never push it out.
    func testTheOpenNotesDayStaysShown() {
        let notes = [entry("old.m4a", at: date(10, 9))] + (0..<3).map { entry("n\($0).txt", at: date(20, 8 + $0)) }
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(list.dayCount(holding: 3), 1)
        XCTAssertEqual(list.dayCount(holding: 3, keeping: notes[0].id), 2)
        XCTAssertEqual(list.dayCount(holding: 3, keeping: notes[1].id), 1)
        XCTAssertEqual(list.dayCount(holding: 3, keeping: nil), 1)
    }

    /// ↑/↓ and the open note's strip step through the shown rows, across days.
    func testNeighboursFollowTheShownRowsAcrossDays() {
        let notes = [
            entry("a.m4a", at: date(19, 9)),
            entry("b.txt", at: date(20, 8)),
            entry("c.m4a", at: date(20, 23)),
        ]
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(list.neighbor(of: notes[1].id, offset: 1, inFirst: 2)?.id, notes[0].id)
        XCTAssertEqual(list.neighbor(of: notes[1].id, offset: -1, inFirst: 2)?.id, notes[2].id)
        XCTAssertNil(list.neighbor(of: notes[2].id, offset: -1, inFirst: 2))
        XCTAssertNil(list.neighbor(of: notes[1].id, offset: 1, inFirst: 1), "Past the shown days there is no neighbour")
        XCTAssertNil(list.neighbor(of: UUID(), offset: 1, inFirst: 2))
    }

    func testDayRequestFindsThatDayOrTheNearestOlderOne() {
        let list = StudioNoteList(notes: [entry("a.m4a", at: date(10, 9)), entry("b.m4a", at: date(20, 9))],
                                  filter: .all, calendar: calendar)
        XCTAssertEqual(list.day(nearest: date(20, 18), calendar: calendar)?.start, date(20, 0))
        XCTAssertEqual(list.day(nearest: date(15, 12), calendar: calendar)?.start, date(10, 0))
        XCTAssertEqual(list.day(nearest: date(1, 12), calendar: calendar)?.start, date(10, 0),
                       "before every note: the oldest day")
        XCTAssertNil(StudioNoteList(notes: [], filter: .all).day(nearest: Date()))
    }

    func testShownDaysAreWholeDaysHoldingTheNoteBudget() {
        // Newest first: day 20 has 2 notes, day 15 has 1, day 10 has 2.
        let notes = [entry("a.m4a", at: date(10, 9)), entry("b.m4a", at: date(10, 10)),
                     entry("c.m4a", at: date(15, 9)),
                     entry("d.m4a", at: date(20, 9)), entry("e.m4a", at: date(20, 10))]
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(list.dayCount(holding: 1), 1, "at least one whole day")
        XCTAssertEqual(list.dayCount(holding: 3), 2)
        XCTAssertEqual(list.dayCount(holding: 100), 3, "never more than listed")
        XCTAssertEqual(list.noteCount(inFirst: 2), 3)
        XCTAssertEqual(list.dayIndex(of: notes[0].id), 2)
        XCTAssertEqual(StudioNoteList(notes: [], filter: .all).dayCount(holding: 300), 0)
    }

    func testShowDayShowsTheListAndRepeatsScroll() {
        let name = "StudioNoteListTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let model = StudioWindowModel(defaults: defaults)
        XCTAssertFalse(model.isVisible(.notes))
        model.showDay(date(20, 9))
        XCTAssertTrue(model.isVisible(.notes))
        let first = model.revealDay
        model.showDay(date(20, 9))
        XCTAssertEqual(model.revealDay?.day, date(20, 9))
        XCTAssertNotEqual(model.revealDay, first, "the same day twice is a new request")
    }

    func testDayTitles() {
        let now = date(21, 15)
        XCTAssertEqual(StudioNoteList.dayTitle(date(21, 0), now: now, calendar: calendar), "Сегодня")
        XCTAssertEqual(StudioNoteList.dayTitle(date(20, 0), now: now, calendar: calendar), "Вчера")
        let older = StudioNoteList.dayTitle(date(10, 0), now: now, calendar: calendar)
        XCTAssertTrue(older.contains("10"), older)
        let lastYear = StudioNoteList.dayTitle(calendar.date(from: DateComponents(year: 2025, month: 3, day: 4))!,
                                               now: now, calendar: calendar)
        XCTAssertTrue(lastYear.contains("2025"), lastYear)
    }

    /// The HUD and the list name a note by one function: a text preview, else «тип · время».
    func testHUDAndListShareOneLabel() {
        let spoken = note("voice.m4a", at: date(20, 9), text: "  Позвонить   в банк\nзавтра  ")
        XCTAssertEqual(spoken.studioTitle, StudioNoteLabel.title(of: spoken))
        XCTAssertEqual(StudioLibraryNote(spoken).studioTitle, spoken.studioTitle)
        XCTAssertTrue(spoken.studioTitle.hasPrefix("Позвонить в банк"), spoken.studioTitle)

        let silent = note("voice2.m4a", at: date(20, 9), text: "No speech detected")
        let time = date(20, 9).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(silent.studioTitle, "Аудиозапись · \(time)")
        XCTAssertEqual(StudioLibraryNote(silent).studioTitle, "Аудиозапись · \(time)")
        XCTAssertEqual(note("p.heic", at: date(20, 9)).studioTitle, "Изображение · \(time)")
        XCTAssertEqual(note("t.md", at: date(20, 9)).studioTitle, "Заметка · \(time)")
        XCTAssertEqual(note("s.pdf", at: date(20, 9)).studioTitle, "Документ · \(time)")

        XCTAssertEqual(spoken.studioKindIcon, StudioNoteLabel.icon(.audio))
        XCTAssertEqual(StudioLibraryNote(spoken).contentKind, .audio)
    }

    // MARK: Preview look

    func testAHeadingLineIsTheBoldHeadOfThePreview() {
        let text = "# Придуманный заголовок\n\nСессия номер один"
        let title = "# Придуманный заголовок Сессия номер один"
        let length = StudioNoteLabel.headingLength(text: text, title: title)
        XCTAssertEqual(length, "# Придуманный заголовок".count)

        let preview = StudioNoteLabel.listPreview(title, headLength: length)
        XCTAssertEqual(String(preview.characters), "Придуманный заголовок Сессия номер один")
        let bold = preview.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(preview[$0.range].characters) }.joined()
        XCTAssertEqual(bold, "Придуманный заголовок")
    }

    func testNoHeadingOrAFallbackLabelHasNoHead() {
        XCTAssertEqual(StudioNoteLabel.headingLength(text: "Просто текст", title: "Просто текст"), 0)
        // An empty heading's note shows the fallback label, which is not its preview.
        XCTAssertEqual(StudioNoteLabel.headingLength(text: "#", title: "Заметка · 14:05"), 0)
        // A hashtag or a mark without a space is text, not a heading.
        XCTAssertEqual(StudioNoteLabel.headingLength(text: "#идея купить", title: "#идея купить"), 0)
        XCTAssertEqual(StudioNoteLabel.headingLength(text: "####### семь", title: "####### семь"), 0)
        // A heading longer than the preview: the cut preview is all head.
        let long = "# " + String(repeating: "слово ", count: 40)
        let note = Note(id: UUID(), index: 0, fileURL: URL(fileURLWithPath: "/tmp/x.md"), fileCreated: Date(),
                        start: 0, end: 0, text: long, isFailed: false, hasRaw: false)
        let title = StudioNoteLabel.title(of: note)
        XCTAssertEqual(StudioNoteLabel.headingLength(text: long, title: title), title.count - 1)
        let cutPreview = StudioNoteLabel.listPreview(title, headLength: title.count - 1)
        let shown = String(cutPreview.characters)
        XCTAssertTrue(shown.hasSuffix("…"))
        XCTAssertFalse(shown.hasSuffix(" …"))
    }

    func testPairedBoldMarksBoldTheirWordsAndAnUnpairedOneStays() {
        let paired = StudioNoteLabel.listPreview("Правило: **сначала важное**, потом шаг", headLength: 0)
        XCTAssertEqual(String(paired.characters), "Правило: сначала важное, потом шаг")
        let bold = paired.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(paired[$0.range].characters) }
        XCTAssertEqual(bold, ["сначала важное"])

        let cut = StudioNoteLabel.listPreview("Правило: **сначала важное…", headLength: 0)
        XCTAssertEqual(String(cut.characters), "Правило: **сначала важное…")
    }

    func testOpenNoteDeviceMarkFollowsTheOrigin() {
        XCTAssertEqual(StudioNotePanel.deviceSymbol(origin: "iPhone · iPhone17,1 · AirPods Pro"), "iphone")
        XCTAssertEqual(StudioNotePanel.deviceSymbol(origin: "macOS · Придуманный Mac"), "laptopcomputer")
        XCTAssertEqual(StudioNotePanel.deviceSymbol(origin: "MacBook Air Microphone"), "laptopcomputer")
        XCTAssertEqual(StudioNotePanel.deviceSymbol(origin: "AirPods Pro"), "headphones")
        XCTAssertEqual(StudioNotePanel.deviceSymbol(origin: "Внешний микрофон"), "info.circle")
    }
}
