import Foundation
import WimmInfrastructure

struct ExecutionRoute: Codable, Equatable, Sendable {
    let contractVersion: Int
    let executor, host, environment, contextSnapshot: String
    let capabilities: [String]
    var label: String { "\(executor) · \(host) · \(environment)" }

    func check(_ needed: [String]) throws {
        guard contractVersion == 1, [executor, host, environment, contextSnapshot].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 256
        }) else { throw ExecutionError("Неизвестная версия или неполный маршрут.") }
        let missing = needed.filter { !capabilities.contains($0) }
        guard missing.isEmpty else { throw ExecutionError("Недоступно на \(host): " + missing.joined(separator: ", ")) }
    }
}

struct ExecutionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ExecutionRequest: Codable, Equatable, Sendable {
    let contractVersion: Int
    let runID: UUID
    let matter: String
    let parentRunID: UUID?
    let route: ExecutionRoute
    let prompt, acceptance, context: String
    let requiredCapabilities: [String]
    let permissions: [String]
    let restrictions: [String]
}

struct ExecutionEvent: Codable, Equatable, Sendable {
    let runID: UUID
    let sequence: Int
    let state: VikJob.State
    let time: String
    let sessionID, question, result: String?
    let artifacts, evidence: [String]
}

struct ExecutionRecord: Codable, Identifiable, Sendable {
    struct Review: Codable, Sendable {
        let accepted: Bool
        let reason: String
        let date: Date
    }
    var revision = 1
    let request: ExecutionRequest
    let workspace, owner, waitingFor, reason: String
    let created: Date
    let directory: URL
    var events: [ExecutionEvent] = []
    var reviews: [Review] = []
    var id: UUID { request.runID }
    var state: VikJob.State { events.last?.state ?? .queued }
    var finished: Bool { [.answered, .failed, .cancelled, .interrupted].contains(state) }
    var summary: String {
        let text = events.last?.question ?? events.last?.result ?? state.rawValue
        return "\(request.matter) · \(request.route.executor). " + String(text.prefix(320))
    }

    mutating func merge(_ incoming: [ExecutionEvent]) throws {
        var copy = self
        for event in incoming {
            guard event.runID == id, event.sequence > 0 else { throw ExecutionError("Чужое событие.") }
            if event.sequence <= copy.events.count {
                guard copy.events[event.sequence - 1] == event else { throw ExecutionError("Конфликт событий.") }
                continue
            }
            guard !copy.finished, event.sequence == copy.events.count + 1,
                  event.state != .queued, event.state != .received,
                  ISO8601DateFormatter().date(from: event.time) != nil,
                  event.state != .answered || event.result?.isEmpty == false,
                  event.question == nil || event.state == .running,
                  event.sessionID == nil || copy.events.compactMap(\.sessionID).allSatisfy({ $0 == event.sessionID })
            else { throw ExecutionError("Нарушена последовательность или формат событий.") }
            copy.events.append(event)
        }
        if copy.events.count != events.count { copy.revision += 1 }
        self = copy
    }
}

/// The attempt ended on the host without a receipt: nothing to wait for.
struct ExecutionLost: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Delivery has no authority to choose a project or an executable: a route
/// names what its host published. A delivery that starts the run itself
/// (`startsRun`) starts only that host's fixed adapter command.
protocol ExecutionDelivery: Sendable {
    /// The place as it is stored with attempts (a relative host folder made absolute).
    func resolve(_ directory: URL) throws -> URL
    /// True when `deliver` also starts the run, so nobody confirms it on the host.
    func startsRun(at directory: URL) -> Bool
    func routes(at directory: URL) throws -> [ExecutionRoute]
    func deliver(_ request: ExecutionRequest, at directory: URL) throws
    /// Throws `CocoaError.fileReadNoSuchFile` while there is no receipt yet,
    /// `ExecutionLost` when there never will be one.
    func status(_ id: UUID, at directory: URL) throws -> [ExecutionEvent]
}

extension ExecutionDelivery {
    func resolve(_ directory: URL) throws -> URL { directory }
    func startsRun(at directory: URL) -> Bool { false }
}

struct FolderDelivery: ExecutionDelivery {
    private func read<T: Decodable>(_ url: URL, limit: Int) throws -> T {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ExecutionError("Недопустимый файл обмена.") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw ExecutionError("Пакет превышает лимит.") }
        return try JSONDecoder().decode(T.self, from: bytes)
    }

    func routes(at directory: URL) throws -> [ExecutionRoute] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.filter { $0.lastPathComponent.hasSuffix(".route.json") }
            .sorted { $0.path < $1.path }.map { try read($0, limit: 8192) }
    }

    func deliver(_ request: ExecutionRequest, at directory: URL) throws {
        try request.route.check(request.requiredCapabilities)
        guard try routes(at: directory).contains(request.route) else {
            throw ExecutionError("Маршрут или версия проекта изменились.")
        }
        let url = directory.appendingPathComponent(request.runID.uuidString + ".request.json")
        try PrivateMode.checkCloudEgress(provider: request.route.executor)
        if FileManager.default.fileExists(atPath: url.path) {
            let previous: ExecutionRequest = try read(url, limit: 65536)
            guard previous == request else { throw ExecutionError("Конфликт доставки.") }
            return
        }
        let data = try JSONEncoder().encode(request)
        guard data.count <= 65536 else { throw ExecutionError("Запрос слишком большой.") }
        try data.write(to: url, options: .atomic)
    }

    func status(_ id: UUID, at directory: URL) throws -> [ExecutionEvent] {
        try read(directory.appendingPathComponent(id.uuidString + ".events.json"), limit: 65536)
    }
}
