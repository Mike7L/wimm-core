import Foundation
import WimmDocumentUI
import Observation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The inbox beside the document: what changed since the owner last read it,
/// what the secretary asks, how it answered comments, and which passes ran.
@MainActor @Observable
final class StudioInboxModel {
    private(set) var baselines: [StudioInbox.Baseline] = []
    private(set) var baseline: StudioInbox.Baseline?
    private(set) var diff = StudioInbox.Diff.empty
    private(set) var questions: [StudioInbox.Question] = []
    var answerDrafts: [Int: String] = [:]
    private(set) var questionsByBlock: [Int: [StudioInbox.Question]] = [:]
    private(set) var questionBlocks: [Int: Int] = [:]

    var openQuestions: [StudioInbox.Question] {
        questions.filter { !seen.questionsSeen.contains($0.number) }
    }

    var answeredQuestions: [StudioInbox.Question] {
        let legacy = questions.filter { seen.questionsSeen.contains($0.number) && seen.answers?[$0.number] == nil }
        return (legacy + (seen.answers ?? [:]).values.map(\.question)).sorted { $0.number > $1.number }
    }

    private(set) var passes: [StudioInbox.Pass] = []
    private(set) var runBackups: [String: StudioInbox.Baseline] = [:]
    /// The newest run of the workspace, reread with the pass journal.
    private(set) var lastRun: SecretaryRunSummary?

    /// The latest pass while its work is unread: it was applied after the last
    /// «Всё прочитано». The line above the document shows it.
    var unreadPass: UnreadPass? {
        guard let run = lastRun, let digest = run.digest, digest.accepted, let backup = runBackups[run.id] else { return nil }
        if let seen = baselines.first(where: { $0.kind == .seen }), seen.date >= backup.date { return nil }
        return UnreadPass(run: run, digest: digest, backup: backup)
    }

    struct UnreadPass: Equatable {
        let run: SecretaryRunSummary
        let digest: SecretaryPassDigest
        /// The document as it was before the pass.
        let backup: StudioInbox.Baseline
    }
    private(set) var seen = StudioInboxSeen()
    private(set) var isComputing = false
    var errorMessage: String?

    @ObservationIgnored private var documentURL: URL?
    @ObservationIgnored private var workspace: SecretaryWorkspace?
    @ObservationIgnored private var document: PersonalDocument?
    /// What the shown questions and passes were read from. Forgotten after a failure, so that the next look tries again.
    @ObservationIgnored private var questionsRead: QuestionsRead?
    @ObservationIgnored private var passesRead: Date?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var baselinesTask: Task<Void, Never>?
    @ObservationIgnored private var questionsTask: Task<Void, Never>?
    @ObservationIgnored private var passesTask: Task<Void, Never>?

    private struct QuestionsRead: Equatable { let document: String, queue: Date? }

    /// Unread paragraph changes, in document order. Kept as stored values:
    /// every document block reads `changesByBlock` on each redraw.
    private(set) var changes: [StudioInbox.Change] = []
    private(set) var removals: [StudioInbox.Removal] = []
    private(set) var changesByBlock: [Int: StudioInbox.Change] = [:]
    private(set) var badgeCount = 0

    private func refreshUnread() {
        changes = diff.changes.filter { !seen.seenBlocks.contains($0.hash) }
        removals = diff.removals.filter { !seen.seenBlocks.contains($0.id) }
        changesByBlock = Dictionary(changes.map { ($0.blockID, $0) }, uniquingKeysWith: { a, _ in a })
        badgeCount = changes.count + openQuestions.count
    }

    private func refreshQuestionPlacement() {
        let placements = openQuestions.compactMap { question in
            questionBlocks[question.number].map { (block: $0, question: question) }
        }
        questionsByBlock = Dictionary(grouping: placements, by: \.block).mapValues { $0.map(\.question) }
    }

    /// Headings with an unread change somewhere below them, so a collapsed
    /// outline still shows where to look.
    func headingsWithChanges(in document: PersonalDocument) -> Set<Int> {
        Set((changes.map(\.blockID) + removals.compactMap(\.nearBlockID)).flatMap { document.headings(around: $0).map(\.id) })
    }

    func waiting(in threads: [DocumentCommentThread]) -> [DocumentCommentThread] {
        threads.filter { $0.status == .open && !$0.replies.contains { $0.author != DocumentCommentAuthor.owner } }
    }

    // MARK: - Loading

    func clearWorkspace() {
        for task in [diffTask, baselinesTask, questionsTask, passesTask] { task?.cancel() }
        documentURL = nil
        workspace = nil
        document = nil
        questionsRead = nil
        passesRead = nil
        baseline = nil
        baselines = []
        diff = .empty
        isComputing = false
        errorMessage = nil
        passes = []
        runBackups = [:]
        lastRun = nil
        questions = []
        seen = StudioInboxSeen()
        answerDrafts = [:]
        questionBlocks = [:]
        refreshQuestionPlacement()
        refreshUnread()
    }

    func update(document: PersonalDocument, url: URL) {
        if documentURL != url {
            if documentURL != nil { clearWorkspace() }
            documentURL = url
            seen = StudioInboxSeen.load(for: url)
            refreshUnread()
        }
        if self.document?.sha256 != document.sha256 {
            // A paragraph ID is a position in this version of the document.
            // Drop old placements while the core reads the new version.
            self.document = document
            diff = .empty
            questionBlocks = [:]
            refreshQuestionPlacement()
            refreshUnread()
            if baseline != nil { recompute(document) }
        }
        if workspace == nil {
            do { workspace = try SecretaryWorkspace(document: url) } catch { errorMessage = error.localizedDescription }
        }
        reloadWorkspaceFiles()
        reloadBaselines(of: url)
    }

    /// Rereads the question queue and the pass journal when their dates change.
    func reloadWorkspaceFiles() {
        guard let workspace, let document else { return }
        let queue = workspace.root.appendingPathComponent("secretary/review_queue.md")
        let read = QuestionsRead(document: document.sha256, queue: Self.modified(queue))
        if questionsRead != read {
            questionsRead = read
            questionsTask?.cancel()
            let answered = (seen.answers ?? [:]).values.map(\.question)
            questionsTask = Task {
                do {
                    let found = try await Self.questions(queue: read.queue == nil ? nil : queue, answered: answered, in: document)
                    guard !Task.isCancelled else { return }
                    questions = found.questions
                    questionBlocks = found.blocks
                    refreshQuestionPlacement()
                    refreshUnread()
                } catch {
                    guard !Task.isCancelled else { return }
                    questionsRead = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
        let journal = workspace.root.appendingPathComponent("secretary/change_log.md")
        if let date = Self.modified(journal), date != passesRead {
            passesRead = date
            passesTask?.cancel()
            passesTask = Task {
                do {
                    let work = try await Self.passes(journal: journal, in: workspace)
                    guard !Task.isCancelled else { return }
                    (passes, runBackups, lastRun) = work
                } catch {
                    guard !Task.isCancelled else { return }
                    passesRead = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    nonisolated private static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    nonisolated private static func questions(queue: URL?, answered: [StudioInbox.Question], in document: PersonalDocument) async throws -> StudioInbox.Questions {
        try await StudioInbox.questions(queue: queue.map { try String(contentsOf: $0, encoding: .utf8) } ?? "", answered: answered, in: document)
    }

    nonisolated private static func passes(journal: URL, in workspace: SecretaryWorkspace) async throws
        -> ([StudioInbox.Pass], [String: StudioInbox.Baseline], SecretaryRunSummary?) {
        let passes = try await StudioInbox.passes(journal: journal)
        let copies = try await StudioInbox.backups(for: workspace.document)
        var backups: [String: StudioInbox.Baseline] = [:]
        for id in passes.compactMap(\.runID) {
            guard let data = try? Data(contentsOf: workspace.runDirectory(id).appendingPathComponent("run.json")),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = object["backup"] as? String else { continue }
            let file = workspace.root.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            backups[id] = copies.first { $0.url.lastPathComponent == file.lastPathComponent }
                ?? StudioInbox.Baseline(kind: .backup, url: file, date: .distantPast)
        }
        return (passes, backups, SecretaryRunHistory.recent(workspace, limit: 1).first)
    }

    /// The versions to compare with. The first list also chooses one and compares.
    private func reloadBaselines(of url: URL) {
        baselinesTask?.cancel()
        baselinesTask = Task {
            do {
                let copies = try await StudioInbox.backups(for: url)
                guard !Task.isCancelled else { return }
                baselines = (Self.seenBaseline(of: url).map { [$0] } ?? []) + copies
                if baseline == nil, let document, let first = defaultBaseline() { select(first, document: document) }
            } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
        }
    }

    private static func seenBaseline(of url: URL) -> StudioInbox.Baseline? {
        let snapshot = StudioInboxSeen.snapshotURL(for: url)
        return modified(snapshot).map { .init(kind: .seen, url: snapshot, date: $0) }
    }

    /// The last "read" mark; before the first one, the newest copy made at
    /// least a day ago, so a fresh install shows the recent passes' work.
    private func defaultBaseline() -> StudioInbox.Baseline? {
        if let seen = baselines.first(where: { $0.kind == .seen }) { return seen }
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        return baselines.first { $0.date <= dayAgo } ?? baselines.last
    }

    func select(_ baseline: StudioInbox.Baseline, document: PersonalDocument?) {
        self.baseline = baseline
        if let document { recompute(document) }
    }

    private func recompute(_ document: PersonalDocument) {
        diffTask?.cancel()
        guard let url = baseline?.url else { diff = .empty; refreshUnread(); return }
        isComputing = true
        errorMessage = nil
        diffTask = Task {
            let result: StudioInbox.Diff
            do { result = try await StudioInbox.diff(baseline: url, current: document) } catch {
                guard !Task.isCancelled else { return }
                result = .empty
                errorMessage = (error as? NoteReadError)?.errorDescription ?? "Не удалось прочитать \(url.lastPathComponent)"
            }
            guard !Task.isCancelled else { return }
            diff = result
            refreshUnread()
            isComputing = false
        }
    }

    // MARK: - Marking read

    func markSeen(_ change: StudioInbox.Change) { seen.seenBlocks.insert(change.hash); persist() }
    func markSeen(_ removal: StudioInbox.Removal) { seen.seenBlocks.insert(removal.id); persist() }

    func markRepliesSeen() {
        seen.repliesSeenAt = ISO8601DateFormatter().string(from: Date())
        persist()
    }

    /// Saves the current text as the new baseline and clears per-paragraph ticks.
    func markAllRead(_ document: PersonalDocument) {
        guard let url = documentURL else { return }
        let snapshot = StudioInboxSeen.snapshotURL(for: url)
        do {
            try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(document.text.utf8).write(to: snapshot, options: .atomic)
        } catch { errorMessage = error.localizedDescription; return }
        seen.seenBlocks = []
        persist()
        // A list begun before the copy was written would bring the old date back.
        baselinesTask?.cancel()
        baseline = Self.seenBaseline(of: url)
        baselines = (baseline.map { [$0] } ?? []) + baselines.filter { $0.kind != .seen }
        recompute(document)
    }

    private func persist() {
        refreshUnread()
        if let url = documentURL { seen.save(for: url) }
    }

    // MARK: - Answers

    /// The protocol's answer route: an ordinary library note "По Q<n> — …"
    /// that the next pass reads like any other source.
    /// One tap on an answer option: the same note, naming the option.
    func answer(_ question: StudioInbox.Question, option: SecretaryReviewQueue.Option) -> URL? {
        answer(question, text: SecretaryReviewQueue.answerText(for: option))
    }

    func answer(_ question: StudioInbox.Question, text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, openQuestions.contains(question) else { return nil }
        do {
            let url = try QuickNotes.saveText("По Q\(question.number) — \(trimmed)",
                                              title: "Ответ на Q\(question.number)", source: "studio-inbox-answer")
            var answers = seen.answers ?? [:]
            answers[question.number] = .init(question: question, text: trimmed)
            seen.answers = answers
            seen.questionsSeen.insert(question.number)
            answerDrafts.removeValue(forKey: question.number)
            persist()
            refreshQuestionPlacement()
            errorMessage = nil
            return url
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}
