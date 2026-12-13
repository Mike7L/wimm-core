import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

enum VikTaskCommand: Equatable {
    case draft(String, continuing: Bool), start, status, cancel

    static func parse(_ text: String) -> Self? {
        let name = #"(?:anti[\s-]*gravity|анти[\s-]*гравити)"#
        let end = #"[\s.!?]*$"#
        func match(_ prefix: String, _ suffix: String) -> Range<String.Index>? {
            text.range(of: "(?iu)^" + prefix + #"\s+"# + name + suffix, options: .regularExpression)
        }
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
}

struct VikJob: Codable, Identifiable {
    enum State: String, Codable {
        case running = "В работе", answered = "Получен ответ", failed = "Ошибка"
        case cancelled = "Отменено", interrupted = "Прервано"
    }
    let id: UUID
    let created: Date
    let folder: URL
    let prompt: String
    var state: State
    var conversation: String?
    var report = ""

    var summary: String {
        if state == .running { return "Antigravity работает." }
        guard state == .answered else { return report }
        let excerpt = String(report.prefix(320))
        return "Ответ Antigravity. " + excerpt + (excerpt == report ? "" : "… Полный текст в панели Алёны.")
    }
}

/// One active assignment. Only user-approved turns enter the local journal.
/// Restarting Studio never replays a possibly completed external action.
@MainActor @Observable
final class VikTasks {
    struct Draft {
        let request: VikExecution
        let date: Date
    }
    private(set) var draft: Draft?
    private(set) var jobs: [VikJob] = []
    private(set) var warning: String?
    private(set) var announcement: String?
    var running: Bool { jobs.first?.state == .running }
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private let executor: any VikExecutor
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let isPrivate: () -> Bool

    init(executor: any VikExecutor = AntigravityExecutor(), file: URL? = nil,
         isPrivate: @escaping () -> Bool) {
        self.executor = executor
        self.isPrivate = isPrivate
        self.file = file ?? StoragePaths.baseDirectory().appendingPathComponent("AgentState/VikTasks/history.json")
        guard FileManager.default.fileExists(atPath: self.file.path) else { return }
        do {
            jobs = try JSONDecoder().decode([VikJob].self, from: Data(contentsOf: self.file))
            if running {
                jobs[0].state = .interrupted
                jobs[0].report = "Studio перезапущена. Результат неизвестен. Проверь Antigravity перед повтором."
                try save()
            }
        } catch { warning = "Не удалось открыть журнал поручений. Запуск заблокирован." }
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(jobs).write(to: file, options: .atomic)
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
            cancel()
            return "Остановила Antigravity. Проверь уже внесённые изменения."
        case .status:
            if draft != nil { return "Поручение ждёт подтверждения в панели Алёны." }
            announcement = nil
            return jobs.first?.summary ?? "Поручений пока нет."
        case .draft(let text, let continuing):
            if let warning { return warning }
            guard !running else { return "Antigravity уже работает. Сначала дождись ответа или отмени поручение." }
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
            announcement = nil
            return "Подготовила поручение в папке \(url.lastPathComponent). Проверь текст в панели и подтверди запуск."
        case .start:
            guard !running, let draft else { return running ? "Antigravity уже работает." : "Нет подготовленного поручения." }
            self.draft = nil
            let request = draft.request
            guard (0...300).contains(now.timeIntervalSince(draft.date)),
                  URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() == request.folder
            else { return "Черновик устарел или папка изменилась. Повтори поручение." }
            if let warning { return warning }
            let job = VikJob(id: UUID(), created: now, folder: request.folder, prompt: request.prompt, state: .running)
            let old = jobs
            jobs = [job] + old.prefix(9)
            do { try save() }
            catch { jobs = old; return "Не удалось сохранить поручение. Запуск отменён." }
            worker = Task { [weak self, executor] in
                guard !Task.isCancelled, self?.jobs.first?.id == job.id else { return }
                guard self?.isPrivate() == false else { self?.suspend(); return }
                do {
                    try PrivateMode.checkCloudEgress(provider: "Antigravity")
                    let report = try await executor.run(request)
                    self?.finish(job.id, .answered, report.text, conversation: report.conversation)
                } catch {
                    self?.finish(job.id, .failed, ((error as? AgyError) ?? .failed).rawValue)
                }
            }
            return "Передаю поручение Antigravity. Сообщу, когда получу ответ."
        }
    }

    private func finish(_ id: UUID, _ state: VikJob.State, _ text: String, conversation: String? = nil) {
        guard running, jobs.first?.id == id else { return }
        worker = nil
        let blocked = isPrivate() || PrivateMode.isEnabled
        jobs[0].state = blocked ? .cancelled : state
        jobs[0].report = blocked ? "Остановлено в приватном режиме." : text
        jobs[0].conversation = blocked ? nil : conversation
        do { try save() } catch { warning = "Не удалось сохранить результат в журнал." }
        if !blocked, state != .cancelled { announcement = jobs[0].summary }
    }

    private func cancel() {
        guard running, let job = jobs.first else { return }
        worker?.cancel()
        finish(job.id, .cancelled, "Поручение отменено. Проверь уже внесённые изменения.")
    }

    func suspend() {
        draft = nil
        announcement = nil
        cancel()
    }

    func takeAnnouncement() -> String? {
        defer { announcement = nil }
        return announcement
    }
}
