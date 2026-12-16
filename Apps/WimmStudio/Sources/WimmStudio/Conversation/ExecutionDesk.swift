import Foundation
import Observation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

@MainActor @Observable
final class ExecutionDesk {
    struct Draft {
        var number = ""
        var prompt = ""
        var acceptance = ""
        var owner = ""
        var waitingFor = ""
        var reason = ""
        var context = ""
        var tests = false
        var continuing = false
    }

    private(set) var history: [ExecutionRecord] = []
    private(set) var routes: [ExecutionRoute] = []
    private(set) var directory: URL?
    private(set) var busy = false
    var notice = ""
    private(set) var checked: UUID?
    @ObservationIgnored private let delivery: any ExecutionDelivery
    @ObservationIgnored private var outgoing: UUID?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored weak var tasks: VikTasks?
    /// Attempts whose receipt is fetched without a button (a delivery that starts the run).
    @ObservationIgnored private var watched: Set<UUID> = []
    /// The longest pause between two questions about one receipt.
    @ObservationIgnored var watchInterval: Duration = .seconds(10)
    /// Past this age an attempt is checked only by the button (the host stops a run at 30 minutes).
    static let watchLimit: TimeInterval = 40 * 60

    init(delivery: any ExecutionDelivery) { self.delivery = delivery }

    /// True when handing the request over also starts the run on that computer.
    var startsRuns: Bool { directory.map(delivery.startsRun(at:)) ?? false }

    func suspend() {
        checked = nil
        generation = UUID()
        outgoing = nil
        busy = false
        notice = ""
    }

    func receive(_ record: ExecutionRecord, restoring: Bool) {
        let new = !history.contains { $0.id == record.id }
        if new { history.insert(record, at: 0) }
        else if let i = history.firstIndex(where: { $0.id == record.id }) { history[i] = record }
        guard !restoring else { return watch(record) }
        busy = false
        guard tasks?.canExchange == true else { return }
        if outgoing == record.id {
            outgoing = nil
            send(record)
        } else if record.reviews.isEmpty, record.events.last != nil,
                  latest(record.request.matter, workspace: record.workspace)?.id == record.id {
            tasks?.announceExecution(record.summary)
        }
    }

    func latest(_ matter: String, workspace: String) -> ExecutionRecord? {
        history.first { $0.workspace == workspace && $0.request.matter == matter }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                      then: @escaping (T) throws -> Void) {
        guard !busy, tasks?.canExchange == true else { return }
        busy = true
        notice = ""
        let token = generation
        Task {
            let result = await Task.detached(priority: .utility) { Result { try operation() } }.value
            guard token == generation else { return }
            busy = false
            guard tasks?.canExchange == true else { return }
            do { try then(result.get()) } catch { notice = error.localizedDescription }
        }
    }

    func discover(_ url: URL) {
        guard !busy else { return }
        routes = []
        directory = nil
        perform({ [delivery] in
            let place = try delivery.resolve(url)
            return (place, try delivery.routes(at: place))
        }) { place, list in
            self.directory = place
            self.routes = list
            if list.isEmpty { self.notice = "Нет описаний маршрутов." }
        }
    }

    private func save(_ record: ExecutionRecord) throws {
        guard !busy, let tasks, tasks.canExchange,
              try JSONEncoder().encode(record).count < 480 * 1024 else {
            throw ExecutionError("Журнал недоступен или запись слишком велика.")
        }
        busy = true
        tasks.persistExecution(record)
    }

    func submit(_ draft: Draft, route: ExecutionRoute, workspace: String, document: String, replacing: UUID? = nil) {
        guard !busy, tasks?.canExchange == true else { return }
        do {
            guard let directory, routes.contains(route), !workspace.isEmpty,
                  let number = SecretaryOpenItems.number(draft.number), number > 0,
                  SecretaryOpenItems.numbers(in: document).contains(number) else {
                throw ExecutionError("Выбери маршрут и открытое дело текущего документа.")
            }
            guard [draft.prompt, draft.acceptance, draft.owner].allSatisfy({
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }), draft.waitingFor.isEmpty == draft.reason.isEmpty,
            draft.prompt.utf8.count <= 8000, draft.context.utf8.count <= 32000,
            [draft.acceptance, draft.owner, draft.reason, draft.waitingFor].allSatisfy({ $0.utf8.count <= 2000 })
            else { throw ExecutionError("Проверь поручение, критерий, ответственного, причину ожидания и длину полей.") }
            let matter = "D\(number)"
            let previous = latest(matter, workspace: workspace)
            if let previous, !previous.finished, replacing != previous.id || checked != previous.id {
                refresh(previous, supersede: true)
                return
            }
            guard !draft.continuing || previous != nil else {
                throw ExecutionError("Нет предыдущей попытки по этому делу.")
            }
            let required = draft.tests ? ["analysis", "readOnly", "tests"] : ["analysis", "readOnly"]
            try route.check(required)
            let request = ExecutionRequest(contractVersion: 1, runID: UUID(), matter: matter,
                parentRunID: draft.continuing ? previous?.id : nil, route: route,
                prompt: draft.prompt, acceptance: draft.acceptance, context: draft.context,
                requiredCapabilities: required, permissions: draft.tests ? ["read", "test"] : ["read"],
                restrictions: ["noProjectWrites"])
            guard try JSONEncoder().encode(request).count <= 65536 else { throw ExecutionError("Запрос слишком большой.") }
            let record = ExecutionRecord(request: request, workspace: workspace, owner: draft.owner,
                waitingFor: draft.waitingFor, reason: draft.reason, created: Date(), directory: directory)
            try save(record)
            checked = nil
            outgoing = request.runID
        } catch { notice = error.localizedDescription }
    }

    private func send(_ record: ExecutionRecord) {
        perform({ [delivery] in try delivery.deliver(record.request, at: record.directory) }) {
            let host = record.request.route.host
            guard self.delivery.startsRun(at: record.directory) else {
                self.notice = "Пакет \(record.request.matter) записан в папку обмена. Запуск подтверждается на \(host)."
                return
            }
            self.notice = "\(record.request.matter) запущено на \(host). Результат придёт сам."
            self.watch(record)
        }
    }

    private typealias Receipt = (events: [ExecutionEvent], lost: String?)

    private func receipt(_ record: ExecutionRecord) -> @Sendable () throws -> Receipt {
        { [delivery] in
            do { return (try delivery.status(record.id, at: record.directory), nil) }
            catch CocoaError.fileReadNoSuchFile { return ([], nil) }
            catch let lost as ExecutionLost { return ([], lost.localizedDescription) }
        }
    }

    /// Fetches the receipt of a started attempt until it is final. Never takes
    /// `busy` for the wait itself, so the form stays usable meanwhile.
    private func watch(_ record: ExecutionRecord) {
        let id = record.id
        guard !record.finished, delivery.startsRun(at: record.directory), watched.insert(id).inserted else { return }
        Task { [weak self] in
            while let self, await self.poll(id) {}
            self?.watched.remove(id)
        }
    }

    /// The pause before the next question about a receipt. A young attempt is
    /// asked about every second, so a short run's answer is seen within about a
    /// second of the host writing it; an older one ever more rarely (a sixtieth
    /// of its age), never past `ceiling`.
    nonisolated static func pause(age: TimeInterval, ceiling: Duration) -> Duration {
        min(ceiling, .milliseconds(Int(max(1, min(age, 3600) / 60) * 1000)))
    }

    /// One line when a receipt brings something new: how long after «Запустить»
    /// it was seen and, once final, how long the host itself worked.
    private func note(_ record: ExecutionRecord) {
        var line = "[Execution] receipt run=\(record.id.uuidString) matter=\(record.request.matter) events=\(record.events.count)"
            + " since_start_ms=\(Int(-record.created.timeIntervalSinceNow * 1000))"
        let times = record.events.compactMap { ISO8601DateFormatter().date(from: $0.time) }
        if record.finished, let first = times.first, let last = times.last {
            line += " final=1 host_ms=\(Int(last.timeIntervalSince(first) * 1000))"
        }
        log(line)
    }

    private func poll(_ id: UUID) async -> Bool {
        let age = history.first(where: { $0.id == id }).map { -$0.created.timeIntervalSinceNow } ?? 0
        try? await Task.sleep(for: Self.pause(age: age, ceiling: watchInterval))
        guard let record = history.first(where: { $0.id == id }), !record.finished,
              record.created.timeIntervalSinceNow > -Self.watchLimit else { return false }
        guard !busy, tasks?.canExchange == true else { return true }
        let fetch = receipt(record)
        let result = await Task.detached(priority: .utility) { Result { try fetch() } }.value
        guard !busy, tasks?.canExchange == true,
              history.first(where: { $0.id == id })?.revision == record.revision else { return true }
        do {
            let (events, lost) = try result.get()
            if let lost {
                notice = lost
                checked = id
                return false
            }
            var updated = record
            try updated.merge(events)
            if updated.revision != record.revision {
                try save(updated)
                note(updated)
            }
            return true
        } catch let error as ExecutionError {
            notice = error.localizedDescription
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func refresh(_ record: ExecutionRecord, supersede: Bool = false) {
        guard history.first(where: { $0.id == record.id })?.revision == record.revision else { return }
        checked = nil
        perform(receipt(record)) { events, lost in
            if events.isEmpty {
                self.checked = record.id
                self.notice = lost ?? "Нет подтверждения с компьютера. Проверь журнал на нём. Замена может привести к параллельному запуску."
                return
            }
            var updated = record
            try updated.merge(events)
            if updated.revision != record.revision { try self.save(updated) }
            self.checked = updated.finished ? nil : updated.id
            self.notice = supersede ? (updated.finished ? "Статус обновлён. Подтверди новую попытку." :
                "Предыдущая попытка ещё активна. Дождись результата или подтверди замену отдельно.") : "Статус проверен."
        }
    }

    func redeliver(_ record: ExecutionRecord) {
        guard record.events.isEmpty, latest(record.request.matter, workspace: record.workspace)?.id == record.id else { return }
        perform(receipt(record)) { events, lost in
            if let lost {
                self.checked = record.id
                self.notice = lost
            } else if events.isEmpty { self.send(record) }
            else {
                var updated = record
                try updated.merge(events)
                try self.save(updated)
            }
        }
    }

    func review(_ record: ExecutionRecord, accepted: Bool, reason: String) {
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reason.utf8.count <= 2000 else {
            notice = "Опиши проверку результата (до 2000 байт)."
            return
        }
        guard record.state == .answered,
              latest(record.request.matter, workspace: record.workspace)?.id == record.id else { return }
        var updated = record
        updated.revision += 1
        updated.reviews.append(.init(accepted: accepted, reason: reason, date: Date()))
        do { try save(updated) } catch { notice = error.localizedDescription }
    }
}
