import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// Only the opened note retains its full texts. The timeline stays a compact projection.
struct StudioNoteContent: Sendable {
    struct Tab: Identifiable, Sendable {
        enum Content: Sendable {
            case body
            case text(String, detail: String)
            case source(URL)
            case history
        }
        /// Where the reader offers the tab: the texts and the attachments each fold into one menu.
        enum Group: Sendable { case original, body, texts, attachments, history }
        /// One spoken turn; `label` is a voice card tag (`[P003]`) or a numbered speaker.
        struct Turn: Identifiable, Sendable, Equatable {
            let id: Int
            let label: String
            let start: Double
            let end: Double
            let text: String
        }
        let id: String
        let title: String
        let content: Content
        var group: Group = .attachments
        /// Timed turns of the by-speaker transcript, for seeking in the recording.
        var turns: [Turn] = []

        var text: String? { if case .text(let text, _) = content { text } else { nil } }
    }

    let note: LibraryNote
    let file: URL
    let tabs: [Tab]
    var versions: [NoteVersion]
    let initialTabID: String
    /// The tab that already shows the body's exact text. The reader then offers that tab
    /// alone, so an unedited note has no second copy of its transcript.
    let bodyTwinID: String?
    /// The transcript the note is built from right now, when the sidecar names one.
    let currentTextTabID: String?
    let audioURL: URL?
    /// The text on the screen; nil when there is none (`emptyBody`).
    var bodyText: String?
    /// The card's text as it was read, byte for byte: a save over a body another editor has replaced is refused.
    var expectedRefinedText: String?

    /// `note` is read with `more`.
    init(note: LibraryNote, file: URL, versions: [NoteVersion]) {
        self.note = note; self.file = file; self.versions = versions
        bodyText = note.shownText
        expectedRefinedText = note.refined
        let isAudio = note.kind == .audio, isImage = note.kind == .image
        audioURL = isAudio ? file : nil
        // Another document (csv, rtf) has no page to show.
        let isVisual = isImage || note.kind == .pdf || ["docx", "doc"].contains(file.pathExtension.lowercased())
        let body = Tab(id: "body", title: "Текст заметки", content: .body, group: .body)
        let source = "source:\(file.path)"
        var tabs = isVisual ? [Tab(id: source, title: isImage ? "Картинка" : "Документ", content: .source(file), group: .original)] : [body]
        if isAudio || isImage, let picture = note.pictures.first, picture != note.file {
            let url = file.deletingLastPathComponent().appendingPathComponent(picture)
            tabs.append(.init(id: "source:\(url.path)", title: "Снимок экрана", content: .source(url)))
        }
        // What was read from the file, beside the note's text.
        for (id, title, text) in [("document", "Текст документа", note.more?.documentText), ("ocr", "Распознанный текст", note.more?.ocrText)] {
            guard let text else { continue }
            tabs.append(.init(id: id, title: title, content: .text(text, detail: "Сохранённый текст источника"), group: .texts))
        }
        for variant in note.more?.variants ?? [] {
            let text = note.more?.text(of: variant, speaker: { "Говорящий \($0)" }) ?? ""
            // Older notes keep one reading of a picture both as extraction and as transcript.
            if !isAudio, tabs.contains(where: { $0.text == text }) { continue }
            let title = switch variant.kind {
            case .realtime: "Во время записи"
            case .local: isAudio ? "Локальная" : "Локальный текст"
            case .cloud: isAudio ? "Облачная" : "Облачный текст"
            case .current: isAudio ? "Расшифровка" : "Извлечённый текст"
            case .speakers: "По говорящим"
            case .previous: "Ранее · \(variant.date?.formatted(date: .abbreviated, time: .shortened) ?? variant.model ?? "расшифровка")"
            }
            let detail = [variant.provider, variant.model, variant.date?.formatted(date: .abbreviated, time: .shortened)]
                .compactMap { $0 }.joined(separator: " · ")
            let speakers = variant.kind == .speakers ? note.more?.speakers : nil
            let turns = (speakers?.turns ?? []).enumerated().map { index, turn in
                Tab.Turn(id: index, label: speakers?.card(forVoice: turn.speaker).map { "[\($0)]" } ?? "Говорящий \(turn.speaker)",
                         start: turn.start, end: turn.end, text: turn.text)
            }
            tabs.append(.init(id: "transcript:\(variant.id)", title: title, content: .text(text, detail: detail), group: .texts, turns: turns))
        }
        if isVisual { tabs.append(body) }
        let shown = (note.shownText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        func showsBody(_ tab: Tab) -> Bool {
            !shown.isEmpty && tab.turns.isEmpty && tab.text?.trimmingCharacters(in: .whitespacesAndNewlines) == shown
        }
        let current = note.more?.variants.first(where: \.isCurrent).map { "transcript:\($0.id)" }
        let twin = tabs.first { $0.id == current && showsBody($0) } ?? tabs.first(where: showsBody)
        bodyTwinID = twin?.id
        currentTextTabID = tabs.first { $0.id == current }?.id
        initialTabID = isVisual ? source : (twin?.id ?? "body")
        if !versions.isEmpty { tabs.append(.init(id: "history", title: "История", content: .history, group: .history)) }
        self.tabs = tabs
    }

    /// The tabs the reader offers, in order; the body is absent while another tab shows its text.
    var visibleTabs: [Tab] { bodyTwinID == nil ? tabs : tabs.filter { $0.group != .body } }

    /// The body is edited from its own tab, or from the tab that stands in for it. A file whose text cannot be read
    /// is shown as such: an editor over it would save something else in its place.
    func editsBody(tabID: String) -> Bool { note.state != .unreadable && (tabID == "body" || tabID == bodyTwinID) }

    /// What stands in place of a body without text.
    var emptyBody: String {
        switch note.state {
        case .noSpeech, .skipped: "No speech detected"
        case .failed: "Transcription failed"
        case .unreadable: "The note's file could not be read"
        case .text, .noText: note.kind == .text ? "Текста пока нет" : "No text recognized"
        }
    }

    /// The snapshot after this editor saved `text`; the next autosave is checked against it.
    func saved(_ text: String, versions: [NoteVersion]) -> StudioNoteContent {
        var copy = self
        copy.bodyText = text
        copy.expectedRefinedText = text
        copy.versions = versions
        return copy
    }

    /// Nil: there is no such note.
    static func load(file: URL, history: NoteVersionStore) async throws -> StudioNoteContent? {
        guard let note = try LibraryNote.read(file, more: true) else { return nil }
        return StudioNoteContent(note: note, file: file, versions: await history.versions(for: file))
    }
}

enum StudioNoteWriter {
    /// The bundled Rust core on the library, one for the whole app: readers and exchanges live in it.
    /// Only the signed app's Frameworks directory is searched.
    static let core: RustCore? = {
        guard let folder = Bundle.main.privateFrameworksURL else {
            log("[Notes] rust_core missing")
            return nil
        }
        do {
            let functions = try RustCore.Functions(library: folder.appendingPathComponent("libwimm_core.dylib"))
            log("[Notes] rust_core loaded")
            return RustCore(functions, base: StoragePaths.baseDirectory())
        } catch {
            log("[Notes] rust_core failed: \(error.localizedDescription)")
            return nil
        }
    }()

    /// Changes only the card, and in it only the edited fields: a typed note's file stays the original.
    static func save(_ text: String, content: StudioNoteContent, history: NoteVersionStore,
                     core: RustCore? = Self.core) async throws -> [NoteVersion] {
        let file = content.file, body = content.bodyText ?? ""
        try history.keep(body, for: file)
        try NoteEdit(file: file, text: text, refinedWas: content.expectedRefinedText,
                     title: content.note.title ?? "", summary: content.note.summary ?? "").save(with: core)
        // The edit is saved already: without a version of its own it is no failed save.
        return (try? await history.record(previous: body, new: text, source: .manual, for: file)) ?? content.versions
    }
}

enum StudioNoteTrash {
    /// The user's delete: the note's files move to the library trash and its tombstone is
    /// queued for the other devices (`NoteTrash`). Nothing is removed from disk.
    static func move(_ file: URL, cloudSync: CloudRecordingSyncService? = .live()) async -> Bool {
        await NoteTrash.moveToTrash(file, cloudSync: cloudSync) != nil
    }

    /// Back from the library trash into Recordings; queued for upload again (`NoteTrash.restore`).
    static func restore(_ trashedFile: URL, cloudSync: CloudRecordingSyncService? = .live()) async -> URL? {
        await NoteTrash.restore(trashedFile, cloudSync: cloudSync)
    }
}
