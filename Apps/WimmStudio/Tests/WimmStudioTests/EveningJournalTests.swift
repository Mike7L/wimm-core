import AppKit
import SwiftUI
import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class EveningJournalTests: XCTestCase {
    /// The evening's notes on disk.
    private func eveningNotes() throws -> [URL] {
        let folder = FileStore.recordingsDirectory()
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".md") }
            .map { folder.appendingPathComponent($0) }
    }

    func testANewSectionFindsItsPlace() {
        var document = EveningJournal.Document(title: "Вечер, 1 ноября", sections: [])
        document.setBody("мысль", of: EveningJournal.thoughtsHeading)
        document.setBody("ответ", of: "Что удивило?")
        document.setBody("- 16:35 — запись\n", of: EveningJournal.digestHeading)
        XCTAssertEqual(document.sections.map(\.heading), ["День", "Что удивило?", "Мысли"])
        XCTAssertEqual(document.body(of: "День"), "- 16:35 — запись")
    }

    func testADigestLineNamesItsSidecars() {
        XCTAssertEqual(
            EveningJournal.linkedMetadataNames(in: "- 14:32 — [2 фото](Wimm_P1.meta.json) [·](Wimm%20P2.meta.json): Доска"),
            ["Wimm_P1.meta.json", "Wimm P2.meta.json"])
    }

    func testExifDateUsesOffsetWhenPresent() {
        let withOffset = EveningPhotos.exifDate("2026:11:01 14:32:10", offset: "+01:00")
        XCTAssertEqual(withOffset, ISO8601DateFormatter().date(from: "2026-11-01T13:32:10Z"))
        XCTAssertNotNil(EveningPhotos.exifDate("2026:11:01 14:32:10", offset: nil))
        XCTAssertNil(EveningPhotos.exifDate("garbage", offset: nil))
    }

    @MainActor
    func testAnEveningIsWrittenAndFoundAgain() async throws {
        _ = try openTestLibrary()
        let model = try EveningModel()
        XCTAssertNil(model.file)
        model.setBody("ответ", of: model.prompts[0])
        await model.saveNow()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try eveningNotes().map(\.lastPathComponent), [try XCTUnwrap(model.file).lastPathComponent])

        let reopened = try EveningModel()
        XCTAssertEqual(reopened.file, model.file)
        XCTAssertEqual(reopened.document, model.document)
        XCTAssertEqual(reopened.prompts, model.prompts)
    }

    /// One note = one media (2026-11-09): a spoken answer is its own audio
    /// note; the evening note holds the question and links to the answer.
    @MainActor
    func testSpokenAnswerIsItsOwnNote() async throws {
        let library = try openTestLibrary()
        let model = try EveningModel()
        let isReady = await model.ensureFile()
        XCTAssertTrue(isReady)
        let audio = try EveningVoiceRecorder.newAudioURL()
        try Data("aac".utf8).write(to: audio)
        XCTAssertEqual(audio.deletingLastPathComponent().path, library.path)

        model.attachAnswer(audio: audio, text: " ответ ", prompt: model.prompts[0])
        XCTAssertNil(model.errorMessage)
        let name = FileStore.metadataURL(forRecordingURL: audio).lastPathComponent
        XCTAssertEqual(model.body(of: model.prompts[0]), "ответ ([голос](\(name)))")
        XCTAssertEqual(model.answerAudio.map(\.url), [audio])
        XCTAssertEqual(model.answerAudio.map(\.prompt), [model.prompts[0]])
        await model.saveNow()
        XCTAssertEqual(try EveningModel().answerAudio.map(\.url), [audio])
    }

    /// The core is gone: the words heard are nowhere else yet.
    @MainActor
    func testAnAnswerThatCouldNotBeSignedKeepsItsWords() throws {
        let library = try openTestLibrary()
        let model = try EveningModel()
        model.setBody("написано", of: model.prompts[0])
        RustCore.current = nil
        model.attachAnswer(audio: library.appendingPathComponent("Wimm_a.aac"), text: "сказано", prompt: model.prompts[0])
        XCTAssertEqual(model.body(of: model.prompts[0]), "написано\n\nсказано ([голос](Wimm_a.meta.json))")
        XCTAssertNotNil(model.errorMessage)
    }

    /// Another Mac's note of this evening arrived after the window opened: it is continued, and nothing that was
    /// written on either side is lost.
    @MainActor
    func testANoteFromAnotherMacIsContinued() async throws {
        _ = try openTestLibrary()
        let model = try EveningModel(), other = try EveningModel()
        let (first, second) = (model.prompts[0], model.prompts[1])
        other.setBody("оттуда", of: first)
        other.setBody("- 10:00 — своё\n- 12:00 — общее", of: EveningJournal.digestHeading)
        other.setBody("одна мысль", of: EveningJournal.thoughtsHeading)
        await other.saveNow()

        model.setBody("отсюда", of: first)
        model.setBody("второй", of: second)
        model.setBody("- 12:00 — общее\n- 15:00 — моё", of: EveningJournal.digestHeading)
        model.setBody("одна мысль", of: EveningJournal.thoughtsHeading)
        await model.saveNow()

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.file, other.file)
        XCTAssertEqual(try eveningNotes().count, 1)
        let saved = try EveningModel()
        XCTAssertEqual(saved.body(of: first), "оттуда\n\nотсюда")
        XCTAssertEqual(saved.body(of: second), "второй")
        XCTAssertEqual(saved.digestBody, "- 10:00 — своё\n- 12:00 — общее\n- 15:00 — моё")
        XCTAssertEqual(saved.body(of: EveningJournal.thoughtsHeading), "одна мысль")
    }

    @MainActor
    func testANoteFromAnotherMacIsFoundWhenTheLibraryChanges() async throws {
        _ = try openTestLibrary()
        let model = try EveningModel(), other = try EveningModel()
        other.setBody("оттуда", of: other.prompts[0])
        await other.saveNow()
        model.update(notes: [])
        for _ in 0..<300 where model.file == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.file, other.file)
        XCTAssertEqual(model.body(of: model.prompts[0]), "оттуда")
    }

    /// A note that cannot be read may be this evening's: no window without it, and no second note beside it.
    @MainActor
    func testAnUnreadableNoteIsNotTakenForNone() async throws {
        let library = try openTestLibrary()
        let model = try EveningModel()
        let file = library.appendingPathComponent(RecordingIdentity(createdAt: Date()).fileName(extension: "md"))
        try Data("# Вечер\n".utf8).write(to: file)
        try Data("{".utf8).write(to: FileStore.metadataURL(forRecordingURL: file))

        XCTAssertThrowsError(try EveningModel())
        model.setBody("ответ", of: model.prompts[0])
        let isSaved = await model.saveNow()
        XCTAssertFalse(isSaved)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.file)
        XCTAssertEqual(model.body(of: model.prompts[0]), "ответ")
        XCTAssertEqual(try eveningNotes().map(\.lastPathComponent), [file.lastPathComponent])
    }

    @MainActor
    func testAnEditedDigestOffersWhatItLacks() throws {
        let library = try openTestLibrary()
        let model = try EveningModel()
        func note(_ minutes: Double, _ title: String) -> StudioLibraryNote {
            let date = model.interval.start.addingTimeInterval(minutes * 60)
            return StudioLibraryNote.sample(library.appendingPathComponent("Wimm_test_\(title).m4a").path, at: date, preview: title)
        }
        model.update(notes: [note(60, "a")])
        XCTAssertTrue(model.isDigestUntouched)
        let made = model.digestBody
        model.setBody(made + "\nсвоё", of: EveningJournal.digestHeading)
        model.update(notes: [note(60, "a"), note(120, "b")])
        XCTAssertEqual(model.digestBody, made + "\nсвоё")
        XCTAssertEqual(model.missingLines.count, 1)
        model.addMissingLines()
        XCTAssertTrue(model.digestBody.hasPrefix(made + "\nсвоё\n"))
        XCTAssertEqual(model.missingLines, [])
        // An emptied digest stays empty under the user's hands.
        model.setBody("", of: EveningJournal.digestHeading)
        XCTAssertEqual(model.digestBody, "")
        model.rebuildDigest()
        XCTAssertEqual(model.digestBody.components(separatedBy: "\n").count, 2)
        XCTAssertTrue(model.isDigestUntouched)
    }

    func testWizardWalkSkipsPhotosWhenThereAreNone() {
        XCTAssertEqual(EveningStep.walk(hasPhotos: false, promptCount: 2),
                       [.day, .prompt(0), .prompt(1), .thoughts, .done])
        XCTAssertEqual(EveningStep.walk(hasPhotos: true, promptCount: 2)[1], .photos)
    }

    func testWizardGreetingCountsInRussian() {
        func note(_ hour: Int, _ minute: Int) -> EveningJournal.DayNote {
            EveningJournal.DayNote(date: Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!, title: "x", kind: .voice, metadataName: "m", minutes: 1)
        }
        XCTAssertEqual(EveningWizardView.greeting([]), "Привет. Сегодня записей не было.")
        XCTAssertTrue(EveningWizardView.greeting([note(16, 6)]).hasPrefix("Привет. Сегодня у тебя одна запись, в "))
        XCTAssertTrue(EveningWizardView.greeting([note(16, 6), note(16, 41)]).contains("2 записи, с "))
        XCTAssertEqual(EveningWizardView.plural(5, "запись", "записи", "записей"), "записей")
        XCTAssertEqual(EveningWizardView.plural(21, "запись", "записи", "записей"), "запись")
        XCTAssertEqual(EveningWizardView.plural(12, "запись", "записи", "записей"), "записей")
    }

    @MainActor
    func testOpeningAndLeavingWritesNoNote() async throws {
        _ = try openTestLibrary()
        let model = try EveningModel(day: "2026-11-01")
        await model.saveNow()
        XCTAssertNil(model.file, "an untouched evening must leave nothing behind")
        XCTAssertEqual(try eveningNotes(), [])
    }

    /// Renders the conversation's steps over a fake day; `WIMM_SNAPSHOT_DIR` keeps the PNGs.
    @MainActor
    func testEveningWizardRenders() async throws {
        let directory = try openTestLibrary()
        let model = try EveningModel()
        let start = Calendar.current.startOfDay(for: model.interval.start)
        let titles = [(16, 6, "Сидим с Алиной в кафе, обсуждаем выходные"), (16, 12, "Идея: вечерний журнал как разговор"),
                      (16, 20, "Wimm Studio: HUD-остров по наведению"), (16, 33, "Тяжёлый разговор"),
                      (16, 41, "Надо проверить синхронизацию с телефоном, а потом")]
        let notes = titles.map { hour, minute, title in
            let date = Calendar.current.date(byAdding: .minute, value: hour * 60 + minute, to: start)!
            return StudioLibraryNote.sample(directory.appendingPathComponent("Wimm_test_\(hour)\(minute).m4a").path, at: date, preview: title)
        }
        model.update(notes: notes)
        XCTAssertEqual(model.dayNotes.count, 5)

        func render(_ step: EveningStep, _ name: String) async throws {
            let view = EveningWizardView(model: model, recentNotes: RecentNotes(), capture: CaptureSession(),
                                         recorder: EveningVoiceRecorder(), photos: EveningPhotos(),
                                         onOpenNote: { _ in }, onFilesAdded: { _ in }, onWholeNote: {}, onClose: {},
                                         initialStep: step)
            let hosting = NSHostingView(rootView: view)
            hosting.appearance = NSAppearance(named: .aqua)
            hosting.frame = NSRect(x: 0, y: 0, width: 860, height: 640)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.orderOut(nil) }
            window.contentView = hosting
            window.orderFrontRegardless()
            for _ in 0..<6 { try await Task.sleep(nanoseconds: 100_000_000) }
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 15_000, "evening wizard step \(name) rendered blank")
            if let dir = ProcessInfo.processInfo.environment["WIMM_SNAPSHOT_DIR"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("studio-evening-\(name).png"))
            }
        }

        try await render(.day, "1-day")
        model.setBody("Разговор с Алиной. Кажется, мы наконец услышали друг друга.", of: model.prompts[0])
        try await render(.prompt(0), "3-question")
        try await render(.thoughts, "5-thoughts")
        await model.closeDay()
        XCTAssertNotNil(model.closedAt)
        try await render(.done, "6-done")
    }

    /// The phone's text arrived while the window was open: the screen wins, the other text is kept.
    @MainActor
    func testSavingOverATextFromAnotherDeviceKeepsIt() async throws {
        _ = try openTestLibrary()
        let model = try EveningModel()
        model.setBody("с экрана", of: EveningJournal.thoughtsHeading)
        await model.saveNow()
        let file = try XCTUnwrap(model.file), phone = "# Вечер\n\n## Мысли\n\nс телефона\n"
        try Data(phone.utf8).write(to: file, options: .atomic)
        model.setBody("с экрана, дальше", of: EveningJournal.thoughtsHeading)
        await model.saveNow()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try EveningModel().body(of: EveningJournal.thoughtsHeading), "с экрана, дальше")
        let versions = await NoteVersionStore().versions(for: file)
        XCTAssertTrue(versions.map(\.text).contains(phone))
    }
}
