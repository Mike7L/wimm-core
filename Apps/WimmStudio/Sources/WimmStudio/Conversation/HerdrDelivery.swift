import Foundation
import WimmDomain
import WimmInfrastructure

/// The adapter folder (`Services/WimmExecution` with its `exchange`) on a
/// machine Herdr knows by name. Travels as `herdr://machine?dir=folder`, so a
/// record keeps its place in the same `directory` field as a local folder.
/// The worker checks the same rules again before anything reaches `hc`.
struct HerdrPlace: Equatable, Sendable {
    static let scheme = "herdr"
    let machine, folder: String

    init(machine: String, folder: String) throws {
        let machine = machine.trimmingCharacters(in: .whitespaces)
        let folder = folder.trimmingCharacters(in: .whitespaces)
        guard machine.range(of: "^[a-z0-9_-]{1,32}$", options: .regularExpression) != nil,
              !folder.isEmpty, folder.utf8.count <= 512, !folder.hasPrefix("-"),
              !folder.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ExecutionError("Укажи имя компьютера из Herdr и папку адаптера на нём.") }
        self.machine = machine
        self.folder = folder
    }

    init?(_ url: URL) {
        guard url.scheme == Self.scheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let machine = parts.host,
              let folder = parts.queryItems?.first(where: { $0.name == "dir" })?.value,
              let place = try? HerdrPlace(machine: machine, folder: folder) else { return nil }
        self = place
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = machine
        parts.queryItems = [URLQueryItem(name: "dir", value: folder)]
        return parts.url!
    }
}

/// Studio's questions to Herdr, waiting for the worker's answers. Herdr itself
/// (`hc`, the start-once rule, the packet's digest) is the worker's
/// (`Rust/crates/wimm-worker/src/herdr.rs`); this is the only code that writes
/// a `herdr` command into the worker's pipe.
final class HerdrLink: @unchecked Sendable {
    struct Ask: Encodable {
        let action, machine, folder: String
        var id: String?
        var request: ExecutionRequest?
    }
    private struct Command: Encodable {
        var op = "herdr"
        let call: Int
        let ask: Ask
    }
    private struct Failure: Decodable { let kind, message: String }
    private struct Reply<Body: Decodable>: Decodable { let ok: Body? }
    /// What every answer has, whatever it carries: the refusal and the worker's own clock.
    private struct Cover: Decodable {
        struct Timing: Decodable {
            struct Step: Decodable {
                let step: String
                let ms: Int
            }
            let ms: Int
            let steps: [Step]
        }
        let error: Failure?
        let timing: Timing?
    }
    private final class Slot {
        let done = DispatchSemaphore(value: 0)
        var line: Data?
    }
    /// One `hc` call is stopped by the worker at 90 s; a start makes five.
    static let patience: TimeInterval = 600

    private let lock = NSLock()
    private var write: ((Data) -> Void)?
    private var waiting: [Int: Slot] = [:]
    private var last = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The worker is running: `write` puts one line into its pipe.
    func connect(_ write: @escaping (Data) -> Void) { locked { self.write = write } }

    /// The worker is gone: nobody waits for it any longer.
    func disconnect() {
        let left = locked { () -> [Slot] in
            write = nil
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        left.forEach { $0.done.signal() }
    }

    /// A `herdr` line from the worker, on its reader thread.
    func answer(_ call: Int, _ line: Data) {
        guard let slot = locked({ waiting.removeValue(forKey: call) }) else { return }
        slot.line = line
        slot.done.signal()
    }

    /// Blocks until the worker answers. A question that carries a packet is
    /// refused here in private mode, before a byte of it is written.
    func ask<Body: Decodable>(_ ask: Ask) throws -> Body {
        if let request = ask.request { try PrivateMode.checkCloudEgress(provider: request.route.executor) }
        let call = locked { () -> Int in
            last += 1
            return last
        }
        var data = try JSONEncoder().encode(Command(call: call, ask: ask))
        data.append(10)
        let slot = Slot()
        let write = locked { () -> ((Data) -> Void)? in
            if self.write != nil { waiting[call] = slot }
            return self.write
        }
        guard let write else { throw ExecutionError("Нет связи с Wimm Worker.") }
        let asked = Date()
        write(data)
        guard slot.done.wait(timeout: .now() + Self.patience) == .success else {
            locked { _ = waiting.removeValue(forKey: call) }
            throw ExecutionError("Wimm Worker не ответил про Herdr.")
        }
        guard let line = slot.line else { throw ExecutionError("Нет связи с Wimm Worker.") }
        let cover = try JSONDecoder().decode(Cover.self, from: line)
        Self.note(ask, cover, wall: Date().timeIntervalSince(asked))
        if let error = cover.error {
            switch error.kind {
            case "pending": throw CocoaError(.fileReadNoSuchFile)
            case "lost": throw ExecutionLost(error.message)
            case "format": throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: error.message])
            default: throw ExecutionError(error.message)
            }
        }
        guard let body = try JSONDecoder().decode(Reply<Body>.self, from: line).ok else {
            throw ExecutionError("Wimm Worker ответил не по протоколу.")
        }
        return body
    }

    /// Where the time of a question went: one line, no packet text. A receipt
    /// that is simply not there yet is asked about every second, so that
    /// question is written down only when it was slow.
    private static func note(_ ask: Ask, _ cover: Cover, wall: TimeInterval) {
        let wall = Int(wall * 1000)
        guard ask.action != "status" || wall >= 1000 || !["pending", nil].contains(cover.error?.kind) else { return }
        var line = "[Herdr] \(ask.action) machine=\(ask.machine) wall_ms=\(wall)"
        if let id = ask.id ?? ask.request?.runID.uuidString { line += " run=\(id)" }
        if let timing = cover.timing {
            line += " worker_ms=\(timing.ms)" + timing.steps.map { " \($0.step)_ms=\($0.ms)" }.joined()
        }
        if let kind = cover.error?.kind { line += " result=\(kind)" }
        log(line)
    }
}

/// Herdr for `ExecutionDesk`: every call is the worker's. What stays here is
/// the place's address and the typed answers of the contract.
struct HerdrDelivery: ExecutionDelivery {
    let link: HerdrLink

    private struct Resolved: Decodable { let folder: String }
    private struct Routes: Decodable { let routes: [ExecutionRoute] }
    private struct Events: Decodable { let events: [ExecutionEvent] }
    private struct Done: Decodable {}

    private func ask<Body: Decodable>(_ action: String, _ directory: URL, id: UUID? = nil,
                                      request: ExecutionRequest? = nil) throws -> Body {
        guard let place = HerdrPlace(directory) else { throw ExecutionError("Не адрес компьютера в Herdr.") }
        return try link.ask(.init(action: action, machine: place.machine, folder: place.folder,
                                  id: id?.uuidString, request: request))
    }

    func resolve(_ directory: URL) throws -> URL {
        let found: Resolved = try ask("resolve", directory)
        guard let place = HerdrPlace(directory), place.folder != found.folder else { return directory }
        return try HerdrPlace(machine: place.machine, folder: found.folder).url
    }

    func startsRun(at directory: URL) -> Bool { true }

    func routes(at directory: URL) throws -> [ExecutionRoute] {
        let found: Routes = try ask("routes", directory)
        return found.routes
    }

    func deliver(_ request: ExecutionRequest, at directory: URL) throws {
        let _: Done = try ask("deliver", directory, request: request)
    }

    func status(_ id: UUID, at directory: URL) throws -> [ExecutionEvent] {
        let found: Events = try ask("status", directory, id: id)
        return found.events
    }
}

/// Folder exchange for a local directory, Herdr for a machine address.
struct ExecutionRouter: ExecutionDelivery {
    var folder: any ExecutionDelivery = FolderDelivery()
    var herdr: any ExecutionDelivery
    private func pick(_ directory: URL) -> any ExecutionDelivery {
        directory.scheme == HerdrPlace.scheme ? herdr : folder
    }
    func resolve(_ directory: URL) throws -> URL { try pick(directory).resolve(directory) }
    func startsRun(at directory: URL) -> Bool { pick(directory).startsRun(at: directory) }
    func routes(at directory: URL) throws -> [ExecutionRoute] { try pick(directory).routes(at: directory) }
    func deliver(_ request: ExecutionRequest, at directory: URL) throws {
        try pick(directory).deliver(request, at: directory)
    }
    func status(_ id: UUID, at directory: URL) throws -> [ExecutionEvent] { try pick(directory).status(id, at: directory) }
}
