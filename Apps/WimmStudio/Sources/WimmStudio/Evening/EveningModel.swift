import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// State of the evening window: the day's notes, the evening note being
/// written, and the prepared "День" digest. The note is created on the first
/// real change, so opening the window and closing it leaves nothing behind.
@MainActor @Observable
final class EveningModel {
    let day: String
    let interval: DateInterval
    private(set) var file: URL?
    private(set) var document = EveningJournal.Document(title: "", sections: [])
    /// The digest as last generated. Equal to the "День" on screen: the user has not touched it.
    private(set) var generatedDigest: String?
    private(set) var prompts: [String] = []
    private(set) var dayNotes: [EveningJournal.DayNote] = []
    /// Lines for notes of the day that an edited digest does not link to yet.
    private(set) var missingLines: [String] = []
    private(set) var closedAt: Date?
    private(set) var answerAudio: [(url: URL, prompt: String)] = []
    var errorMessage: String?

    @ObservationIgnored var onNoteChanged: (([URL]) -> Void)?
    /// A spoken answer's own audio note is saved; the host asks for its local file run.
    @ObservationIgnored var onAnswerRecorded: ((URL) -> Void)?
    /// The note's text as last read or saved here.
    @ObservationIgnored private var savedBody = ""
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// The last of the calls that find or write the note.
    @ObservationIgnored private var turn: Task<Bool, Never>?
    @ObservationIgnored private var isLooking = false
    /// A real edit is waiting to be written; without one an unwritten evening stays unwritten.
    @ObservationIgnored private var hasPendingEdit = false

    /// The evening it is now, or that of `day` ("2026-12-24"). Throws when it is unknown whether the evening has a
    /// note: a window without it would write a second one.
    init(day: String? = nil) throws {
        let opened: EveningJournal.Open.Answer = try Self.core().call(EveningJournal.Open(day: day))
        self.day = opened.day
        interval = DateInterval(start: opened.since, end: opened.until)
        show(opened)
    }

    private func show(_ opened: EveningJournal.Open.Answer) {
        file = opened.file.map(Self.url)
        savedBody = opened.body
        document = opened.document
        generatedDigest = opened.digest
        // The window counts its steps by the questions: those on screen stay.
        prompts += opened.prompts.filter { !prompts.contains($0) }
        closedAt = opened.closed_at
        show(opened.answers)
    }

    private func show(_ answers: [EveningJournal.Spoken]) {
        answerAudio = answers.map { (Self.url($0.file), $0.prompt) }
    }

    private static func url(_ name: String) -> URL { FileStore.recordingsDirectory().appendingPathComponent(name) }

    private static func core() throws -> RustCore {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        return core
    }

    private func ask<Answer: Decodable & Sendable>(_ request: some RustCoreRequest & Sendable) async throws -> Answer {
        let core = try Self.core()
        return try await Task.detached(priority: .userInitiated) { try core.call(request) }.value
    }

    private func inTurn(_ work: @escaping @MainActor () async -> Bool) async -> Bool {
        let before = turn
        let task = Task {
            _ = await before?.value
            return await work()
        }
        turn = task
        return await task.value
    }

    // MARK: - Another Mac's note

    /// The evening note may have arrived from another Mac since the window opened. What was typed here meanwhile is
    /// joined to it by the core with the next save.
    private func findNote() async throws {
        guard file == nil, !hasPendingEdit else { return }
        let found: EveningJournal.Open.Answer = try await ask(EveningJournal.Open(day: day))
        guard found.file != nil, !hasPendingEdit else { return }
        show(found)
        remakeDigest(.follow)
    }

    // MARK: - Day notes and digest

    /// Called whenever the library changes. A digest nobody has edited follows
    /// the library; an edited one only offers what is missing (`missingLines`).
    func update(notes: [StudioLibraryNote]) {
        remakeDigest(.follow, notes: notes.filter { interval.contains($0.absoluteDate) }.map { note in
            let kind: EveningJournal.DayNote.Kind = switch note.kind {
            case .voice: .voice
            case .text: .text
            case .image: .image
            case .pdf: .pdf
            }
            return EveningJournal.DayNote(date: note.absoluteDate, title: note.studioTitle, kind: kind,
                                          metadataName: StudioNoteLink.sidecarName(of: note), minutes: note.minutes)
        })
        guard file == nil, !isLooking else { return }
        if hasPendingEdit {
            if saveTask == nil { scheduleSave() }
            return
        }
        isLooking = true
        Task {
            _ = await inTurn { [self] in
                isLooking = false
                // The core logs a failure; nothing is written before the next look succeeds.
                return (try? await findNote()) != nil
            }
        }
    }

    /// Asked without leaving the main actor: the answer is the whole page, and nothing may be typed meanwhile.
    private func remakeDigest(_ how: EveningJournal.Digest.How, notes: [EveningJournal.DayNote]? = nil) {
        do {
            let made: EveningJournal.Digest.Answer = try Self.core().call(EveningJournal.Digest(
                day: day, file: file?.lastPathComponent, document: document, digest: generatedDigest,
                notes: notes ?? dayNotes, how: how))
            document = made.document
            generatedDigest = made.digest
            dayNotes = made.notes
            missingLines = made.missing
            if made.is_to_save { scheduleSave() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    var digestBody: String { body(of: EveningJournal.digestHeading) }

    /// No digest yet, or the one on screen is exactly what was generated.
    var isDigestUntouched: Bool { digestBody.isEmpty || digestBody == generatedDigest }

    func addMissingLines() { remakeDigest(.add_missing) }

    func rebuildDigest() { remakeDigest(.rebuild) }

    // MARK: - Editing

    func body(of heading: String) -> String { document.body(of: heading) ?? "" }

    func setBody(_ text: String, of heading: String) {
        guard text != body(of: heading) else { return }
        document.setBody(text, of: heading)
        if heading == EveningJournal.digestHeading {
            // Asked about an emptied digest, the core would fill it again under the user's hands.
            if isDigestUntouched { missingLines = [] } else { remakeDigest(.follow) }
        }
        scheduleSave()
    }

    /// Writes one second after the last keystroke.
    private func scheduleSave() {
        hasPendingEdit = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.saveNow()
        }
    }

    /// `creating` writes the note even with nothing edited (closing the day is a real act).
    /// False when something is left that could not be written.
    @discardableResult
    func saveNow(creating: Bool = false) async -> Bool {
        saveTask?.cancel(); saveTask = nil
        return await inTurn { [self] in await write(creating: creating) }
    }

    private func write(creating: Bool) async -> Bool {
        guard hasPendingEdit || creating else { return true }
        do {
            hasPendingEdit = false
            let sent = document
            let saved: EveningJournal.Save.Answer = try await ask(EveningJournal.Save(
                day: day, file: file?.lastPathComponent, body: savedBody, document: sent, digest: generatedDigest))
            let file = Self.url(saved.file)
            if saved.is_merged {
                var opened = saved.opened
                if opened == nil { opened = try await ask(EveningJournal.Open(day: day)) }
                // Typed while the texts were joined: saving this page as that note would replace the other Mac's text.
                guard document == sent, let opened else { return await write(creating: true) }
                show(opened)
                remakeDigest(.follow)
            } else {
                self.file = file
                savedBody = saved.body
            }
            errorMessage = nil
            if saved.is_new { DeviceLocation.stampCurrent(for: file) }
            if !saved.is_digest_saved { log("[Evening] the generated digest was not noted in \(saved.file)") }
            if saved.is_written { onNoteChanged?([file]) }
            return true
        } catch {
            hasPendingEdit = true
            errorMessage = "Не удалось сохранить: \(error.localizedDescription)"
            return false
        }
    }

    /// The evening note, created on first need.
    func ensureFile() async -> Bool {
        if file != nil { return true }
        return await saveNow(creating: true)
    }

    /// A finished spoken answer: its own audio note is signed, and the text
    /// as heard goes under the question with a link to that note.
    func attachAnswer(audio: URL, text: String, prompt: String) {
        do {
            let given: EveningJournal.Attach.Answer = try Self.core().call(EveningJournal.Attach(
                day: day, file: audio.lastPathComponent, text: text, prompt: prompt, document: document))
            document = given.document
            show(given.answers)
            if !given.is_signed { errorMessage = "Ответ сохранён, но не подписан" }
        } catch {
            // The words are nowhere else yet.
            let sidecar = FileStore.metadataURL(forRecordingURL: audio).lastPathComponent
            let link = "[голос](\(sidecar.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sidecar))"
            document.setBody([body(of: prompt), "\(text) (\(link))"].filter { !$0.isEmpty }.joined(separator: "\n\n"), of: prompt)
            errorMessage = "Ответ сохранён, но не подписан: \(error.localizedDescription)"
        }
        scheduleSave()
        DeviceLocation.stampCurrent(for: audio)
        onNoteChanged?([audio])
        onAnswerRecorded?(audio)
    }

    func closeDay() async {
        guard await saveNow(creating: true), let file else { return }
        do {
            let closed: EveningJournal.Close.Answer = try await ask(EveningJournal.Close(file: file.lastPathComponent))
            closedAt = closed.closed_at
            onNoteChanged?([file])
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
