import XCTest
import WimmSecretary
@testable import WimmStudio

/// The pass line's words and what each number opens.
final class SecretaryPassStripTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func digest(accepted: Bool = true, changed: Int = 0, added: Int = 0,
                        leftOut: [SecretaryPassDigest.Source] = [], unfinished: [SecretaryPassDigest.Source] = [],
                        returned: [SecretaryPassDigest.Source] = [], questions: [Int] = [],
                        dates: ClosedRange<Date>? = nil) -> SecretaryPassDigest {
        SecretaryPassDigest(accepted: accepted, sourceCount: 31, changed: changed, added: added, used: [],
                            leftOut: leftOut, unfinished: unfinished, returned: returned, questions: questions, noteDates: dates)
    }

    private func run(_ digest: SecretaryPassDigest) -> SecretaryRunSummary {
        SecretaryRunSummary(id: "20261121-231206-aaaa", directory: URL(fileURLWithPath: "/tmp/run"), record: nil, edits: nil, digest: digest)
    }

    func testBriefNamesOnlyWhatThePassDid() {
        let source = SecretaryPassDigest.Source(id: "S1", file: "/library/a.m4a", reason: nil)
        XCTAssertEqual(SecretaryPassText.brief(digest(changed: 2, added: 9, leftOut: [source, source], questions: [58])),
                       "вопросы 1 · изменено 2 · добавлено 9 · не вошло 2")
        XCTAssertEqual(SecretaryPassText.brief(digest()), "ничего не записано")
        XCTAssertEqual(SecretaryPassText.brief(digest(accepted: false, returned: [source])), "ответ отклонён")
    }

    func testReturnedIsShownOnlyWhenSomethingCameBack() {
        let source = SecretaryPassDigest.Source(id: "S1", file: "/library/a.m4a", reason: nil)
        XCTAssertFalse(SecretaryPassPart.shown(for: digest()).contains(.returned))
        XCTAssertEqual(SecretaryPassPart.shown(for: digest(returned: [source])).last, .returned)
    }

    func testNoteDatesAreOneDayARangeOrCarryTheYear() {
        let now = date(2026, 11, 22)
        let oneDay = SecretaryPassText.range(date(2026, 11, 21)...date(2026, 11, 21), now: now, calendar: calendar)
        XCTAssertFalse(oneDay.contains("–"))
        XCTAssertFalse(oneDay.contains("2026"))
        let range = SecretaryPassText.range(date(2026, 11, 20)...date(2026, 11, 21), now: now, calendar: calendar)
        XCTAssertTrue(range.hasPrefix("20") && range.contains(" – 21"), range)
        XCTAssertTrue(SecretaryPassText.range(date(2024, 3, 1)...date(2024, 3, 1), now: now, calendar: calendar).contains("2024"))
        XCTAssertTrue(SecretaryPassText.notes(digest(), now: now, calendar: calendar) == "заметок 31")
    }

    func testANoteNumberOpensItsNotesWithTheSecretarysReasons() throws {
        let leftOut = [SecretaryPassDigest.Source(id: "S3", file: "/library/Wimm_2026-11-19_08-00-00.m4a", reason: "повтор записи"),
                       SecretaryPassDigest.Source(id: "S7", file: "/library/import.pdf", reason: nil)]
        let digest = digest(added: 1, leftOut: leftOut, questions: [58])
        let selection = try XCTUnwrap(SecretaryPassText.selection(.leftOut, of: run(digest), digest: digest))
        XCTAssertEqual(selection.lines, ["Wimm_2026-11-19_08-00-00.m4a": "повтор записи", "import.pdf": ""])
        XCTAssertTrue(selection.title.hasSuffix("· не вошло"))
        XCTAssertNil(SecretaryPassText.selection(.unfinished, of: run(digest), digest: digest), "nothing behind a zero")
        XCTAssertNil(SecretaryPassText.selection(.added, of: run(digest), digest: digest), "document text is not a note list")
        XCTAssertNil(SecretaryPassText.selection(.questions, of: run(digest), digest: digest))
    }
}
