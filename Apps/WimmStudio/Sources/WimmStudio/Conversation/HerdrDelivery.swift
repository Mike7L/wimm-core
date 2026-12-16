import CryptoKit
import Foundation
import WimmDomain
import WimmInfrastructure

/// The adapter folder (`Services/WimmExecution` with its `exchange`) on a
/// machine Herdr knows by name. Travels as `herdr://machine?dir=folder`, so a
/// record keeps its place in the same `directory` field as a local folder.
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

    var isAbsolute: Bool {
        folder.hasPrefix("/") || folder.hasPrefix("\\\\")
            || folder.range(of: "^[A-Za-z]:[\\\\/]", options: .regularExpression) != nil
    }
}

/// Herdr (`hc`) is transport only: it copies the packet, starts the host's own
/// `cli.mjs start` in a terminal that outlives the connection, and carries the
/// receipt back. The Mac sends a run id and the packet's digest; which project
/// and which executable run was fixed on the host by `cli.mjs publish`.
struct HerdrDelivery: ExecutionDelivery {
    /// One `hc` call: arguments and what is piped in; its exit status and output.
    typealias Runner = @Sendable (_ arguments: [String], _ input: Data?) throws -> (status: Int32, output: Data)
    var run: Runner = HerdrDelivery.hc

    static let hc: Runner = { arguments, input in
        guard !StoragePaths.isTestProcess else { throw ExecutionError("Herdr недоступен в тестах.") }
        return try process(arguments, input)
    }

    /// The real `hc`. A test reaches it only in the opt-in live check.
    static let process: Runner = { arguments, input in
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let tool = [home + "/.local/bin/hc", "/opt/homebrew/bin/hc", "/usr/local/bin/hc"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        else { throw ExecutionError("Не найден hc (herdr-core) на этом Mac.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), piped = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input == nil ? FileHandle.nullDevice : piped
        try process.run()
        let limit = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: limit)
        if let input {
            try? piped.fileHandleForWriting.write(contentsOf: input)
            try? piped.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        limit.cancel()
        return (process.terminationStatus, data)
    }

    private struct Reply: Decodable {
        struct Failure: Decodable { let message: String }
        struct Terminal: Decodable {
            let address, state: String
            let exit_code: Int?
        }
        let error: Failure?
        let code: Int?
        let stdout, stderr: String?
        let timed_out: Bool?
        let terminals: [Terminal]?
    }

    private func call(_ arguments: [String], input: Data? = nil) throws -> Reply {
        let result = try run(arguments, input)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: result.output) else {
            throw ExecutionError("Herdr не ответил (код \(result.status)).")
        }
        if let error = reply.error { throw ExecutionError("Herdr · " + String(error.message.prefix(300))) }
        return reply
    }

    private func place(_ directory: URL) throws -> HerdrPlace {
        guard let place = HerdrPlace(directory) else { throw ExecutionError("Не адрес компьютера в Herdr.") }
        return place
    }

    /// Runs a program on the machine without a terminal and returns what it printed.
    private func exec(_ place: HerdrPlace, cwd: Bool = true, _ program: [String]) throws -> Data {
        let reply = try call(["exec", "--json", "--on", place.machine] + (cwd ? ["--cwd", place.folder] : [])
                             + ["--"] + program)
        func text(_ field: String?) -> Data { field.flatMap { Data(base64Encoded: $0) } ?? Data() }
        guard reply.code == 0, reply.timed_out != true else {
            let said = String(decoding: text(reply.stderr), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExecutionError("\(place.machine) · " + (said.isEmpty ? "команда не выполнена" : String(said.suffix(300))))
        }
        return text(reply.stdout)
    }

    private func adapter<T: Decodable>(_ place: HerdrPlace, _ arguments: [String]) throws -> T {
        let data = try exec(place, ["node", "cli.mjs"] + arguments + ["--exchange", "exchange"])
        guard data.count <= 65536 + 16 else { throw ExecutionError("Пакет превышает лимит.") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func terminal(_ id: UUID, on place: HerdrPlace) throws -> Reply.Terminal? {
        let found = try call(["ls", "--all", "--json", "--label", "wimm.run=" + id.uuidString]).terminals ?? []
        let here = found.filter { $0.address.hasPrefix(place.machine + "/") }
        return here.first { $0.state != "finished" } ?? here.last
    }

    /// `hc` starts a relative folder from wherever its core runs, which on
    /// Windows is not the home folder. Fix the folder once, when it is chosen.
    func resolve(_ directory: URL) throws -> URL {
        let place = try place(directory)
        guard !place.isAbsolute else { return directory }
        let home = String(decoding: try exec(place, cwd: false, ["node", "-p", "require('os').homedir()"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !home.isEmpty else { throw ExecutionError("\(place.machine) не назвал домашнюю папку.") }
        return try HerdrPlace(machine: place.machine,
                              folder: home + (home.contains("\\") ? "\\" : "/") + place.folder).url
    }

    func startsRun(at directory: URL) -> Bool { true }

    func routes(at directory: URL) throws -> [ExecutionRoute] {
        try adapter(place(directory), ["routes"])
    }

    func deliver(_ request: ExecutionRequest, at directory: URL) throws {
        let place = try place(directory)
        try request.route.check(request.requiredCapabilities)
        guard try routes(at: directory).contains(request.route) else {
            throw ExecutionError("Маршрут или версия проекта изменились.")
        }
        try PrivateMode.checkCloudEgress(provider: request.route.executor)
        // An attempt that left a receipt or a terminal is never started again.
        let id = request.runID.uuidString
        let events: [ExecutionEvent] = try adapter(place, ["receipt", id])
        guard events.isEmpty else { return }
        guard try terminal(request.runID, on: place) == nil else { return }
        let data = try JSONEncoder().encode(request)
        guard data.count <= 65536 else { throw ExecutionError("Запрос слишком большой.") }
        _ = try call(["file", "write", "--json", "--on", place.machine, "--cwd", place.folder,
                      "exchange/\(id).request.json"], input: data)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        _ = try call(["run", "--bg", "--json", "--on", place.machine, "--cwd", place.folder, "--no-parent",
                      "--label", "wimm.run=" + id, "--label", "wimm.matter=" + request.matter, "--",
                      "node", "cli.mjs", "start", id, "--approval", digest, "--exchange", "exchange"])
    }

    func status(_ id: UUID, at directory: URL) throws -> [ExecutionEvent] {
        let place = try place(directory)
        let events: [ExecutionEvent] = try adapter(place, ["receipt", id.uuidString])
        guard events.isEmpty else { return events }
        guard let terminal = try terminal(id, on: place), terminal.state == "finished" else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        // It ended before the host claimed the attempt: nothing ran, and the
        // screen says why (a changed project, a route that is not published).
        let screen = (try? run(["read", terminal.address], nil)).map { String(decoding: $0.output, as: UTF8.self) } ?? ""
        let last = screen.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " · ")
        throw ExecutionLost("Запуск на \(place.machine) завершился без квитанции"
            + (terminal.exit_code.map { " (код \($0))" } ?? "") + (last.isEmpty ? "." : ". " + String(last.suffix(300))))
    }
}

/// Folder exchange for a local directory, Herdr for a machine address.
struct ExecutionRouter: ExecutionDelivery {
    var folder: any ExecutionDelivery = FolderDelivery()
    var herdr: any ExecutionDelivery = HerdrDelivery()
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
