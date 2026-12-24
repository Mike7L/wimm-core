import XCTest
import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

final class StudioNotePanelTests: XCTestCase {
    private func note(_ url: URL, text: String = "Текст", refined: String? = nil) -> Note {
        Note(id: UUID(), index: 0, fileURL: url, fileCreated: Date(), start: 0, end: 0,
             text: text, refinedText: refined, isFailed: false, hasRaw: false)
    }

    func testTextHasNoEmptySourceOrHistoryTabs() {
        let content = StudioNoteContent(note: note(URL(fileURLWithPath: "/tmp/plain.txt")), metadata: [:], versions: [])
        XCTAssertEqual(content.tabs.map(\.id), ["body"])
        XCTAssertEqual(content.initialTabID, "body")
    }

    func testImagesDocumentsAndScansOpenTheirOriginalWithSeparateExtraction() {
        for ext in ["png", "heic", "tiff", "bmp", "webp", "pdf", "docx"] {
            let file = URL(fileURLWithPath: "/tmp/source.\(ext)")
            let content = StudioNoteContent(note: note(file), metadata: [
                "ocr": ["text": "Оригинальные строки\nсо скана"],
            ], versions: [])
            XCTAssertEqual(content.initialTabID, "source:\(file.path)")
            guard case .source(let url) = content.tabs.first(where: { $0.id == content.initialTabID })?.content else {
                return XCTFail("Original must be directly accessible")
            }
            XCTAssertEqual(url, file)
            guard case .text(let text, _) = content.tabs.first(where: { $0.id == "ocr" })?.content else {
                return XCTFail("OCR must be separate from the editable note body")
            }
            XCTAssertEqual(text, "Оригинальные строки\nсо скана")
        }
    }

    func testAllTranscriptKindsAndOlderEvidenceRemainAccessible() {
        let file = URL(fileURLWithPath: "/tmp/voice.m4a")
        let metadata: [String: Any] = ["transcription": [
            "transcript": "Текущий облачный текст", "provider": "gemini", "model": "gemini-flash-latest",
            "localTranscript": "Текст во время записи",
            "previousRuns": [
                ["transcript": "Локальный текст", "provider": "parakeet", "model": "parakeet:ultra"],
                ["transcript": "Более старый облачный текст", "provider": "gemini", "model": "gemini-old"],
            ],
        ]]
        let content = StudioNoteContent(note: note(file), metadata: metadata, versions: [])
        let texts = content.tabs.compactMap { tab -> String? in
            if case .text(let text, _) = tab.content { return text }; return nil
        }
        XCTAssertEqual(Set(texts), ["Текущий облачный текст", "Текст во время записи", "Локальный текст", "Более старый облачный текст"])
        XCTAssertEqual(content.audioURL, file)
        XCTAssertEqual(content.initialTabID, "body")
    }

    func testUneditedRecordingOffersItsTranscriptOnceAndAnEditAddsTheNoteText() {
        let file = URL(fileURLWithPath: "/tmp/voice.m4a")
        let metadata: [String: Any] = ["transcription": [
            "transcript": "Локальный текст", "provider": "parakeet", "model": "parakeet:ultra",
            "localTranscript": "Текст во время записи",
        ]]
        let plain = StudioNoteContent(note: note(file, text: "Локальный текст"), metadata: metadata, versions: [])
        XCTAssertEqual(plain.bodyTwinID, "transcript:local")
        XCTAssertEqual(plain.currentTextTabID, "transcript:local")
        XCTAssertEqual(plain.initialTabID, "transcript:local")
        XCTAssertEqual(plain.visibleTabs.map(\.id), ["transcript:realtime", "transcript:local"])
        XCTAssertTrue(plain.editsBody(tabID: "transcript:local"))
        XCTAssertFalse(plain.editsBody(tabID: "transcript:realtime"))

        let edited = StudioNoteContent(note: note(file, text: "Локальный текст", refined: "Моя правка"),
                                       metadata: metadata, versions: [])
        XCTAssertNil(edited.bodyTwinID)
        XCTAssertEqual(edited.initialTabID, "body")
        XCTAssertEqual(edited.visibleTabs.map(\.id), ["body", "transcript:realtime", "transcript:local"])
    }

    func testSpeakerTranscriptCarriesTimedTurnsWithVoiceCards() throws {
        let file = URL(fileURLWithPath: "/tmp/talk.m4a")
        let record = SpeakerTurnsRecord(speakers: 2, engine: "test", turns: [
            .init(speaker: 1, start: 4, end: 9, text: "Перенесём склад."),
            .init(speaker: 2, start: 9, end: 15, text: "Предупредим поставщика."),
        ], voices: [.init(voice: 1, card: "P003", score: 0.9, windows: 3)])
        let metadata: [String: Any] = ["transcription": [
            "transcript": "Перенесём склад. Предупредим поставщика.", "provider": "parakeet",
            SpeakerTurnsRecord.sidecarKey: record.sidecarValue,
        ]]
        let content = StudioNoteContent(note: note(file, text: "Перенесём склад. Предупредим поставщика."),
                                        metadata: metadata, versions: [])
        let speakers = try XCTUnwrap(content.tabs.first { $0.id == "transcript:speakers" })
        XCTAssertEqual(speakers.turns.map(\.label), ["[P003]", "Говорящий 2"])
        XCTAssertEqual(speakers.turns.map(\.start), [4, 9])
        // A by-speaker rendering is never mistaken for the note's own text.
        XCTAssertEqual(content.bodyTwinID, "transcript:local")
    }

    func testTrashMovesTheNoteToTheLibraryTrashWithoutDeletingIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "trash-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(name)
        try "Ненужная заметка".write(to: file, atomically: true, encoding: .utf8)
        let moved = await StudioNoteTrash.move(file, cloudSync: nil)
        XCTAssertTrue(moved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let trashed = FileStore.trashDirectory().appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: trashed) }
        XCTAssertEqual(try String(contentsOf: trashed, encoding: .utf8), "Ненужная заметка")
    }

    func testRestoreBringsATrashedNoteBackWithoutItsTrashMarker() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "restore-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(name)
        try "Нужная заметка".write(to: file, atomically: true, encoding: .utf8)
        let moved = await StudioNoteTrash.move(file, cloudSync: nil)
        XCTAssertTrue(moved)
        let trashed = FileStore.trashDirectory().appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: trashed) }
        XCTAssertTrue(StudioLibraryNote(Note(id: UUID(), index: 0, fileURL: trashed, fileCreated: Date(), start: 0, end: 0,
                                             text: "", isFailed: false, metadataURL: nil, hasRaw: false)).isInTrash)

        let back = await StudioNoteTrash.restore(trashed, cloudSync: nil)
        let restored = try XCTUnwrap(back)
        defer {
            try? FileManager.default.removeItem(at: restored)
            try? FileManager.default.removeItem(at: FileStore.metadataURL(forRecordingURL: restored))
        }
        XCTAssertEqual(restored.deletingLastPathComponent().standardizedFileURL,
                       FileStore.recordingsDirectory().standardizedFileURL)
        XCTAssertEqual(try String(contentsOf: restored, encoding: .utf8), "Нужная заметка")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: restored))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(meta["trashed"]); XCTAssertNil(meta["originalPath"])
    }

    func testLegacyOCROnlyDeduplicatesExactCopiesOfTheSameSource() {
        let file = URL(fileURLWithPath: "/tmp/photo.png")
        let metadata: [String: Any] = [
            "ocr": ["text": "Текст фотографии", "provider": "vision"],
            "transcription": ["transcript": "Текст фотографии", "provider": "vision",
                              "previousRuns": [["transcript": "Более раннее чтение", "provider": "vision"]]],
        ]
        let content = StudioNoteContent(note: note(file), metadata: metadata, versions: [])
        let texts = content.tabs.compactMap { tab -> String? in
            if case .text(let text, _) = tab.content { return text }; return nil
        }
        XCTAssertEqual(texts.filter { $0 == "Текст фотографии" }.count, 1)
        XCTAssertTrue(texts.contains("Более раннее чтение"))
        XCTAssertEqual(content.tabs.first?.id, content.initialTabID)
    }

    /// Edits are saved by the Rust core; the release gate names a built one.
    private func core(at base: URL) throws -> RustCore {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
        }
        return try XCTUnwrap(RustCore(.init(library: URL(fileURLWithPath: path)), base: base))
    }

    func testSaveMergesOnlyEditedFieldsAndKeepsUndoableHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try core(at: dir)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Recordings/note.txt")
        try "Исходный текст".write(to: file, atomically: true, encoding: .utf8)
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        try FileStore.mutateSidecar(at: sidecar) { meta in
            meta = ["syncId": "keep-sync", "transcription": ["transcript": "keep-transcript"],
                    "noteCard": ["schema": Schemas.noteCard, "note_file": file.lastPathComponent,
                                 "title": "Заголовок", "summary": "Сводка", "is_liked": true,
                                 "is_draft": true, "provider": "keep-provider", "futureField": 42,
                                 "refined_text": "До правки"]]
            return true
        }
        let content = StudioNoteContent(note: note(file, text: "Исходный текст", refined: "До правки"), metadata: [:], versions: [])
        let history = NoteVersionStore(directory: dir.appendingPathComponent("history"))
        let versions = try await StudioNoteWriter.save("## После правки\n\nНовая мысль.", content: content, history: history, core: core)
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        let card = try XCTUnwrap(meta["noteCard"] as? [String: Any])
        XCTAssertEqual(meta["syncId"] as? String, "keep-sync")
        XCTAssertEqual((meta["transcription"] as? [String: Any])?["transcript"] as? String, "keep-transcript")
        XCTAssertEqual(card["is_liked"] as? Bool, true)
        XCTAssertEqual(card["is_draft"] as? Bool, true)
        XCTAssertEqual(card["futureField"] as? Int, 42)
        XCTAssertEqual(card["provider"] as? String, "keep-provider")
        XCTAssertNotNil(card["refined_edited_at"] as? Double)
        XCTAssertEqual(versions.first?.text, "До правки")
        XCTAssertEqual(versions.last?.text, "## После правки\n\nНовая мысль.")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Исходный текст")

        do {
            _ = try await StudioNoteWriter.save("Устаревшая правка", content: content, history: history, core: core)
            XCTFail("A stale editor must not replace a newer body")
        } catch NoteEdit.Failure.changedElsewhere { }
    }

    /// Autosave writes on every pause: each save continues from the snapshot the last one left,
    /// and the pauses of one edit fold into a single version after the baseline.
    func testAutosavesContinueFromTheirOwnSnapshotAndFoldIntoOneVersion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try core(at: dir)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Recordings/note.txt")
        try "Исходный текст".write(to: file, atomically: true, encoding: .utf8)
        let sidecar = FileStore.metadataURL(forRecordingURL: file)
        try FileStore.mutateSidecar(at: sidecar) { meta in
            meta = ["noteCard": ["schema": Schemas.noteCard, "note_file": file.lastPathComponent,
                                 "refined_text": "До правки"]]
            return true
        }
        var content = StudioNoteContent(note: note(file, text: "Исходный текст", refined: "До правки"), metadata: [:], versions: [])
        let history = NoteVersionStore(directory: dir.appendingPathComponent("history"))
        for text in ["До правки и", "До правки и после", "До правки и после паузы"] {
            let versions = try await StudioNoteWriter.save(text, content: content, history: history, core: core)
            content = content.saved(text, versions: versions)
        }
        let meta = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual((meta["noteCard"] as? [String: Any])?["refined_text"] as? String, "До правки и после паузы")
        XCTAssertEqual(content.bodyText, "До правки и после паузы")
        XCTAssertEqual(content.versions.map(\.text), ["До правки", "До правки и после паузы"])
        XCTAssertEqual(content.versions.map(\.source), [.baseline, .manual])
    }

    /// The bottom of the panel names the document paragraph that cites the note, in reading
    /// form: no source markers or heading marks.
    func testCitationFindsTheCitingParagraphUnderItsHeading() throws {
        func cited(_ path: String) -> StudioLibraryNote {
            let file = URL(fileURLWithPath: path)
            return StudioLibraryNote(Note(id: UUID(), index: 0, fileURL: file, fileCreated: Date(), start: 0, end: 0,
                                          text: "Текст", isFailed: false,
                                          metadataURL: FileStore.metadataURL(forRecordingURL: file), hasRaw: false))
        }
        let voice = cited("/tmp/studio-citation/voice.m4a")
        let name = try XCTUnwrap(voice.metadataURL?.lastPathComponent)
        let document = PersonalDocument(text: """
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

        let other = cited("/tmp/studio-citation/other.m4a")
        XCTAssertNil(StudioNoteCitation.find(for: other, in: document))
    }

    /// Opt-in native renders: no real library and no model calls. They also exercise the
    /// asynchronous note/source load rather than drawing a second implementation of the UI.
    @MainActor
    func testNativePreviewFixtures() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_STUDIO_PREVIEW_SNAPSHOTS"] else {
            throw XCTSkip("Set WIMM_STUDIO_PREVIEW_SNAPSHOTS to inspect native note panels")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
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
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { meta in
                meta["noteCard"] = ["schema": Schemas.noteCard, "note_file": file.lastPathComponent,
                                    "title": "Как я хочу работать со Studio", "summary": "", "refined_text": markdown]
                if name == "audio" {
                    meta["transcription"] = ["transcript": "Сохранённая расшифровка", "provider": "parakeet",
                                             "model": "parakeet:ultra", "audioDurationSec": 1,
                                             "localTranscript": "Текст во время записи"]
                } else if name != "text" { meta["ocr"] = ["text": "Мысль → Запись → Документ", "provider": "vision"] }
                return true
            }
            let loaded = await NoteBuilder.build(file: file, index: 0, metaRepo: MetadataRepository(),
                                                transcriptRepo: TranscriptRepository(), includeSearchMetadata: false)
            let panels = StudioWindowModel(defaults: UserDefaults(suiteName: "StudioNotePanelTests.snapshots")!)
            let cited = StudioLibraryNote(loaded)
            let document = PersonalDocument(text: """
            ## Studio

            Хочу сразу возвращаться к своей мысли. [S1]

            [S1]: \(cited.metadataURL?.lastPathComponent ?? file.lastPathComponent)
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
                StudioLibraryNote(Note(id: UUID(), index: 0, fileURL: dir.appendingPathComponent("row-\(offset).txt"),
                                       fileCreated: cited.absoluteDate.addingTimeInterval(Double(offset - 2) * 600),
                                       start: 0, end: 0, text: "Соседняя заметка \(offset)", isFailed: false, hasRaw: false))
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
