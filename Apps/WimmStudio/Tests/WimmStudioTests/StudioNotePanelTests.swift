import XCTest
import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioNotePanelTests: XCTestCase {
    private var library: URL!

    override func setUpWithError() throws { library = try openTestLibrary() }

    /// The note as the panel opens it, after the core has read it from the library.
    private func open(_ name: String, _ sidecar: [String: Any] = [:], text: String = "Текст") async throws -> StudioNoteContent {
        let file = library.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        if !sidecar.isEmpty { try putSidecar(sidecar, for: file) }
        let content = try await StudioNoteContent.load(file: file, history: NoteVersionStore())
        return try XCTUnwrap(content)
    }

    private func card(_ refined: String) -> [String: Any] {
        ["schema": Schemas.noteCard, "note_file": "note", "title": "Заголовок", "summary": "Сводка", "refined_text": refined]
    }

    private func texts(_ content: StudioNoteContent) -> [String] { content.tabs.compactMap(\.text) }

    func testTextHasNoEmptySourceOrHistoryTabs() async throws {
        let content = try await open("plain.txt")
        XCTAssertEqual(content.tabs.map(\.id), ["body"])
        XCTAssertEqual(content.initialTabID, "body")
        XCTAssertEqual(content.bodyText, "Текст")
    }

    func testAMissingNoteIsNoneAndAFailedReadingIsAnError() async throws {
        let gone = library.appendingPathComponent("gone.txt")
        let content = try await StudioNoteContent.load(file: gone, history: NoteVersionStore())
        XCTAssertNil(content)
        RustCore.current = nil
        do {
            _ = try await StudioNoteContent.load(file: gone, history: NoteVersionStore())
            XCTFail("without a core nobody knows whether there is a note")
        } catch {}
    }

    /// Why there is no text is told, and is never a text that an editor could save.
    func testANoteWithoutTextSaysWhyAndHasNoBody() async throws {
        let silent = try await open("silent.m4a", ["transcription": ["speechStatus": "noSpeech", "provider": "parakeet"]])
        XCTAssertNil(silent.bodyText)
        XCTAssertEqual(silent.emptyBody, "No speech detected")
        XCTAssertTrue(silent.editsBody(tabID: "body"))

        let file = library.appendingPathComponent("damaged.txt")
        try Data([0xD0, 0xFF, 0x41]).write(to: file)
        let loaded = try await StudioNoteContent.load(file: file, history: NoteVersionStore())
        let damaged = try XCTUnwrap(loaded)
        XCTAssertNil(damaged.bodyText)
        XCTAssertEqual(damaged.emptyBody, "The note's file could not be read")
        XCTAssertFalse(damaged.editsBody(tabID: "body"), "an editor would save something in place of what it cannot show")
    }

    func testImagesDocumentsAndScansOpenTheirOriginalWithSeparateExtraction() async throws {
        for ext in ["png", "heic", "tiff", "bmp", "webp", "pdf", "docx"] {
            let content = try await open("source.\(ext)", ["ocr": ["text": "Оригинальные строки\nсо скана"]])
            let file = library.appendingPathComponent("source.\(ext)")
            XCTAssertEqual(content.initialTabID, "source:\(file.path)")
            XCTAssertEqual(content.tabs.last?.id, "body")
            guard case .source(let url) = content.tabs.first(where: { $0.id == content.initialTabID })?.content else {
                return XCTFail("Original must be directly accessible")
            }
            XCTAssertEqual(url, file)
            XCTAssertEqual(content.tabs.first { $0.id == "ocr" }?.text, "Оригинальные строки\nсо скана",
                           "OCR must be separate from the editable note body")
        }
    }

    func testAllTranscriptKindsAndOlderEvidenceRemainAccessible() async throws {
        let content = try await open("voice.m4a", ["transcription": [
            "transcript": "Текущий облачный текст", "provider": "gemini", "model": "gemini-flash-latest",
            "localTranscript": "Текст во время записи",
            "previousRuns": [
                ["transcript": "Локальный текст", "provider": "parakeet", "model": "parakeet:ultra"],
                ["transcript": "Более старый облачный текст", "provider": "gemini", "model": "gemini-old"],
            ],
        ]])
        XCTAssertEqual(Set(texts(content)), ["Текущий облачный текст", "Текст во время записи", "Локальный текст", "Более старый облачный текст"])
        XCTAssertEqual(content.audioURL, library.appendingPathComponent("voice.m4a"))
        XCTAssertEqual(content.initialTabID, "transcript:cloud")
    }

    func testUneditedRecordingOffersItsTranscriptOnceAndAnEditAddsTheNoteText() async throws {
        let run: [String: Any] = ["transcript": "Локальный текст", "provider": "parakeet", "model": "parakeet:ultra",
                                  "localTranscript": "Текст во время записи"]
        let plain = try await open("voice.m4a", ["transcription": run])
        XCTAssertEqual(plain.bodyTwinID, "transcript:local")
        XCTAssertEqual(plain.currentTextTabID, "transcript:local")
        XCTAssertEqual(plain.initialTabID, "transcript:local")
        XCTAssertEqual(plain.visibleTabs.map(\.id), ["transcript:realtime", "transcript:local"])
        XCTAssertTrue(plain.editsBody(tabID: "transcript:local"))
        XCTAssertFalse(plain.editsBody(tabID: "transcript:realtime"))

        let edited = try await open("voice.m4a", ["noteCard": card("Моя правка")])
        XCTAssertNil(edited.bodyTwinID)
        XCTAssertEqual(edited.initialTabID, "body")
        XCTAssertEqual(edited.visibleTabs.map(\.id), ["body", "transcript:realtime", "transcript:local"])
    }

    func testSpeakerTranscriptCarriesTimedTurnsWithVoiceCards() async throws {
        let record = SpeakerTurnsRecord(speakers: 2, engine: "test", turns: [
            .init(speaker: 1, start: 4, end: 9, text: "Перенесём склад."),
            .init(speaker: 2, start: 9, end: 15, text: "Предупредим поставщика."),
        ], voices: [.init(voice: 1, card: "P003", score: 0.9, windows: 3)])
        let content = try await open("talk.m4a", ["transcription": [
            "transcript": "Перенесём склад. Предупредим поставщика.", "provider": "parakeet",
            SpeakerTurnsRecord.sidecarKey: record.sidecarValue,
        ]])
        let speakers = try XCTUnwrap(content.tabs.first { $0.id == "transcript:speakers" })
        XCTAssertEqual(speakers.turns.map(\.label), ["[P003]", "Говорящий 2"])
        XCTAssertEqual(speakers.turns.map(\.start), [4, 9])
        XCTAssertTrue(try XCTUnwrap(speakers.text).hasPrefix("Говорящий 1"), "the text to copy names the speakers")
        // A by-speaker rendering is never mistaken for the note's own text.
        XCTAssertEqual(content.bodyTwinID, "transcript:local")
    }

    /// Where the files go is tested in `NoteTrashTests`.
    func testANoteInTrashIsMarkedSoUntilItIsBack() async throws {
        let file = library.appendingPathComponent("restore-\(UUID().uuidString).txt")
        try "Нужная заметка".write(to: file, atomically: true, encoding: .utf8)
        let moved = await StudioNoteTrash.move(file, cloudSync: nil)
        XCTAssertTrue(moved)
        let trashed = FileStore.trashDirectory().appendingPathComponent(file.lastPathComponent)
        XCTAssertTrue(StudioLibraryNote.sample(trashed.path).isInTrash)
        XCTAssertFalse(StudioLibraryNote.sample(file.path).isInTrash)
        let content = try await StudioNoteContent.load(file: trashed, history: NoteVersionStore())
        XCTAssertEqual(content?.bodyText, "Нужная заметка", "read in the Trash, not in the library")
        let back = await StudioNoteTrash.restore(trashed, cloudSync: nil)
        let restored = try XCTUnwrap(back)
        XCTAssertEqual(try String(contentsOf: restored, encoding: .utf8), "Нужная заметка")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
    }

    func testLegacyOCROnlyDeduplicatesExactCopiesOfTheSameSource() async throws {
        let content = try await open("photo.png", [
            "ocr": ["text": "Текст фотографии", "provider": "vision"],
            "transcription": ["transcript": "Текст фотографии", "provider": "vision",
                              "previousRuns": [["transcript": "Более раннее чтение", "provider": "vision"]]],
        ])
        XCTAssertEqual(texts(content).filter { $0 == "Текст фотографии" }.count, 1)
        XCTAssertTrue(texts(content).contains("Более раннее чтение"))
        XCTAssertEqual(content.tabs.first?.id, content.initialTabID)
    }

    func testSaveMergesOnlyEditedFieldsAndKeepsUndoableHistory() async throws {
        let file = library.appendingPathComponent("note.txt")
        let before = "До правки \n"
        let old = card(before).merging(["is_liked": true, "is_draft": true, "provider": "keep-provider", "futureField": 42]) { $1 }
        let content = try await open("note.txt", ["syncId": "keep-sync", "transcription": ["transcript": "keep-transcript"], "noteCard": old],
                                     text: "Исходный текст")
        XCTAssertEqual(content.expectedRefinedText, before, "byte for byte, or the save is refused")
        let history = NoteVersionStore()
        let versions = try await StudioNoteWriter.save("## После правки\n\nНовая мысль.", content: content, history: history, core: .current)
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))) as? [String: Any])
        let card = try XCTUnwrap(meta["noteCard"] as? [String: Any])
        XCTAssertEqual(meta["syncId"] as? String, "keep-sync")
        XCTAssertEqual((meta["transcription"] as? [String: Any])?["transcript"] as? String, "keep-transcript")
        XCTAssertEqual(card["is_liked"] as? Bool, true)
        XCTAssertEqual(card["is_draft"] as? Bool, true)
        XCTAssertEqual(card["futureField"] as? Int, 42)
        XCTAssertEqual(card["provider"] as? String, "keep-provider")
        XCTAssertNotNil(card["refined_edited_at"] as? Double)
        XCTAssertEqual(versions.first?.text, before)
        XCTAssertEqual(versions.last?.text, "## После правки\n\nНовая мысль.")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Исходный текст")

        do {
            _ = try await StudioNoteWriter.save("Устаревшая правка", content: content, history: history, core: .current)
            XCTFail("A stale editor must not replace a newer body")
        } catch NoteEdit.Failure.changedElsewhere { }
    }

    /// Autosave writes on every pause: each save continues from the snapshot the last one left,
    /// and the pauses of one edit fold into a single version after the baseline.
    func testAutosavesContinueFromTheirOwnSnapshotAndFoldIntoOneVersion() async throws {
        var content = try await open("note.txt", ["noteCard": card("До правки")], text: "Исходный текст")
        let history = NoteVersionStore()
        for text in ["До правки и", "До правки и после", "До правки и после паузы"] {
            let versions = try await StudioNoteWriter.save(text, content: content, history: history, core: .current)
            content = content.saved(text, versions: versions)
        }
        XCTAssertEqual(content.bodyText, "До правки и после паузы")
        XCTAssertEqual(content.versions.map(\.text), ["До правки", "До правки и после паузы"])
        XCTAssertEqual(content.versions.map(\.source), [.baseline, .manual])
        let reopened = try await StudioNoteContent.load(file: content.file, history: history)
        XCTAssertEqual(reopened?.bodyText, "До правки и после паузы")
        XCTAssertEqual(reopened?.tabs.last?.id, "history")
    }

    /// The bottom of the panel names the document paragraph that cites the note, in reading
    /// form: no source markers or heading marks.
    func testCitationFindsTheCitingParagraphUnderItsHeading() async throws {
        let voice = StudioLibraryNote.sample("/tmp/studio-citation/voice.m4a")
        let name = try XCTUnwrap(voice.metadataName)
        let document = try await PersonalDocument(text: """
        # 2026

        ## Склад

        Первый абзац без источника.

        Перенесём **склад** в марте. [S7]

        [S7]: Recordings/\(name)
        """)
        let citation = try XCTUnwrap(StudioNoteCitation.find(for: voice, in: document))
        XCTAssertEqual(citation.heading, "Склад")
        XCTAssertEqual(citation.excerpt, "Перенесём склад в марте.")
        XCTAssertTrue(document.blocks[citation.blockID].markdown.contains("[S7]"))

        let other = StudioLibraryNote.sample("/tmp/studio-citation/other.m4a")
        XCTAssertNil(StudioNoteCitation.find(for: other, in: document))
    }

    /// Opt-in native renders: no real library and no model calls. They also exercise the
    /// asynchronous note/source load rather than drawing a second implementation of the UI.
    @MainActor
    func testNativePreviewFixtures() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_STUDIO_PREVIEW_SNAPSHOTS"] else {
            throw XCTSkip("Set WIMM_STUDIO_PREVIEW_SNAPSHOTS to inspect native note panels")
        }
        let dir = library!
        let outputURL = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        let markdown = """
        ## Возвращаться к мысли

        Хочу открывать документ и **сразу возвращаться к своей мысли**. Если формулировка неточна — свериться с оригиналом.

        - Спокойное чтение и понятные абзацы.
        - Доступ к оригиналу в один шаг.

        > Сначала прочитать, потом уточнить.

        | Источник | Действие |
        | --- | --- |
        | Запись | Послушать |
        | Скан | Посмотреть страницу |
        """
        let text = dir.appendingPathComponent("text.txt")
        try markdown.write(to: text, atomically: true, encoding: .utf8)

        let image = dir.appendingPathComponent("image.png")
        let drawing = NSImage(size: NSSize(width: 900, height: 520))
        drawing.lockFocus()
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 900, height: 520).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.darkGray]
        ("Мысль → Запись → Документ" as NSString).draw(at: NSPoint(x: 95, y: 300), withAttributes: attributes)
        ("Вернуться к источнику и уточнить" as NSString).draw(at: NSPoint(x: 95, y: 180), withAttributes: attributes)
        drawing.unlockFocus()
        let bitmap = try XCTUnwrap(drawing.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: image)

        let pdf = dir.appendingPathComponent("document.pdf")
        var rect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let context = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &rect, nil))
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.draw(try XCTUnwrap(bitmap.cgImage), in: CGRect(x: 30, y: 360, width: 535, height: 310))
            context.endPDFPage()
        }
        context.closePDF()
        let scan = dir.appendingPathComponent("scan.pdf")
        try FileManager.default.copyItem(at: pdf, to: scan)
        let audio = dir.appendingPathComponent("voice.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        memset(try XCTUnwrap(buffer.floatChannelData)[0], 0, 16_000 * MemoryLayout<Float>.size)
        do { let file = try AVAudioFile(forWriting: audio, settings: format.settings); try file.write(from: buffer) }
        let fixtures = [("text", text), ("image", image), ("document", pdf), ("scan", scan), ("audio", audio)]
        for (name, file) in fixtures {
            var meta: [String: Any] = ["noteCard": ["schema": Schemas.noteCard, "note_file": file.lastPathComponent,
                                                    "title": "Как я хочу работать со Studio", "summary": "", "refined_text": markdown]]
            if name == "audio" {
                meta["transcription"] = ["transcript": "Сохранённая расшифровка", "provider": "parakeet",
                                         "model": "parakeet:ultra", "audioDurationSec": 1,
                                         "localTranscript": "Текст во время записи"] as [String: Any]
            } else if name != "text" { meta["ocr"] = ["text": "Мысль → Запись → Документ", "provider": "vision"] }
            try putSidecar(meta, for: file)
            let panels = StudioWindowModel(defaults: UserDefaults(suiteName: "StudioNotePanelTests.snapshots")!)
            let cited = StudioLibraryNote.sample(file.path, preview: "Возвращаться к мысли")
            let document = try await PersonalDocument(text: """
            ## Studio

            Хочу сразу возвращаться к своей мысли. [S1]

            [S1]: \(cited.metadataName ?? cited.fileName)
            """)
            let host = NSHostingView(rootView: StudioNotePanel(entry: cited, panels: panels, document: document, onTrash: { _ in false })
                .environment(\.colorScheme, .light))
            let size = NSSize(width: name == "text" ? 540 : 700, height: 760)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.backgroundColor = .windowBackgroundColor
            window.contentView = host; window.setContentSize(size); window.orderFrontRegardless()
            for _ in 0..<15 { try await Task.sleep(for: .milliseconds(100)) }
            host.layoutSubtreeIfNeeded()
            let rendered = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rendered)
            let png = try XCTUnwrap(rendered.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 10_000, "\(name) rendered blank")
            try png.write(to: outputURL.appendingPathComponent("studio-note-\(name).png"))
            window.close()

            // The same note opened inside the note list, between folded rows.
            let neighbours = (0..<4).map { offset in
                StudioLibraryNote.sample(dir.appendingPathComponent("row-\(offset).txt").path,
                                         at: cited.absoluteDate.addingTimeInterval(Double(offset - 2) * 600),
                                         preview: "Соседняя заметка \(offset)")
            }
            let listed = neighbours.prefix(2) + [cited] + neighbours.suffix(2)
            panels.open(cited)
            let listHost = NSHostingView(rootView: StudioNoteListView(
                notes: Array(listed).sorted { $0.absoluteDate < $1.absoluteDate }, revision: 1, isLoading: false,
                document: document, panels: panels) { note, controls in
                    StudioNotePanel(entry: note, panels: panels, document: document, onTrash: { _ in false },
                                    embedded: true, listControls: controls)
                }
                .environment(\.colorScheme, .light))
            let listSize = NSSize(width: 520, height: 900)
            let listWindow = NSWindow(contentRect: NSRect(origin: .zero, size: listSize),
                                      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            listWindow.isReleasedWhenClosed = false
            listWindow.appearance = NSAppearance(named: .aqua)
            listWindow.contentView = listHost; listWindow.setContentSize(listSize); listWindow.orderFrontRegardless()
            for _ in 0..<20 { try await Task.sleep(for: .milliseconds(100)) }
            listHost.layoutSubtreeIfNeeded()
            let listRendered = try XCTUnwrap(listHost.bitmapImageRepForCachingDisplay(in: listHost.bounds))
            listHost.cacheDisplay(in: listHost.bounds, to: listRendered)
            try XCTUnwrap(listRendered.representation(using: .png, properties: [:]))
                .write(to: outputURL.appendingPathComponent("studio-list-open-\(name).png"))
            listWindow.close()
            panels.closeNote()
        }
    }
}
