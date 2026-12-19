import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

enum VikTaskCommand: Equatable {
    case draft(String, continuing: Bool), start, status, cancel, resume

    static func parse(_ text: String) -> Self? {
        let name = #"(?:anti[\s-]*gravity|анти[\s-]*гравити)"#
        let end = #"[\s.!?]*$"#
        func match(_ prefix: String, _ suffix: String) -> Range<String.Index>? {
            text.range(of: "(?iu)^" + prefix + #"\s+"# + name + suffix, options: .regularExpression)
        }
        if match("возобнови очередь", end) != nil { return .resume }
        if match("запусти", end) != nil { return .start }
        if match("(?:статус|результат)", end) != nil { return .status }
        if match("(?:отмени|останови)", end) != nil { return .cancel }
        for (prefix, continuing) in [(#"(?:задача\s+для|поручи)"#, false), ("продолжи", true)] {
            if let range = match(prefix, #"(?![\p{L}\p{N}])[\s,.!?:;—–-]*"#) {
                return .draft(String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines),
                              continuing: continuing)
            }
        }
        return nil
    }

    /// A bare yes or no while a prepared task waits (user's decision 2026-12-16):
    /// the same words that answer the secretary's question, nothing longer.
    static func answer(_ text: String) -> Self? {
        guard VikSecretaryCommand.parse(text, offered: false) == nil else { return nil }
        switch VikSecretaryCommand.parse(text, offered: true) {
        case .run: return .start
        case .decline: return .cancel
        case nil: return nil
        }
    }
}

struct VikJob: Codable, Identifiable {
    enum State: String, Codable {
        case queued = "В очереди", received = "Ответ сохранён"
        case running = "В работе", answered = "Получен ответ", failed = "Ошибка"
        case cancelled = "Отменено", interrupted = "Прервано"
    }
    let id: UUID
    let created: Date
    let folder: URL
    let prompt: String
    var state: State
    var resumeID: String?
    var conversation: String?
    var report = ""

    var summary: String {
        if state == .queued { return "Поручение в очереди." }
        if state == .running { return "Antigravity работает." }
        guard state == .answered else { return report }
        let excerpt = String(report.prefix(320))
        return "Ответ Antigravity. " + excerpt + (excerpt == report ? "" : "… Полный текст в панели Алёны.")
    }
}

struct VikExecution {
    let folder: URL
    let prompt: String
    let conversation: String?
}

/// UI projection only. The worker owns ordering, recovery and launch intent.
@MainActor @Observable
final class VikTasks {
    struct Draft {
        let request: VikExecution
        let date: Date
    }
    let executions: ExecutionDesk
    var canExchange: Bool { ready && !isPrivate() && !PrivateMode.isEnabled }
    func persistExecution(_ record: ExecutionRecord) { worker?.send("execution", record: record) }
    func announceExecution(_ message: String) { announcements.append(message) }

    private(set) var draft: Draft?
    /// Drafts an outside assistant saved through the phone relay (`PhoneTaskDraft`),
    /// oldest first. Not `draft`: no command, phrase or action tool reads this list;
    /// only `startPhoneDraft`, the card's own button, starts one.
    private(set) var phoneDrafts: [PhoneTaskDraft.Item] = []
    /// Sent to the worker in this process: the journal's echo comes a moment later.
    private var sentPhoneDrafts: Set<UUID> = []
    private(set) var jobs: [VikJob] = []
    private(set) var warning: String?
    private var announcements: [String] = []
    var announcement: String? { announcements.first }
    var active: VikJob? { jobs.first { $0.state == .running } }
    var pending: [VikJob] { jobs.reversed().filter { $0.state == .queued } }
    var current: VikJob? { active ?? pending.first ?? jobs.first }
    var running: Bool { active != nil }
    private(set) var ready = false
    @ObservationIgnored private var worker: WimmWorker?
    @ObservationIgnored private var approvedFolder: URL?
    @ObservationIgnored private let isPrivate: () -> Bool

    /// `hc` is a test's stand-in for the Herdr tool; Studio lets the worker find the real one.
    init(fixture: URL? = nil, file: URL? = nil, hc: URL? = nil, isPrivate: @escaping () -> Bool) {
        let herdr = HerdrLink()
        executions = ExecutionDesk(delivery: ExecutionRouter(herdr: HerdrDelivery(link: herdr)))
        self.isPrivate = isPrivate
        executions.tasks = self
        do {
            worker = try WimmWorker(file: file ?? StoragePaths.baseDirectory()
                .appendingPathComponent("AgentState/VikTasks/history.json"),
                                    fixture: fixture, hc: hc, herdr: herdr) { [weak self] event in
                    self?.receive(event)
                }
        } catch { disconnected() }
    }

    private func disconnected() {
        executions.suspend()
        ready = false
        approvedFolder = nil
        worker = nil
        warning = "Нет связи с Wimm Worker. Проверь журнал после перезапуска Studio."
        if let index = jobs.firstIndex(where: { $0.state == .running }) {
            jobs[index].state = .interrupted
            jobs[index].report = "Результат неизвестен. Проверь сессию перед новой попыткой."
        }
    }

    private func receive(_ event: WimmWorker.Event?) {
        guard let event, let worker else { disconnected(); return }
        switch event.event {
        case "ready" where event.version == 1: ready = true
        case "execution", "execution_history":
            guard let record = event.record else { disconnected(); return }
            executions.receive(record, restoring: event.event == "execution_history")
        case "execution_error":
            executions.suspend()
            executions.notice = "Журнал отклонил изменение. Проверь историю."
        case "history", "job", "duplicate":
            guard let job = event.job else { disconnected(); return }
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job }
            else { jobs.insert(job, at: 0) }
            if event.event == "job", [.answered, .failed, .interrupted].contains(job.state),
               approvedFolder != nil, !isPrivate(), !PrivateMode.isEnabled {
                announcements.append(job.summary)
            }
        case "offer":
            guard ready, let job = event.job, pending.first?.id == job.id,
                  approvedFolder == job.folder, !isPrivate(),
                  (try? PrivateMode.checkCloudEgress(provider: "Antigravity")) != nil else {
                worker.send("pause")
                return
            }
            worker.send("permit", id: job.id)
        case "idle": break
        default: disconnected()
        }
    }

    func folderChanged() {
        draft = nil
        approvedFolder = nil
        worker?.send("pause")
    }

    func expireDraft(now: Date = Date()) {
        if let draft, !(0...300).contains(now.timeIntervalSince(draft.date)) { self.draft = nil }
    }

    func handle(_ command: VikTaskCommand, folder: String, now: Date = Date()) -> String {
        guard !isPrivate(), !PrivateMode.isEnabled else { suspend(); return "В приватном режиме поручения недоступны." }
        let path = (folder.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        switch command {
        case .cancel:
            if draft != nil { draft = nil; return "Убрала черновик." }
            guard running else { return "Сейчас нет активного поручения." }
            approvedFolder = nil
            worker?.send("cancel", id: active?.id)
            return "Запрошена остановка. Очередь приостановлена. Проверь уже внесённые изменения."
        case .status:
            if let warning { return warning }
            if draft != nil { return "Поручение ждёт подтверждения в панели Алёны." }
            let count = pending.count
            if running { return "Antigravity работает. В очереди: \(count)." }
            if count > 0 { return "Очередь приостановлена. Ожидают: \(count). Скажи «Возобнови очередь Antigravity»." }
            return takeAnnouncement() ?? jobs.first?.summary ?? "Поручений пока нет."
        case .resume:
            if let warning { return warning }
            guard let next = pending.first else { return "Очередь пуста." }
            guard ready, !running else { return "Дождись завершения текущего процесса." }
            guard path.hasPrefix("/"), URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() == next.folder
                else { return "Папка очереди отличается от выбранной. Проверь поручения." }
            approvedFolder = next.folder
            worker?.send("resume")
            return "Запросила возобновление очереди."
        case .draft(let text, let continuing):
            if let warning { return warning }
            draft = nil
            guard !text.isEmpty else { return "Добавь текст поручения после Antigravity." }
            guard text.utf8.count <= 8_000 else { return "Поручение слишком длинное. Сократи его и повтори." }
            guard path.hasPrefix("/"), (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { return "Выбери папку для поручений в настройках Алёны." }
            let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
            let previous = jobs.first { $0.state == .answered && $0.folder == url }
            if continuing, previous?.conversation == nil {
                return "Нет прошлого ответа Antigravity в этой папке для продолжения."
            }
            draft = Draft(request: VikExecution(folder: url, prompt: text,
                                                conversation: continuing ? previous?.conversation : nil), date: now)
            return "Подготовила поручение в папке \(url.lastPathComponent). Проверь текст в панели и подтверди запуск."
        case .start:
            guard let draft else { return "Нет подготовленного поручения." }
            guard ready, let worker else { return warning ?? "Журнал загружается. Подтверди запуск чуть позже." }
            self.draft = nil
            let request = draft.request
            guard (0...300).contains(now.timeIntervalSince(draft.date)),
                  URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() == request.folder
            else { return "Черновик устарел или папка изменилась. Повтори поручение." }
            if let warning { return warning }
            let job = VikJob(id: UUID(), created: now, folder: request.folder, prompt: request.prompt,
                             state: .queued, resumeID: request.conversation)
            approvedFolder = request.folder
            worker.send("enqueue", job: job)
            return "Передаю поручение в очередь Wimm Worker."
        }
    }

    /// The drafts that get a card. Empty until the journal is replayed: before
    /// that a draft that was already started is not known as one.
    var shownPhoneDrafts: [PhoneTaskDraft.Item] {
        guard ready, !isPrivate(), !PrivateMode.isEnabled else { return [] }
        return phoneDrafts.filter { !phoneDraftWasStarted($0.id) }
    }

    private func phoneDraftWasStarted(_ id: UUID) -> Bool {
        sentPhoneDrafts.contains(id) || jobs.contains { $0.id == id }
    }

    func setPhoneDrafts(_ items: [PhoneTaskDraft.Item]) {
        if items != phoneDrafts { phoneDrafts = items }
    }

    func mergePhoneDrafts(_ items: [PhoneTaskDraft.Item]) {
        var merged = phoneDrafts
        for item in items {
            if let index = merged.firstIndex(where: { $0.id == item.id }) { merged[index] = item }
            else { merged.append(item) }
        }
        merged.sort { ($0.created, $0.file.lastPathComponent) < ($1.created, $1.file.lastPathComponent) }
        setPhoneDrafts(merged)
    }

    func expirePhoneDrafts(now: Date = Date()) {
        let waits = { (item: PhoneTaskDraft.Item) in
            (0..<PhoneTaskDraft.lifetime).contains(now.timeIntervalSince(item.created))
        }
        // Asked on every tick: the list is written only when one has run out.
        if !phoneDrafts.allSatisfy(waits) { phoneDrafts = phoneDrafts.filter(waits) }
    }

    /// The «Запустить» button of a phone draft's card: the one way such a draft
    /// starts. The run id is the note's `recordingId`, so the worker's journal
    /// refuses a second start even after a crash. `shown` is the text the card
    /// displayed; the note is read again here and must still say the same.
    func startPhoneDraft(_ id: UUID, shown: String, folder: String, now: Date = Date()) async -> String {
        // Read off the main actor first, so every check below is one uninterrupted step.
        let file = phoneDrafts.first { $0.id == id }?.file
        let onDisk = await Task.detached { file.flatMap { PhoneTaskDraft.item(at: $0, now: now) } }.value
        guard !isPrivate(), !PrivateMode.isEnabled else { suspend(); return "В приватном режиме поручения недоступны." }
        if let warning { return warning }
        guard ready, let worker else { return "Журнал загружается. Подтверди запуск чуть позже." }
        guard !phoneDraftWasStarted(id) else { return "Это поручение уже запускалось." }
        guard let item = onDisk, item.id == id else {
            phoneDrafts.removeAll { $0.id == id }
            return "Черновик уже убран или устарел."
        }
        guard item.text == shown else {
            mergePhoneDrafts([item])
            return "Текст черновика изменился. Прочитайте его заново."
        }
        // The worker ends on a prompt over its limit; the reader's limit is the same today.
        guard item.text.utf8.count <= 8_000 else { return "Поручение слишком длинное для запуска." }
        let path = (folder.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { return "Выбери папку для поручений в настройках Алёны." }
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let job = VikJob(id: item.id, created: now, folder: url, prompt: item.text, state: .queued, resumeID: nil)
        sentPhoneDrafts.insert(item.id)
        approvedFolder = url
        worker.send("enqueue", job: job)
        return "Передаю поручение в очередь Wimm Worker."
    }

    func removePending(_ id: UUID) {
        guard pending.contains(where: { $0.id == id }) else { return }
        worker?.send("remove", id: id)
    }

    func suspend() {
        executions.suspend()
        draft = nil
        announcements.removeAll()
        approvedFolder = nil
        worker?.send("suspend")
    }

    func takeAnnouncement() -> String? {
        announcements.isEmpty ? nil : announcements.removeFirst()
    }
}
