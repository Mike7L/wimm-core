import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

@MainActor
final class StudioTimelineTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.firstWeekday = 2
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, month: Int = 11) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    private func entry(_ name: String, at date: Date, text: String = "") -> StudioLibraryNote {
        let file = URL(fileURLWithPath: "/tmp/studio-timeline/\(name)")
        return StudioLibraryNote(Note(id: UUID(), index: 0, fileURL: file, fileCreated: date, start: 0, end: 0,
                                      text: text, isFailed: false,
                                      metadataURL: FileStore.metadataURL(forRecordingURL: file), hasRaw: false))
    }

    private func panels() -> StudioWindowModel {
        let name = "StudioTimelineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return StudioWindowModel(defaults: defaults)
    }

    func testDayZoomIsAColumnOfDaysNewestFirstWithSegmentsByKind() {
        // `RecentNotes.allNotes` order: oldest first.
        let notes = [
            entry("a.m4a", at: date(19, 9)),
            entry("b.txt", at: date(20, 8), text: "текст"),
            entry("c.png", at: date(20, 23)),
        ]
        let timeline = StudioTimeline(notes: notes, zoom: .day, calendar: calendar)
        XCTAssertEqual(timeline.buckets.map(\.start), [date(20, 0), date(19, 0)])
        XCTAssertEqual(timeline.buckets[0].segments.map(\.kind), [.text, .image])
        XCTAssertEqual(timeline.buckets.map(\.section), [date(1, 0), date(1, 0)], "days sit under their month")
    }

    func testClickOnADayScrollsTheNoteListToIt() {
        let notes = [entry("a.m4a", at: date(19, 9)), entry("b.txt", at: date(20, 8))]
        let timeline = StudioTimeline(notes: notes, zoom: .day, calendar: calendar)
        let model = panels()
        model.setVisible(.notes, false)

        model.show(timeline.buckets[1])

        XCTAssertTrue(model.isVisible(.notes))
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(model.revealDay.flatMap { list.day(nearest: $0.day, calendar: calendar)?.start }, date(19, 0))
    }

    func testClickOnAWeekShowsItsNewestDayNotTheDayBeforeTheWeek() {
        // Week of Mon 16 – Sun 22 November: no note on Monday.
        let notes = [
            entry("old.m4a", at: date(13, 10)),
            entry("tue.m4a", at: date(17, 10)),
            entry("thu.txt", at: date(19, 22)),
        ]
        let timeline = StudioTimeline(notes: notes, zoom: .week, calendar: calendar)
        let week = try! XCTUnwrap(timeline.buckets.first)
        XCTAssertEqual(week.start, date(16, 0))
        XCTAssertEqual(week.revealDate, date(19, 22))

        let model = panels()
        model.show(week)
        let list = StudioNoteList(notes: notes, filter: .all, calendar: calendar)
        XCTAssertEqual(model.revealDay.flatMap { list.day(nearest: $0.day, calendar: calendar)?.start }, date(19, 0))
    }

    func testClickOnASegmentOpensItsNote() {
        let notes = [entry("a.m4a", at: date(19, 9)), entry("b.txt", at: date(19, 10))]
        let timeline = StudioTimeline(notes: notes, zoom: .day, calendar: calendar)
        let segment = try! XCTUnwrap(timeline.buckets.first?.segments.last)
        let model = panels()

        model.open(segment.note)

        XCTAssertEqual(model.selectedNoteID, notes[1].id)
        XCTAssertTrue(model.isVisible(.notes))
    }

    func testDurationLabel() {
        XCTAssertEqual(StudioTimeline.durationLabel(0.2), "< 1 мин")
        XCTAssertEqual(StudioTimeline.durationLabel(38), "38 мин")
        XCTAssertEqual(StudioTimeline.durationLabel(60), "1 ч")
        XCTAssertEqual(StudioTimeline.durationLabel(70.4), "1 ч 10")
        XCTAssertEqual(StudioTimeline.durationLabel(612), "10 ч")
    }
}
