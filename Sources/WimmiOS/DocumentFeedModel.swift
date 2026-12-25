#if os(iOS)
import Foundation
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The Mac's document and question queue as the phone holds them, plus what
/// the phone has read (screens 8 and 9). Reads only; answers are notes.
@MainActor
final class DocumentFeedModel: ObservableObject {
    @Published private(set) var document: PersonalDocument?
    @Published private(set) var documentInfo: PersonalDocumentSnapshotInfo?
    /// Open questions not answered on this phone.
    @Published private(set) var questions: [SecretaryReviewQueue.Question] = []
    /// Changed paragraphs since the baseline, not yet marked read.
    @Published private(set) var changes: [StudioInbox.Change] = []
    @Published private(set) var isRefreshing = false

    private var state = DocumentFeedState()
    /// Every open question of the queue, answered here or not.
    private var queue: [SecretaryReviewQueue.Question] = []
    private let store = DocumentFeedStore()
    /// The files the shown feed was computed from (or is being computed from).
    /// A reload that finds the same files changes nothing and parses nothing:
    /// the ~850 KB document is parsed and diffed only when something changed.
    private var shownInputs: Inputs?
    private var showGeneration = 0

    private struct Inputs: Equatable {
        var info: PersonalDocumentSnapshotInfo?
        var text: String?
        var queue: String?
        var baseline: String?
        var state: DocumentFeedState
    }

    /// The "Лента" tab's counter: questions plus unread changes (decision 18).
    var badgeCount: Int { questions.count + changes.count }

    var docName: String { documentInfo?.fileName ?? "me_structured.md" }

    /// Shows what the library holds at once, then asks the cloud for newer copies.
    func reload(refresh: Bool) async {
        await show(Self.loadCaches(store))
        guard refresh, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        var changed = false
        for sync in [PersonalDocumentSync.live(), PersonalDocumentSync.liveReviewQueue()].compactMap({ $0 }) {
            // Offline or a failed fetch: the cached copies stay; the next sync retries.
            if (try? await sync.refresh()) == true { changed = true }
        }
        if changed { await show(Self.loadCaches(store)) }
    }

    private struct Loaded: Sendable {
        var document: (info: PersonalDocumentSnapshotInfo, text: String)?
        var queue: String?
        var baseline: String?
        var state: DocumentFeedState
    }

    nonisolated private static func loadCaches(_ store: DocumentFeedStore) async -> Loaded {
        await Task.detached(priority: .userInitiated) {
            Loaded(document: IOSDocumentCopy.load(), queue: IOSDocumentCopy.queue(), baseline: store.baseline(), state: store.state())
        }.value
    }

    /// What the core makes of the copies, off the main actor.
    private struct Parsed: Sendable {
        var document: PersonalDocument?
        var changes: [StudioInbox.Change] = []
        /// Nil without a copy of the queue.
        var questions: [SecretaryReviewQueue.Question]?
    }

    nonisolated private static func parse(_ loaded: Loaded, shown: PersonalDocument?, store: DocumentFeedStore) async throws -> Parsed {
        var parsed = Parsed()
        if let text = loaded.document?.text {
            let current = if let shown, shown.text == text { shown } else { try await PersonalDocument(text: text) }
            parsed.document = current
            // First look: nothing is new yet; later Mac copies are compared with this one.
            if loaded.baseline != nil {
                parsed.changes = DocumentFeed.unread(try await StudioInbox.diff(baseline: store.baselineURL, current: current),
                                                     current: current, seen: loaded.state.seenBlocks)
            }
        }
        if let queue = loaded.queue { parsed.questions = try await StudioInbox.questions(queue: queue, in: nil).questions }
        return parsed
    }

    private func show(_ loaded: Loaded) async {
        let inputs = Inputs(info: loaded.document?.info, text: loaded.document?.text,
                            queue: loaded.queue, baseline: loaded.baseline, state: loaded.state)
        guard inputs != shownInputs else { return }
        shownInputs = inputs
        showGeneration += 1
        let generation = showGeneration
        let stateAtStart = state
        let parsed: Parsed
        do {
            parsed = try await Self.parse(loaded, shown: document, store: store)
        } catch {
            log("[DocumentFeed] the copies were not read: \(error.localizedDescription)")
            // What is shown and the read marks stay; the next reload tries the same files again.
            if generation == showGeneration { shownInputs = nil }
            return
        }
        // A newer reload started meanwhile: its result is the one to show.
        guard generation == showGeneration else { return }
        // A tap (read, answer) while the copy was parsed already wrote its state.
        var newState = state == stateAtStart ? loaded.state : state
        var baselineOnDisk = loaded.baseline
        if let snapshot = loaded.document, let current = parsed.document {
            // Info first: the document reader takes both when `document` changes.
            if documentInfo != snapshot.info { documentInfo = snapshot.info }
            if document?.sha256 != current.sha256 { document = current }
            let baseline = loaded.baseline ?? snapshot.text
            if loaded.baseline == nil {
                store.saveBaseline(snapshot.text)
                baselineOnDisk = snapshot.text
            }
            let unread = parsed.changes.filter { !newState.seenBlocks.contains($0.hash) }
            if unread != changes { changes = unread }
            if unread.isEmpty, baseline != snapshot.text {
                // Everything read: the current copy becomes the new baseline.
                store.saveBaseline(snapshot.text)
                baselineOnDisk = snapshot.text
                newState.seenBlocks = []
            }
        }
        if let questions = parsed.questions {
            queue = questions
            // An answer whose question has left the queue is done.
            let open = Set(questions.map(\.number))
            newState.answers = newState.answers.filter { open.contains($0.key) }
        }
        state = newState
        let open = queue.filter { state.answers[$0.number] == nil }
        if open != questions { questions = open }
        if state != loaded.state { store.saveState(state) }
        // What the files now hold: the next reload of the same files stops at the guard.
        shownInputs = Inputs(info: loaded.document?.info, text: loaded.document?.text,
                             queue: loaded.queue, baseline: baselineOnDisk, state: state)
    }

    func markRead(_ change: StudioInbox.Change) {
        state.seenBlocks.insert(change.hash)
        changes.removeAll { $0.id == change.id }
        if changes.isEmpty, let text = document?.text {
            store.saveBaseline(text)
            shownInputs?.baseline = text
            state.seenBlocks = []
        }
        store.saveState(state)
        shownInputs?.state = state
    }

    func block(_ id: Int) -> PersonalDocument.Block? {
        document.flatMap { $0.blocks.indices.contains(id) ? $0.blocks[id] : nil }
    }

    /// One tap on an option: the protocol's answer note "По Q<n> — …".
    func answer(_ question: SecretaryReviewQueue.Question, option: SecretaryReviewQueue.Option,
                appState: AppState) async throws -> URL? {
        let text = SecretaryReviewQueue.answerText(for: option)
        guard let url = try await appState.createTextNote("По Q\(question.number) — \(text)") else { return nil }
        state.answers[question.number] = .init(text: text, noteFile: url.lastPathComponent)
        questions.removeAll { $0.number == question.number }
        store.saveState(state)
        shownInputs?.state = state
        return url
    }

    /// "Отменить": the answer note goes to the trash (and as a tombstone to
    /// iCloud, as any deletion), and the question is open again.
    func undoAnswer(_ number: Int, appState: AppState) async {
        guard let answer = state.answers.removeValue(forKey: number) else { return }
        store.saveState(state)
        shownInputs?.state = state
        if let recording = appState.recordings.first(where: { $0.id == answer.noteFile }) {
            await appState.deleteRecording(recording)
        }
        questions = queue.filter { state.answers[$0.number] == nil }
    }
}

/// `<library>/PersonalDocument/feed-baseline.md` and `feed-state.json`: the
/// phone's own read marks. Never synced.
struct DocumentFeedStore: Sendable {
    let directory: URL = StoragePaths.baseDirectory().appendingPathComponent("PersonalDocument", isDirectory: true)
    var baselineURL: URL { directory.appendingPathComponent("feed-baseline.md") }
    private var stateURL: URL { directory.appendingPathComponent("feed-state.json") }

    func baseline() -> String? { try? String(contentsOf: baselineURL, encoding: .utf8) }

    func state() -> DocumentFeedState {
        (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(DocumentFeedState.self, from: $0) }
            ?? DocumentFeedState()
    }

    func saveBaseline(_ text: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: baselineURL, options: .atomic)
    }

    func saveState(_ state: DocumentFeedState) {
        do { try ExistingFile.replace(at: stateURL, with: state) }
        catch { log("[DocumentFeed] feed-state.json was not saved: \(error)") }
    }
}
#endif
