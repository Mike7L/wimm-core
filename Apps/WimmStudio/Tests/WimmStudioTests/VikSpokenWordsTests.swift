import AppKit
import SwiftUI
import XCTest
@testable import WimmStudio

final class VikSpokenWordsTests: XCTestCase {
    func testWindowIsTheWordInTheAirWithItsNeighbours() {
        var words = VikSpokenWords()
        XCTAssertEqual(words.add("Начни с двух клиентов."), 0)
        XCTAssertEqual(words.window(line: 0, fraction: 0),
                       .init(previous: nil, current: "Начни", next: "с", progress: 0.25))
        XCTAssertEqual(words.window(line: 0, fraction: 1)?.current, "клиентов.")
        XCTAssertNil(words.window(line: 0, fraction: 1)?.next)
        XCTAssertEqual(words.add("Это первый шаг."), 1)
        // Neighbours cross the sentence boundary; progress counts every queued word.
        XCTAssertEqual(words.window(line: 0, fraction: 1),
                       .init(previous: "двух", current: "клиентов.", next: "Это", progress: 4.0 / 7))
        XCTAssertEqual(words.window(line: 1, fraction: 0)?.previous, "клиентов.")
        XCTAssertNil(words.window(line: 2, fraction: 0))
    }

    func testLongWordsAndPausesTakeMoreOfTheSentence() {
        var words = VikSpokenWords()
        words.add("Я, конечно, переформулирую и всё")
        // «Я,» is one letter and a comma; «переформулирую» is the long middle of the line.
        XCTAssertEqual(words.window(line: 0, fraction: 0.05)?.current, "Я,")
        XCTAssertEqual(words.window(line: 0, fraction: 0.6)?.current, "переформулирую")
        XCTAssertEqual(words.window(line: 0, fraction: 0.99)?.current, "всё")
        XCTAssertGreaterThan(VikSpokenWords.weight("2026"), VikSpokenWords.weight("году"))
        XCTAssertGreaterThan(VikSpokenWords.weight("да."), VikSpokenWords.weight("да,"))
    }

    func testDashStaysWithTheWordBeforeItAndEmptyLinesHaveNoWords() {
        var words = VikSpokenWords()
        words.add("Запись — это\nзаметка")
        XCTAssertEqual(words.window(line: 0, fraction: 0)?.current, "Запись —")
        XCTAssertEqual(words.window(line: 0, fraction: 0)?.next, "это")
        words.add("   ")
        XCTAssertNil(words.window(line: 1, fraction: 0.5))
        XCTAssertNil(words.window(line: 1, utf16Offset: 0))
    }

    func testSystemVoiceOffsetsFindTheWord() {
        var words = VikSpokenWords()
        let line = "Привет,  я Алёна 🙂 здесь"
        words.add(line)
        func offset(of word: String) -> Int { (line as NSString).range(of: word).location }
        XCTAssertEqual(words.window(line: 0, utf16Offset: 0)?.current, "Привет,")
        XCTAssertEqual(words.window(line: 0, utf16Offset: offset(of: "я"))?.current, "я")
        XCTAssertEqual(words.window(line: 0, utf16Offset: offset(of: "Алёна") + 2)?.current, "Алёна 🙂")
        XCTAssertEqual(words.window(line: 0, utf16Offset: offset(of: "здесь"))?.current, "здесь")
    }

    func testFocusLetterSitsLeftOfTheMiddleAndSkipsQuotes() {
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "я"), 0)
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "лица,"), 1)
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "первого"), 2) // the «р», as in the user's picture
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "переформулирую"), 4)
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "«Алёна»"), 2)
        XCTAssertEqual(VikSpokenWords.focusIndex(of: "—"), 0)
        XCTAssertTrue(VikSpokenWords.focusParts(of: "первого") == ("пе", "р", "вого"))
        XCTAssertTrue(VikSpokenWords.focusParts(of: "") == ("", "", ""))
    }

    func testVoicedRangeLeavesOutQuietEnds() {
        XCTAssertEqual(VikSpokenWords.voicedRange(of: [0, 0.001, 0.2, -0.3, 0, 0.05, 0.002, 0]), 2..<6)
        XCTAssertEqual(VikSpokenWords.voicedRange(of: [0, 0, 0]), 0..<3)
        XCTAssertEqual(VikSpokenWords.voicedRange(of: []), 0..<0)
    }

    @MainActor
    func testBannerKeepsOneSizeForEveryWordAndRendersTheLine() async throws {
        let banner = StudioSaveConfirmation()
        defer { banner.setStatus(nil); banner.dismiss() }
        func line(_ previous: String?, _ current: String, _ next: String?, _ progress: Double) -> StudioSaveConfirmation.Line {
            .init(message: "Алёна: …", systemImage: "speaker.wave.2.fill",
                  words: .init(previous: previous, current: current, next: next, progress: progress))
        }
        banner.setStatus(line("от", "первого", "лица,", 0.15))
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "studio.saveConfirmation" && $0.isVisible
        })
        let frame = panel.frame
        XCTAssertGreaterThan(frame.width, StudioSaveConfirmation.SpokenWordsView.width)
        banner.setStatus(line("достопримечательностями", "я", "переформулирую,", 0.8))
        XCTAssertEqual(panel.frame, frame, "the banner must not jump from word to word")
        banner.setStatus(line(nil, "Да.", nil, 1))
        XCTAssertEqual(panel.frame, frame)

        guard let dir = ProcessInfo.processInfo.environment["WIMM_SNAPSHOT_DIR"] else { return }
        for (name, words) in [("first", line("от", "первого", "лица,", 0.15)),
                              ("long", line("достопримечательностями", "я", "переформулирую,", 0.8)),
                              ("alone", line(nil, "Да.", nil, 1))] {
            banner.setStatus(words)
            try await Task.sleep(for: .milliseconds(150))
            let view = try XCTUnwrap(panel.contentView)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("alyona-words-\(name).png"))
        }
    }
}
