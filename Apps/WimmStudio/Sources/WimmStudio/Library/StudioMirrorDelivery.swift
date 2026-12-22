import AppKit
import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// One always-online mirror (a Windows machine over Tailscale,
/// `Rust/docs/windows-mirror.md`), as listed in `sync/mirror/hosts.json`.
struct MirrorHost: Codable, Equatable {
    /// What the menu calls it: `sofia-01`.
    let name: String
    /// `<rclone remote>:<folder>` of the mirror's library, as in the old
    /// `WIMM_SYNC_DEST` (a leading `rclone:` is allowed).
    let remote: String
    /// Sends Studio's personal document with each pass (default true).
    var sendsDocument: Bool?
}

/// What `wimm-worker mirror` printed for one pass (`wimm_core::mirror::Report`).
struct MirrorReport: Decodable, Equatable {
    struct Retained: Decodable, Equatable {
        let file: String
        let reason: String
    }
    let ok: Bool
    let busy: Bool
    let fetched: Int
    let delivered: Int
    let waiting: Int?
    let retained: [Retained]
    let trashRequests: Int
    let errors: [String]
}

/// Delivery state of one mirror, kept in `sync/mirror/status.json` so it
/// survives a restart and an agent can read it.
struct MirrorHostStatus: Codable, Equatable {
    var lastAttempt: Date?
    var lastSuccess: Date?
    /// Messages still in the mirror's Outbox after the last pass that could read it.
    var waiting: Int?
    /// Messages the last pass refused (invalid, conflicting): they wait for a person.
    var refused = 0
    var lastError: String?
    /// Failures in a row: one passing hiccup is no alarm.
    var failures = 0
    /// The first failure of the current outage.
    var failingSince: Date?
    /// The current outage was already shown in the HUD.
    var alerted = false
}

/// Delivery between this Mac and its mirrors, run by Studio instead of the
/// old `com.wimm.sync-mirror*` launchd jobs: every two minutes, one pass per
/// mirror, one pass at a time. A pass takes in what the mirror queued in its
/// `Outbox/` (notes, recordings, trash requests) and sends the Mac's
/// sidecars, text notes and document back. The work is Rust's
/// (`wimm-worker mirror`); this class schedules it and keeps the status the
/// menu shows. With no `sync/mirror/hosts.json` it does nothing. Light mode too.
@MainActor
@Observable
final class StudioMirrorDelivery {
    nonisolated static let interval: TimeInterval = 120
    nonisolated static let launchDelay: TimeInterval = 30
    /// No success for this long (and two failures in a row) shows in the HUD.
    nonisolated static let alarmAfter: TimeInterval = 15 * 60
    /// A pass that runs longer is stopped; the next one starts over.
    nonisolated static let passTimeout: TimeInterval = 10 * 60

    typealias Runner = @Sendable (_ host: MirrorHost, _ library: URL, _ document: URL?) async -> Result<MirrorReport, Error>

    private(set) var hosts: [MirrorHost] = []
    private(set) var statuses: [String: MirrorHostStatus] = [:]
    private(set) var isRunning = false

    @ObservationIgnored private let library: URL
    @ObservationIgnored private let document: () -> URL?
    @ObservationIgnored private let runner: Runner
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored var onAlarm: (@MainActor (String) -> Void)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var again = false

    init(library: URL = StoragePaths.baseDirectory(),
         document: @escaping () -> URL? = { PersonalDocumentLocation.current() },
         runner: Runner? = nil,
         now: @escaping () -> Date = Date.init) {
        self.library = library
        self.document = document
        self.runner = runner ?? { await MirrorHelper.run(host: $0, library: $1, document: $2) }
        self.now = now
        hosts = (try? Self.loadHosts(library: library)) ?? []
        statuses = Self.loadStatuses(library: library)
    }

    static func directory(library: URL) -> URL {
        library.appendingPathComponent("sync/mirror", isDirectory: true)
    }

    static func loadHosts(library: URL) throws -> [MirrorHost] {
        let url = directory(library: library).appendingPathComponent("hosts.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        struct File: Decodable { let hosts: [MirrorHost] }
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).hosts
    }

    private static func coder() -> (JSONEncoder, JSONDecoder) {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        decoder.dateDecodingStrategy = .iso8601
        return (encoder, decoder)
    }

    static func loadStatuses(library: URL) -> [String: MirrorHostStatus] {
        let url = directory(library: library).appendingPathComponent("status.json")
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? coder().1.decode([String: MirrorHostStatus].self, from: data)) ?? [:]
    }

    private func saveStatuses() {
        let dir = Self.directory(library: library)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Self.coder().0.encode(statuses).write(to: dir.appendingPathComponent("status.json"), options: .atomic)
        } catch {
            log("[Mirror] status not saved: \(error)")
        }
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.deliver() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchDelay) { [weak self] in
            guard self?.timer != nil else { return }
            self?.deliver()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// One pass over every mirror; a call during a pass runs one more after it.
    func deliver() {
        guard !isRunning else {
            again = true
            return
        }
        do {
            hosts = try Self.loadHosts(library: library)
        } catch {
            log("[Mirror] sync/mirror/hosts.json unreadable: \(error)")
            return
        }
        guard !hosts.isEmpty else { return }
        isRunning = true
        let (hosts, library, document, runner) = (self.hosts, self.library, self.document(), self.runner)
        Task { @MainActor [weak self] in
            for host in hosts {
                let sent = host.sendsDocument == false ? nil : document
                let result = await Task.detached(priority: .utility) { await runner(host, library, sent) }.value
                self?.record(result, for: host)
            }
            guard let self else { return }
            self.isRunning = false
            if self.again {
                self.again = false
                self.deliver()
            }
        }
    }

    func record(_ result: Result<MirrorReport, Error>, for host: MirrorHost) {
        let time = now()
        var status = statuses[host.name] ?? MirrorHostStatus()
        status.lastAttempt = time
        switch result {
        case .success(let report) where report.busy:
            return
        case .success(let report):
            // Queue and refusals are known only from a pass that read the Outbox.
            if let waiting = report.waiting {
                status.waiting = waiting
                status.refused = report.retained.count
            }
            for item in report.retained {
                log("[Mirror] \(host.name) refused \(item.file): \(item.reason)")
            }
            log("[Mirror] \(host.name) fetched=\(report.fetched) delivered=\(report.delivered) "
                + "waiting=\(report.waiting.map(String.init) ?? "?") trash=\(report.trashRequests) "
                + "errors=\(report.errors.count)")
            if report.ok {
                status.lastSuccess = time
                status.lastError = nil
                status.failures = 0
                status.failingSince = nil
                status.alerted = false
            } else {
                status.lastError = report.errors.joined(separator: "; ")
                status.failures += 1
            }
        case .failure(let error):
            log("[Mirror] \(host.name) pass failed: \(error)")
            status.lastError = "\(error)"
            status.failures += 1
        }
        if status.failures > 0, status.failingSince == nil { status.failingSince = time }
        if status.failures >= 2, !status.alerted, let since = status.failingSince,
           time.timeIntervalSince(since) >= Self.alarmAfter {
            status.alerted = true
            let outage = time.timeIntervalSince(status.lastSuccess ?? since)
            onAlarm?("Зеркало \(host.name): нет доставки \(Self.age(outage)). " + (status.lastError ?? ""))
        }
        statuses[host.name] = status
        saveStatuses()
    }

    /// One line per mirror for the menu.
    func summary(at time: Date? = nil) -> [String] {
        let time = time ?? now()
        guard !hosts.isEmpty else { return ["Зеркала не настроены (sync/mirror/hosts.json)"] }
        return hosts.map { host in
            let status = statuses[host.name] ?? MirrorHostStatus()
            var parts: [String] = []
            if let success = status.lastSuccess {
                parts.append("доставлено \(Self.age(time.timeIntervalSince(success))) назад")
            } else {
                parts.append(status.lastAttempt == nil ? "ещё не было прохода" : "ни одной доставки")
            }
            if let waiting = status.waiting { parts.append("в очереди \(waiting)") }
            if status.refused > 0 { parts.append("не принято \(status.refused)") }
            if status.failures > 0, let error = status.lastError {
                parts.append("ошибка: \(String(error.prefix(120)))")
            }
            return "\(host.name): " + parts.joined(separator: ", ")
        }
    }

    static func age(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "меньше минуты" }
        if minutes < 60 { return "\(minutes) мин" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) ч" }
        return "\(hours / 24) дн"
    }
}

/// Runs `wimm-worker mirror` from the app bundle (a test names its own build
/// in `WIMM_TEST_WORKER`): the request on stdin, one JSON report on stdout.
enum MirrorHelper {
    struct Request: Encodable {
        let library: String
        let remote: String
        let document: String?
    }

    static func executable() -> URL? {
        if StoragePaths.isTestProcess {
            return ProcessInfo.processInfo.environment["WIMM_TEST_WORKER"].map(URL.init(fileURLWithPath:))
        }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/wimm-worker")
    }

    static func run(host: MirrorHost, library: URL, document: URL?) async -> Result<MirrorReport, Error> {
        guard let binary = executable(), FileManager.default.isExecutableFile(atPath: binary.path) else {
            return .failure(MirrorError("нет wimm-worker в Studio"))
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["mirror"]
        // rclone signs in through ssh-agent: SSH_AUTH_SOCK has to reach it.
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH", "SSH_AUTH_SOCK", "RCLONE_CONFIG",
             "WIMM_TEST_MODE"].contains($0.key)
        }
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            let request = Request(library: library.path, remote: host.remote, document: document?.path)
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request))
            try input.fileHandleForWriting.close()
        } catch {
            if process.isRunning { process.terminate() }
            return .failure(error)
        }
        let deadline = Task.detached {
            try await Task.sleep(for: .seconds(StudioMirrorDelivery.passTimeout))
            if process.isRunning { process.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationStatus == 0 else {
            return .failure(MirrorError(process.terminationReason == .uncaughtSignal
                ? "проход прерван через \(Int(StudioMirrorDelivery.passTimeout / 60)) мин"
                : "wimm-worker mirror завершился с кодом \(process.terminationStatus)"))
        }
        do {
            return .success(try JSONDecoder().decode(MirrorReport.self, from: data))
        } catch {
            return .failure(MirrorError("непонятный ответ wimm-worker mirror"))
        }
    }
}

struct MirrorError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The "Зеркала" submenu of a light Studio, which has no SwiftUI menus:
/// rebuilt each time it opens.
@MainActor
final class MirrorMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu(title: "Зеркала")
    private let delivery: StudioMirrorDelivery

    init(delivery: StudioMirrorDelivery) {
        self.delivery = delivery
        super.init()
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for line in delivery.summary() {
            menu.addItem(NSMenuItem(title: line, action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())
        let now = NSMenuItem(title: "Доставить сейчас", action: #selector(deliverNow), keyEquivalent: "")
        now.target = self
        menu.addItem(now)
    }

    @objc private func deliverNow() { delivery.deliver() }
}
