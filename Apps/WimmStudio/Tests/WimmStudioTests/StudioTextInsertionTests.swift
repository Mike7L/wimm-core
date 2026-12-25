import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioTextInsertionTests: XCTestCase {
    private func pick(capturing: Bool, live: String, stored: String?, newest: String? = "newest") -> String? {
        StudioTextInsertion.text(isCapturing: capturing, live: live, stored: stored, newest: newest)
    }

    func testRunningRecordingInsertsItsLiveText() {
        XCTAssertEqual(pick(capturing: true, live: " live ", stored: "local"), "live")
    }

    func testStoppedRecordingPrefersTheStoredRunOverTheLiveTextStillOnScreen() {
        XCTAssertEqual(pick(capturing: false, live: "live", stored: " local run "), "local run")
    }

    func testStoppedRecordingFallsBackToLiveTextUntilAUsableRunExists() {
        XCTAssertEqual(pick(capturing: false, live: "live", stored: nil), "live")
        XCTAssertEqual(pick(capturing: false, live: "live", stored: "  "), "live")
    }

    func testNoLiveTextInsertsTheNewestNote() {
        XCTAssertEqual(pick(capturing: false, live: "", stored: nil), "newest")
        XCTAssertNil(pick(capturing: false, live: " ", stored: nil, newest: nil))
    }

    func testStoppedRecordingTextYieldsToANoteMadeLater() {
        let stopped = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(StudioTextInsertion.stoppedRecordingIsNewest(stoppedAt: stopped, newestNoteAt: stopped))
        XCTAssertTrue(StudioTextInsertion.stoppedRecordingIsNewest(stoppedAt: stopped, newestNoteAt: stopped.addingTimeInterval(-60)))
        XCTAssertFalse(StudioTextInsertion.stoppedRecordingIsNewest(stoppedAt: stopped, newestNoteAt: stopped.addingTimeInterval(3_600)))
        XCTAssertTrue(StudioTextInsertion.stoppedRecordingIsNewest(stoppedAt: nil, newestNoteAt: stopped))
        XCTAssertTrue(StudioTextInsertion.stoppedRecordingIsNewest(stoppedAt: stopped, newestNoteAt: nil))
    }

    func testChromiumAndElectronAppsGetPasteInsteadOfAccessibilityWrite() {
        XCTAssertTrue(StudioTextInsertion.pastesOnly(frameworkNames: ["Mantle.framework", "Electron Framework.framework"]))
        XCTAssertTrue(StudioTextInsertion.pastesOnly(frameworkNames: ["Google Chrome Framework.framework"]))
        XCTAssertTrue(StudioTextInsertion.pastesOnly(frameworkNames: ["Chromium Embedded Framework.framework"]))
        XCTAssertFalse(StudioTextInsertion.pastesOnly(frameworkNames: ["Sparkle.framework", "Mantle.framework"]))
        XCTAssertFalse(StudioTextInsertion.pastesOnly(frameworkNames: []))
    }

    func testAudioNoteSaysWhichTranscriptItsTextIs() throws {
        func label(_ name: String, _ transcript: String?, isInsertable: Bool = true) throws -> String? {
            try LibraryNote.sample(name, ["transcript": transcript as Any? ?? NSNull(), "is_insertable": isInsertable]).studioTranscriptLabel
        }
        XCTAssertEqual(try label("a.m4a", "live"), "живой текст")
        XCTAssertEqual(try label("a.m4a", "local"), "локальная")
        XCTAssertEqual(try label("a.m4a", "cloud"), "облачная")
        XCTAssertNil(try label("a.m4a", "other"))
        XCTAssertNil(try label("a.m4a", "live", isInsertable: false))
        XCTAssertNil(try label("a.txt", nil))
    }

    func testInsertsTheShownTextOnlyWhereThereIsOne() throws {
        let note = try LibraryNote.sample("a.m4a", ["state": "text", "shown": "refined", "text": "сырой", "refined": "  правка\n", "is_insertable": true])
        XCTAssertEqual(note.insertableText, "правка")
        XCTAssertNil(try LibraryNote.sample("a.m4a", ["state": "no_speech"]).insertableText)
    }

    func testAClosedNoteWaitsForItsFileRunOrTheVerdictOfSilence() async throws {
        let library = try openTestLibrary()
        let file = library.appendingPathComponent("Wimm_2026-06-01_10-00-00.m4a")
        try Data("invented".utf8).write(to: file)
        func landed(_ run: [String: Any]) async throws -> (text: String?, landed: Bool) {
            try putSidecar(["transcription": run], for: file)
            return await StudioTextInsertion.awaitLocalRun(of: file, timeout: 0)
        }
        let live = try await landed(["transcript": "live", "localTranscript": "live", "speechStatus": "speech"])
        XCTAssertFalse(live.landed)
        let local = try await landed(["transcript": "local", "localTranscript": "live", "provider": "parakeet"])
        XCTAssertTrue(local.landed)
        XCTAssertEqual(local.text, "local")
        let silent = try await landed(["transcript": "live", "localTranscript": "live",
                                       "speechStatus": TranscriptionSpeechStatus.noSpeech.rawValue])
        XCTAssertTrue(silent.landed)
        XCTAssertNil(silent.text)
        try FileManager.default.removeItem(at: file)
        let gone = await StudioTextInsertion.awaitLocalRun(of: file, timeout: 0)
        XCTAssertFalse(gone.landed)
    }

    func testReceiptNamesWhereTheInsertedTextCameFrom() {
        func line(closed: Bool, landed: Bool, live: Bool, reached: Bool = true) -> String {
            StudioTextInsertion.receipt(closedNote: closed, localLanded: landed, hadLive: live, reachedApp: reached)
        }
        XCTAssertEqual(line(closed: true, landed: true, live: true), "Вставлено: локальная расшифровка")
        XCTAssertEqual(line(closed: true, landed: false, live: true), "Вставлено: живой текст (локальная не успела)")
        XCTAssertEqual(line(closed: false, landed: false, live: false), "Вставлено: предыдущая заметка")
        XCTAssertEqual(line(closed: false, landed: false, live: true, reached: false), "В буфере: текст записи — нажмите ⌘V")
    }
}
