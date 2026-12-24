import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class NoteBodyTests: XCTestCase {
    private var base: URL!
    private var directory: URL { base.appendingPathComponent("Recordings") }

    override func setUpWithError() throws {
        // Swift and Rust must take the same lock whatever the spelling of a letter.
        base = FileManager.default.temporaryDirectory.appendingPathComponent("мой ёж \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: base)
    }

    private func note(_ name: String = "note.md", text: String? = nil, sidecar: [String: Any]? = nil) throws -> URL {
        let file = directory.appendingPathComponent(name)
        if let text { try Data(text.utf8).write(to: file) }
        if let sidecar {
            try JSONSerialization.data(withJSONObject: sidecar).write(to: FileStore.metadataURL(forRecordingURL: file))
        }
        return file
    }

    private func core() throws -> RustCore { try XCTUnwrap(RustCore(builtCoreFunctions(), base: base)) }

    private func sidecar(_ file: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func card(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(sidecar(file)["noteCard"] as? [String: Any])
    }

    private func text(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }

    /// Notes of the phone relay and the Mac have none of the recorder's keys.
    func testANoteMadeElsewhereShowsItsFileAndIsEditedFromIt() throws {
        let core = try core()
        let file = try note(text: "Старый текст\n", sidecar: ["syncId": "keep", "origin": ["platform": "macos"]])
        let body = NoteBody.load(file)
        XCTAssertEqual(body.text, "Старый текст")
        XCTAssertTrue(body.isEditable)

        let saved = try body.saving("Старый текст и новый", title: "Имя", with: core)
        XCTAssertEqual(try text(file), "Старый текст и новый")
        XCTAssertEqual(try card(file)["refined_text"] as? String, "Старый текст и новый")
        XCTAssertEqual(try card(file)["title"] as? String, "Имя")
        XCTAssertEqual(try sidecar(file)["syncId"] as? String, "keep")
        XCTAssertNil(try sidecar(file)["transcription"])
        XCTAssertEqual(NoteBody.load(file), saved)

        _ = try saved.saving("Ещё", title: "Ещё", with: core)
        XCTAssertEqual(try text(file), "Ещё")
    }

    func testALongSharedFileIsShownWholeAndNotCut() throws {
        let core = try core()
        let long = String(repeating: "слово ", count: 5_000) + "конец"
        let copy = String(long.prefix(20_000))
        let file = try note(text: long, sidecar: ["transcription": copy, "noteCard": ["refined_text": copy, "refined_edited_at": NSNull()]])
        let body = NoteBody.load(file)
        XCTAssertEqual(body.text, long)
        _ = try body.saving(long + "!", title: "", with: core)
        XCTAssertEqual(try text(file), long + "!")
        XCTAssertEqual(try sidecar(file)["transcription"] as? String, long + "!")
    }

    /// Studio's edits are in the card alone; the file stays the original.
    func testAnEditOfACardThatDiffersFromTheFileLeavesTheFile() throws {
        let core = try core()
        let file = try note(text: "Черновик", sidecar: ["transcription": "Черновик", "noteCard": [
            "refined_text": "Правка", "refined_edited_at": 800_000_000.0, "title": "Т", "is_draft": true, "futureField": 42]])
        let body = NoteBody.load(file)
        XCTAssertEqual(body.text, "Правка")
        XCTAssertEqual(body.source, "Черновик")
        let saved = try body.saving("Правка 2", title: "Правка 2", with: core)
        XCTAssertEqual(try text(file), "Черновик")
        XCTAssertEqual(try sidecar(file)["transcription"] as? String, "Черновик")
        XCTAssertEqual(try card(file)["refined_text"] as? String, "Правка 2")
        XCTAssertEqual(try card(file)["is_draft"] as? Bool, true)
        XCTAssertEqual(try card(file)["futureField"] as? Int, 42)
        XCTAssertEqual(NoteBody.load(file), saved)
    }

    func testAFileThatCannotBeReadIsNotEdited() throws {
        let core = try core()
        let file = try note()
        try Data([0xD0, 0x20, 0xFF]).write(to: file)
        let body = NoteBody.load(file)
        XCTAssertFalse(body.isEditable)
        XCTAssertThrowsError(try body.saving("новое", title: "", with: core))
        XCTAssertEqual(try Data(contentsOf: file), Data([0xD0, 0x20, 0xFF]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path))
    }

    func testAnEditRefusesWhatChangedMeanwhile() throws {
        let core = try core()
        let file = try note(text: "Один", sidecar: [:])
        let body = NoteBody.load(file)
        try Data("Другой".utf8).write(to: file)
        XCTAssertThrowsError(try body.saving("Мой", title: "", with: core))
        XCTAssertEqual(try text(file), "Другой")

        let other = NoteBody.load(file)
        _ = try NoteBody.load(file).saving("Из Studio", title: "", with: core)
        XCTAssertThrowsError(try other.saving("Мой", title: "", with: core))
        XCTAssertEqual(try card(file)["refined_text"] as? String, "Из Studio")

        let gone = NoteBody.load(file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: file))
        XCTAssertThrowsError(try gone.saving("Мой", title: "", with: core))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// The card is saved and the file cannot be: the next save writes it, also with another text.
    func testAFileThatCouldNotBeWrittenIsWrittenByTheNextSave() throws {
        let core = try core()
        let file = try note(text: "Один", sidecar: ["noteCard": ["refined_text": "Один"]])
        let body = NoteBody.load(file)
        // Fails the write of the file alone: the folder still takes the sidecar.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        let behind = try body.saving("Два", title: "", with: core)
        XCTAssertTrue(behind.isFileBehind)
        XCTAssertEqual(try text(file), "Один")
        XCTAssertEqual(try card(file)["refined_text"] as? String, "Два")

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        let saved = try behind.saving("Два три", title: "", with: core)
        XCTAssertFalse(saved.isFileBehind)
        XCTAssertEqual(try text(file), "Два три")
    }

    func testALongTextIsShownInPiecesOfWholeLines() {
        XCTAssertEqual(NoteBody.pieces(of: "а\n\nб"), ["а\n\nб"])
        XCTAssertEqual(NoteBody.pieces(of: "один\nдва\n\nтри", longerThan: 5, length: 9), ["один\nдва\n", "три"])
        XCTAssertEqual(NoteBody.pieces(of: "длинная\nя", longerThan: 5, length: 4), ["длин", "ная", "я"])
    }

    func testARecordingKeepsItsTranscript() throws {
        let core = try core()
        let file = try note("voice.m4a", sidecar: ["transcription": ["transcript": "Сырой текст", "previousRuns": [["transcript": "Ранний"]]]])
        let body = NoteBody.load(file)
        XCTAssertEqual(body.text, "Сырой текст")
        XCTAssertTrue(body.isEditable)
        _ = try body.saving("Чистый текст", title: "Имя", with: core)
        let run = try XCTUnwrap(sidecar(file)["transcription"] as? [String: Any])
        XCTAssertEqual(run["transcript"] as? String, "Сырой текст")
        XCTAssertEqual((run["previousRuns"] as? [Any])?.count, 1)
        XCTAssertEqual(try card(file)["title"] as? String, "Имя")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testABrokenCardOrSidecarIsNotReplaced() throws {
        let core = try core()
        let file = try note(text: "Один", sidecar: ["noteCard": "?"])
        XCTAssertThrowsError(try NoteBody.load(file).saving("Два", title: "", with: core))
        XCTAssertEqual(try text(file), "Один")

        let broken = try note("broken.md", text: "Один")
        try Data("{".utf8).write(to: FileStore.metadataURL(forRecordingURL: broken))
        XCTAssertThrowsError(try NoteBody.load(broken).saving("Два", title: "", with: core))
        XCTAssertEqual(try text(broken), "Один")
    }

    func testWithoutTheCoreNothingIsSaved() throws {
        let file = try note(text: "Один", sidecar: [:])
        XCTAssertThrowsError(try NoteBody.load(file).saving("Два", title: "", with: nil)) {
            XCTAssertEqual($0 as? NoteEdit.Failure, .notSaved(code: "no_core"))
        }
        XCTAssertEqual(try text(file), "Один")
    }

    /// The editor in Rust, everything else in Swift, on one sidecar at the same time.
    func testNoChangeIsLostBetweenSwiftAndRust() async throws {
        let core = try core()
        let file = try note("Чай и ёлка.md", text: "0", sidecar: [:])
        let sidecarURL = FileStore.metadataURL(forRecordingURL: file)
        let swift = Task.detached {
            for number in 1...150 {
                try FileStore.mutateSidecar(at: sidecarURL) { sidecar in
                    XCTAssertEqual(sidecar["swift"] as? Int ?? 0, number - 1)
                    sidecar["swift"] = number
                    return true
                }
            }
        }
        var body = NoteBody.load(file)
        // Throws if the card is not as the last save left it.
        for number in 1...150 { body = try body.saving("\(number)", title: "", with: core) }
        try await swift.value
        XCTAssertEqual(try sidecar(file)["swift"] as? Int, 150)
        XCTAssertEqual(try card(file)["refined_text"] as? String, "150")
        XCTAssertEqual(try text(file), "150")
    }
}
