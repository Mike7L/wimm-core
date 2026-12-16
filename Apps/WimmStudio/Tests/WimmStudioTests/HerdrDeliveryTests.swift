import CryptoKit
import Foundation
import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// The other computer for a test: the fake `hc` of the worker's own tests
/// (`Rust/crates/wimm-worker/tests/fake_hc.sh`) in a folder of its own. No network.
private struct FakeHost {
    let dir: URL
    var tool: URL { dir.appendingPathComponent("hc") }

    init(_ dir: URL, routes: [ExecutionRoute]) throws {
        self.dir = dir
        let source = ProcessInfo.processInfo.environment["WIMM_FAKE_HC"].map(URL.init(fileURLWithPath:))
            ?? URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../Rust/crates/wimm-worker/tests/fake_hc.sh").standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        try JSONEncoder().encode(routes).write(to: dir.appendingPathComponent("routes.json"))
    }

    /// Writes one of the script's state files, or removes it.
    func set(_ name: String, _ text: String?) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let text { try Data(text.utf8).write(to: url, options: .atomic) }
        else { try? FileManager.default.removeItem(at: url) }
    }
    func receipt(_ id: UUID, _ events: [ExecutionEvent]) throws {
        try set("events/\(id.uuidString).json", String(decoding: JSONEncoder().encode(events), as: UTF8.self))
    }
    func file(_ path: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent("files/" + path)) }
    var calls: [[String]] {
        ((try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
    }
    var starts: Int { calls.filter { $0.first == "run" }.count }
}

@MainActor
final class HerdrDeliveryTests: XCTestCase {
    let dir = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
    let route = ExecutionRoute(contractVersion: 1, executor: "fixture", host: "Box", environment: "demo",
                               contextSnapshot: "v1", capabilities: ["readOnly", "analysis"])
    private func eventually(_ done: @escaping () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timeout", line: line)
    }
    private func receipt(_ id: UUID, _ state: VikJob.State, _ n: Int) -> ExecutionEvent {
        ExecutionEvent(runID: id, sequence: n, state: state, time: "2026-01-01T10:30:00Z", sessionID: nil,
                       question: nil, result: state == .answered ? "done" : nil, artifacts: [], evidence: ["fixture"])
    }
    private func request(_ route: ExecutionRoute) -> ExecutionRequest {
        ExecutionRequest(contractVersion: 1, runID: UUID(), matter: "D12", parentRunID: nil, route: route,
                         prompt: "check", acceptance: "proof", context: "", requiredCapabilities: ["analysis", "readOnly"],
                         permissions: ["read"], restrictions: ["noProjectWrites"])
    }

    func testReceiptIsAskedOftenFirstThenRarely() {
        let ceiling = Duration.seconds(10)
        XCTAssertEqual(ExecutionDesk.pause(age: 0, ceiling: ceiling), .seconds(1))
        XCTAssertEqual(ExecutionDesk.pause(age: 59, ceiling: ceiling), .seconds(1))
        XCTAssertEqual(ExecutionDesk.pause(age: 180, ceiling: ceiling), .seconds(3))
        XCTAssertEqual(ExecutionDesk.pause(age: 599, ceiling: ceiling), .milliseconds(9983))
        XCTAssertEqual(ExecutionDesk.pause(age: 40 * 60, ceiling: ceiling), ceiling)
        XCTAssertEqual(ExecutionDesk.pause(age: -5, ceiling: ceiling), .seconds(1))
        XCTAssertEqual(ExecutionDesk.pause(age: .infinity, ceiling: ceiling), ceiling)
        XCTAssertEqual(ExecutionDesk.pause(age: 30, ceiling: .milliseconds(20)), .milliseconds(20))
    }

    func testPlace() throws {
        let place = try HerdrPlace(machine: "sofia-01", folder: "C:\\Users\\User\\Projects\\wimm adapter")
        XCTAssertEqual(HerdrPlace(place.url), place)
        XCTAssertThrowsError(try HerdrPlace(machine: "Bad Name", folder: "x"))
        XCTAssertThrowsError(try HerdrPlace(machine: "box", folder: "--cwd"))
        XCTAssertNil(HerdrPlace(URL(fileURLWithPath: "/tmp/exchange")))
    }

    /// A worker of its own with the given `hc`, and the delivery that asks it.
    private func connect(hc: URL?) throws -> (HerdrDelivery, WimmWorker) {
        let link = HerdrLink()
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let worker = try WimmWorker(file: dir.appendingPathComponent("\(UUID()).json"), fixture: fixture,
                                    hc: hc, herdr: link) { _ in }
        return (HerdrDelivery(link: link), worker)
    }

    /// The same path as Studio: `HerdrDelivery` asks the worker, the worker runs `hc` (the fake).
    func testDeliveryStartsOnceAndReadsTheReceipt() throws {
        let host = try FakeHost(dir.appendingPathComponent("host"), routes: [route])
        let (delivery, worker) = try connect(hc: host.tool)
        defer { withExtendedLifetime(worker) {} }
        let place = try delivery.resolve(HerdrPlace(machine: "box", folder: "adapter").url)
        XCTAssertEqual(HerdrPlace(place)?.folder, "C:\\Users\\Test\\adapter")
        XCTAssertEqual(try delivery.resolve(place), place)
        XCTAssertTrue(delivery.startsRun(at: place))
        XCTAssertEqual(try delivery.routes(at: place), [route])

        let stale = ExecutionRoute(contractVersion: 1, executor: "fixture", host: "Box", environment: "demo",
                                   contextSnapshot: "v2", capabilities: route.capabilities)
        XCTAssertThrowsError(try delivery.deliver(request(stale), at: place)) {
            XCTAssertTrue($0 is ExecutionError && $0.localizedDescription.contains("Маршрут"), $0.localizedDescription)
        }
        XCTAssertEqual(host.starts, 0)

        // Private mode stops a start in Studio: nothing is asked of the worker, nothing reaches `hc`.
        let request = request(route)
        let id = request.runID.uuidString
        let before = host.calls.count
        let mode = ProcessInfo.processInfo.environment["WIMM_PRIVATE_MODE"]
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        XCTAssertThrowsError(try delivery.deliver(request, at: place)) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        if let mode { setenv("WIMM_PRIVATE_MODE", mode, 1) } else { unsetenv("WIMM_PRIVATE_MODE") }
        XCTAssertEqual(host.calls.count, before)
        XCTAssertNil(host.file("exchange/\(id).request.json"))

        try delivery.deliver(request, at: place)
        let packet = try XCTUnwrap(host.file("exchange/\(id).request.json"))
        XCTAssertEqual(try JSONDecoder().decode(ExecutionRequest.self, from: packet), request)
        let digest = SHA256.hash(data: packet).map { String(format: "%02x", $0) }.joined()
        let start = try XCTUnwrap(host.calls.last { $0.first == "run" })
        XCTAssertEqual(Array(start.suffix(9)), ["--", "node", "cli.mjs", "start", id, "--approval", digest, "--exchange", "exchange"])
        XCTAssertTrue(start.contains("wimm.run=" + id) && start.contains("wimm.matter=D12") && start.contains("--bg"))
        try delivery.deliver(request, at: place)
        XCTAssertEqual(host.starts, 1)

        XCTAssertThrowsError(try delivery.status(request.runID, at: place)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        try host.set("terminals/" + id, "finished 1\n")
        try host.set("screen", "Unsupported route or stale snapshot\n")
        XCTAssertThrowsError(try delivery.status(request.runID, at: place)) {
            XCTAssertTrue($0 is ExecutionLost)
            XCTAssertTrue($0.localizedDescription.contains("код 1") && $0.localizedDescription.contains("stale snapshot"))
        }
        try host.receipt(request.runID, [receipt(request.runID, .running, 1), receipt(request.runID, .answered, 2)])
        XCTAssertEqual(try delivery.status(request.runID, at: place).map(\.sequence), [1, 2])
        try delivery.deliver(request, at: place)
        XCTAssertEqual(host.starts, 1)

        // What the host prints is checked against the contract here, as before.
        try host.set("events/\(id).json", #"[{"runID":"not an id"}]"#)
        XCTAssertThrowsError(try delivery.status(request.runID, at: place)) { XCTAssertTrue($0 is DecodingError) }
        try host.set("failure", "cannot reach box")
        XCTAssertThrowsError(try delivery.routes(at: place)) {
            XCTAssertTrue($0 is ExecutionError && $0.localizedDescription.contains("cannot reach box"))
        }
        XCTAssertThrowsError(try delivery.routes(at: URL(fileURLWithPath: "/tmp/exchange")))

        // A worker that a test gave no `hc` never looks for the real one; no worker, no Herdr.
        let (bare, second) = try connect(hc: nil)
        XCTAssertThrowsError(try bare.routes(at: place)) {
            XCTAssertTrue($0.localizedDescription.contains("недоступен в тестах"), $0.localizedDescription)
        }
        withExtendedLifetime(second) {}
        XCTAssertThrowsError(try HerdrDelivery(link: HerdrLink()).routes(at: place)) {
            XCTAssertTrue($0.localizedDescription.contains("Нет связи"), $0.localizedDescription)
        }
    }

    /// The `hc` installed on this Mac, for the two opt-in live checks only.
    private func installedHC() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let found = [home + "/.local/bin/hc", "/opt/homebrew/bin/hc", "/usr/local/bin/hc"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        return URL(fileURLWithPath: try XCTUnwrap(found, "hc is not installed on this Mac"))
    }

    /// Opt-in: the real `hc` and a real host through the worker, reading only. Never starts a run.
    /// WIMM_HERDR_LIVE="machine|adapter folder", WIMM_HERDR_RECEIPT=<finished run id>.
    func testLiveHostReadsOnly() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let parts = environment["WIMM_HERDR_LIVE"]?.split(separator: "|").map(String.init), parts.count == 2
        else { throw XCTSkip("Set WIMM_HERDR_LIVE to check a real host") }
        let (delivery, worker) = try connect(hc: installedHC())
        defer { withExtendedLifetime(worker) {} }
        let place = try delivery.resolve(HerdrPlace(machine: parts[0], folder: parts[1]).url)
        let folder = try XCTUnwrap(HerdrPlace(place)?.folder)
        XCTAssertTrue(folder.hasPrefix("/") || folder.hasPrefix("\\\\")
            || folder.range(of: "^[A-Za-z]:[\\\\/]", options: .regularExpression) != nil, folder)
        let routes = try delivery.routes(at: place)
        XCTAssertFalse(routes.isEmpty)
        for route in routes { try route.check(["analysis", "readOnly"]) }
        XCTAssertThrowsError(try delivery.status(UUID(), at: place)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        if let id = environment["WIMM_HERDR_RECEIPT"].flatMap(UUID.init(uuidString:)) {
            let events = try delivery.status(id, at: place)
            XCTAssertEqual(events.last?.state, .answered)
            XCTAssertEqual(events.map(\.sequence), Array(1...events.count))
        }
        print("HERDR_LIVE", folder, routes.map(\.label))
    }

    /// Starts ONE real run on a real host through the desk, the code behind «Запустить», and waits
    /// for its receipt. It spends that host's executor limit: run it only on the user's yes.
    /// The matter and the journal are test ones.
    /// WIMM_HERDR_START=1, WIMM_HERDR_LIVE="machine|adapter folder", WIMM_TEST_WORKER;
    /// WIMM_HERDR_PROMPT replaces the task text.
    func testLiveDeskStartsOneRealRun() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["WIMM_HERDR_START"] == "1",
              let parts = environment["WIMM_HERDR_LIVE"]?.split(separator: "|").map(String.init), parts.count == 2
        else { throw XCTSkip("Set WIMM_HERDR_START=1 and WIMM_HERDR_LIVE to start one real run") }
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let store = VikTasks(fixture: fixture, file: dir.appendingPathComponent("history.json"),
                             hc: try installedHC(), isPrivate: { false })
        let desk = store.executions
        func wait(_ seconds: Int, _ done: @escaping () -> Bool, line: UInt = #line) async throws {
            for _ in 0..<seconds * 20 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("timeout: " + desk.notice, line: line)
        }
        try await wait(20) { store.ready }
        desk.discover(try HerdrPlace(machine: parts[0], folder: parts[1]).url)
        try await wait(120) { !desk.busy }
        let live = try XCTUnwrap(desk.routes.first, desk.notice)
        XCTAssertTrue(desk.startsRuns)
        let draft = ExecutionDesk.Draft(number: "D12",
            prompt: environment["WIMM_HERDR_PROMPT"] ?? "Read the files in the current folder without changing anything. Say in one Russian sentence what the project checks.",
            acceptance: "A direct answer that names the files it read.", owner: "QA")
        // From here on it is the «Запустить» button: the times printed below are counted from it.
        let pressed = Date()
        desk.submit(draft, route: live, workspace: "synthetic", document: "Test X **[D12]**")
        try await wait(240) { !desk.busy && !desk.notice.isEmpty }
        let attempt = try XCTUnwrap(desk.history.first, desk.notice)
        print("HERDR_RUN", attempt.id.uuidString, desk.notice, "started_ms", Int(Date().timeIntervalSince(pressed) * 1000))
        XCTAssertTrue(desk.notice.contains("запущено"), desk.notice)
        guard desk.notice.contains("запущено") else { return }
        try await wait(20 * 60) { desk.history.first?.finished == true || desk.checked == attempt.id }
        let record = try XCTUnwrap(desk.history.first)
        let times = record.events.compactMap { ISO8601DateFormatter().date(from: $0.time) }
        print("HERDR_TIMING", attempt.id.uuidString, "total_ms", Int(Date().timeIntervalSince(pressed) * 1000),
              "host_ms", Int((times.last?.timeIntervalSince(times.first ?? Date()) ?? 0) * 1000))
        print("HERDR_RESULT", record.state.rawValue, record.events.count,
              record.events.last?.result ?? record.events.last?.question ?? desk.notice)
        XCTAssertEqual(record.state, .answered, desk.notice)
        XCTAssertNil(desk.checked)
        XCTAssertEqual(store.announcement?.hasPrefix("D12"), true)
    }

    func testDeskStartsAndGetsTheAnswerByItself() async throws {
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let path = dir.appendingPathComponent("history.json")
        let host = try FakeHost(dir.appendingPathComponent("host"), routes: [route])
        func open() async throws -> VikTasks {
            let store = VikTasks(fixture: fixture, file: path, hc: host.tool, isPrivate: { false })
            store.executions.watchInterval = .milliseconds(20)
            try await eventually { store.ready }
            return store
        }
        var store: VikTasks? = try await open()
        var desk = store!.executions
        let draft = ExecutionDesk.Draft(number: "D12", prompt: "check", acceptance: "proof", owner: "owner")
        func submit() async throws -> ExecutionRecord {
            desk.discover(try HerdrPlace(machine: "box", folder: "adapter").url)
            try await eventually { !desk.busy }
            XCTAssertTrue(desk.startsRuns)
            XCTAssertEqual(desk.routes, [route])
            let before = host.starts
            desk.submit(draft, route: route, workspace: "fixture", document: "Example **[D12]**")
            try await eventually { host.starts == before + 1 && !desk.busy }
            return try XCTUnwrap(desk.history.first, desk.notice)
        }
        let first = try await submit()
        XCTAssertTrue(desk.notice.contains("запущено"), desk.notice)
        XCTAssertEqual(HerdrPlace(first.directory)?.folder, "C:\\Users\\Test\\adapter")
        try host.receipt(first.id, [receipt(first.id, .running, 1)])
        try await eventually { desk.history.first?.state == .running }

        // Studio restarts while the host works: the journal's unfinished attempt is picked up again.
        store = nil
        try await Task.sleep(for: .milliseconds(250))
        try host.receipt(first.id, [receipt(first.id, .running, 1), receipt(first.id, .answered, 2)])
        store = try await open()
        desk = store!.executions
        try await eventually { desk.history.first?.state == .answered }
        XCTAssertEqual(desk.history.first?.events.count, 2)
        XCTAssertEqual(host.starts, 1)

        // A start that dies before the host claims it is reported, and may be replaced.
        try host.set("dies", "1")
        try host.set("screen", "Route is not published on this computer\n")
        let second = try await submit()
        XCTAssertNotEqual(second.id, first.id)
        try await eventually { desk.checked == second.id }
        XCTAssertTrue(desk.notice.contains("без квитанции") && desk.notice.contains("not published"), desk.notice)
        XCTAssertEqual(desk.history.first?.state, .queued)
    }
}
