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
    @Published private(set) var paths: [Int: [String]] = [:]
    @Published private(set) var isRefreshing = false

    private var state = DocumentFeedState()
    private var queueText = ""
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
            var queue = PersonalDocumentSnapshotCache(channel: .reviewQueue).load()?.text
            // Passes the secretary made on this phone are newer than the Mac's published
            // copies until the Mac installs them: show what this phone holds.
            if IOSSecretarySettings.isEnabled, let ahead = IOSSecretaryModel.workspace.aheadTexts() { queue = ahead.queue ?? queue }
            return Loaded(document: IOSDocumentCopy.load(cache: PersonalDocumentSnapshotCache(channel: .document)),
                          queue: queue, baseline: store.baseline(), state: store.state())
        }.value
    }

    /// The parse and the diff of one document copy, made off the main actor.
    private struct Parsed: Sendable {
        /// Nil when the shown document already has this text.
        var document: PersonalDocument?
        var paths: [Int: [String]]?
        var changes: [StudioInbox.Change]
    }

    private func show(_ loaded: Loaded) async {
        let inputs = Inputs(info: loaded.document?.info, text: loaded.document?.text,
                            queue: loaded.queue, baseline: loaded.baseline, state: loaded.state)
        guard inputs != shownInputs else { return }
        shownInputs = inputs
        showGeneration += 1
        let generation = showGeneration
        let stateAtStart = state
        var parsed: Parsed?
        if let snapshot = loaded.document {
            // First look: nothing is new yet; later Mac copies are compared with this one.
            let baseline = loaded.baseline ?? snapshot.text
            let seen = loaded.state.seenBlocks
            let shown = document.flatMap { $0.text == snapshot.text ? $0 : nil }
            parsed = await Task.detached(priority: .userInitiated) { () -> Parsed in
                let current = shown ?? PersonalDocument(text: snapshot.text)
                let diff = StudioInbox.diff(baseline: baseline, current: current)
                return Parsed(document: shown == nil ? current : nil,
                              paths: shown == nil ? DocumentFeed.headingPaths(in: current) : nil,
                              changes: DocumentFeed.unread(diff, current: current, seen: seen))
            }.value
            // A newer reload started meanwhile: its result is the one to show.
            guard generation == showGeneration else { return }
        }
        // A tap (read, answer) while the copy was parsed already wrote its state.
        var newState = state == stateAtStart ? loaded.state : state
        var baselineOnDisk = loaded.baseline
        if let snapshot = loaded.document, let parsed {
            // Info first: the document reader takes both when `document` changes.
            if documentInfo != snapshot.info { documentInfo = snapshot.info }
            if let current = parsed.document { document = current }
            if let paths = parsed.paths { self.paths = paths }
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
        queueText = loaded.queue ?? queueText
        if loaded.queue != nil { newState.answers = DocumentFeed.pruned(newState.answers, queue: queueText) }
        state = newState
        let open = DocumentFeed.openQuestions(queue: queueText, answered: state.answers)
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
        document?.blocks.first { $0.id == id }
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
        questions = DocumentFeed.openQuestions(queue: queueText, answered: state.answers)
    }
}

/// `<library>/PersonalDocument/feed-baseline.md` and `feed-state.json`: the
/// phone's own read marks. Never synced.
struct DocumentFeedStore: Sendable {
    let directory: URL = StoragePaths.baseDirectory().appendingPathComponent("PersonalDocument", isDirectory: true)
    private var baselineURL: URL { directory.appendingPathComponent("feed-baseline.md") }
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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }
}
#endif
