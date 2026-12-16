import CryptoKit
import Foundation
import XCTest
import WimmDomain
@testable import WimmStudio

/// Stands in for `hc` and the adapter on the other computer. No process, no network.
private final class FakeHost: @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()
    struct State {
        var calls: [[String]] = []
        var files: [String: Data] = [:]
        var routes: [ExecutionRoute] = []
        var events: [ExecutionEvent] = []
        var terminals: [String: (state: String, code: Int?)] = [:]
        var screen = ""
        var failure: String?
        var diesAtStart = false
    }
    func edit<T>(_ change: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return change(&state)
    }
    var now: State { edit { $0 } }
    var starts: Int { now.calls.filter { $0.first == "run" }.count }

    private func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }

    func run(_ arguments: [String], _ input: Data?) throws -> (status: Int32, output: Data) {
        edit { state -> (status: Int32, output: Data) in
            state.calls.append(arguments)
            if let failure = state.failure { return (1, json(["error": ["message": failure]])) }
            XCTAssertTrue(arguments.first == "read" || arguments.first == "ls" || arguments.contains("box"))
            let label = arguments.first { $0.hasPrefix("wimm.run=") }.map { String($0.dropFirst(9)) }
            switch arguments[0] {
            case "exec":
                let program = Array(arguments.drop { $0 != "--" }.dropFirst())
                var printed = Data()
                if program.prefix(2) == ["node", "-p"] {
                    printed = Data("C:\\Users\\Test\r\n".utf8)
                } else {
                    XCTAssertEqual(arguments.firstIndex(of: "--cwd").map { arguments[$0 + 1] }, "C:\\Users\\Test\\adapter")
                    XCTAssertEqual(Array(program.suffix(2)), ["--exchange", "exchange"])
                    printed = program[2] == "routes" ? try! JSONEncoder().encode(state.routes)
                        : try! JSONEncoder().encode(state.events.filter { $0.runID.uuidString == program[3] })
                }
                return (0, json(["code": 0, "stdout": printed.base64EncodedString(), "stderr": "", "timed_out": false]))
            case "file":
                state.files[arguments.last!] = input
                return (0, json(["bytes": input?.count ?? 0]))
            case "run":
                state.terminals[label!] = state.diesAtStart ? ("finished", 1) : ("live", nil)
                return (0, json(["address": "box/t1", "state": "live"]))
            case "ls":
                let found = state.terminals[label!].map { [["address": "box/t1", "state": $0.state, "exit_code": $0.code.map { $0 as Any } ?? NSNull()]] }
                return (0, json(["terminals": found ?? []]))
            case "read":
                return (0, Data(state.screen.utf8))
            default:
                return (2, Data())
            }
        }
    }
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

    func testPlace() throws {
        let place = try HerdrPlace(machine: "sofia-01", folder: "C:\\Users\\User\\Projects\\wimm adapter")
        XCTAssertEqual(HerdrPlace(place.url), place)
        XCTAssertTrue(place.isAbsolute)
        XCTAssertFalse(try HerdrPlace(machine: "box", folder: "Projects/adapter").isAbsolute)
        XCTAssertThrowsError(try HerdrPlace(machine: "Bad Name", folder: "x"))
        XCTAssertThrowsError(try HerdrPlace(machine: "box", folder: "--cwd"))
        XCTAssertNil(HerdrPlace(URL(fileURLWithPath: "/tmp/exchange")))
    }

    func testDeliveryStartsOnceAndReadsTheReceipt() throws {
        let host = FakeHost()
        host.edit { $0.routes = [route] }
        let delivery = HerdrDelivery(run: host.run)
        let place = try delivery.resolve(HerdrPlace(machine: "box", folder: "adapter").url)
        XCTAssertEqual(HerdrPlace(place)?.folder, "C:\\Users\\Test\\adapter")
        XCTAssertEqual(try delivery.resolve(place), place)
        XCTAssertTrue(delivery.startsRun(at: place))
        XCTAssertEqual(try delivery.routes(at: place), [route])

        let stale = ExecutionRoute(contractVersion: 1, executor: "fixture", host: "Box", environment: "demo",
                                   contextSnapshot: "v2", capabilities: route.capabilities)
        XCTAssertThrowsError(try delivery.deliver(request(stale), at: place))
        XCTAssertEqual(host.starts, 0)
        XCTAssertTrue(host.now.files.isEmpty)

        let request = request(route)
        let id = request.runID.uuidString
        try delivery.deliver(request, at: place)
        let packet = try XCTUnwrap(host.now.files["exchange/\(id).request.json"])
        XCTAssertEqual(try JSONDecoder().decode(ExecutionRequest.self, from: packet), request)
        let digest = SHA256.hash(data: packet).map { String(format: "%02x", $0) }.joined()
        let start = try XCTUnwrap(host.now.calls.last { $0.first == "run" })
        XCTAssertEqual(Array(start.suffix(9)), ["--", "node", "cli.mjs", "start", id, "--approval", digest, "--exchange", "exchange"])
        XCTAssertTrue(start.contains("wimm.run=" + id) && start.contains("wimm.matter=D12") && start.contains("--bg"))
        try delivery.deliver(request, at: place)
        XCTAssertEqual(host.starts, 1)

        XCTAssertThrowsError(try delivery.status(request.runID, at: place)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        host.edit {
            $0.terminals[id] = ("finished", 1)
            $0.screen = "Unsupported route or stale snapshot\n"
        }
        XCTAssertThrowsError(try delivery.status(request.runID, at: place)) {
            XCTAssertTrue($0 is ExecutionLost)
            XCTAssertTrue($0.localizedDescription.contains("код 1") && $0.localizedDescription.contains("stale snapshot"))
        }
        host.edit { $0.events = [self.receipt(request.runID, .running, 1), self.receipt(request.runID, .answered, 2)] }
        XCTAssertEqual(try delivery.status(request.runID, at: place).map(\.sequence), [1, 2])
        try delivery.deliver(request, at: place)
        XCTAssertEqual(host.starts, 1)

        host.edit { $0.failure = "cannot reach box" }
        XCTAssertThrowsError(try delivery.routes(at: place)) {
            XCTAssertTrue($0.localizedDescription.contains("cannot reach box"))
        }
        XCTAssertThrowsError(try HerdrDelivery().routes(at: place))
    }

    /// Opt-in: the real `hc` and a real host, reading only. Never starts a run.
    /// WIMM_HERDR_LIVE="machine|adapter folder", WIMM_HERDR_RECEIPT=<finished run id>.
    func testLiveHostReadsOnly() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let parts = environment["WIMM_HERDR_LIVE"]?.split(separator: "|").map(String.init), parts.count == 2
        else { throw XCTSkip("Set WIMM_HERDR_LIVE to check a real host") }
        let delivery = HerdrDelivery(run: HerdrDelivery.process)
        let place = try delivery.resolve(HerdrPlace(machine: parts[0], folder: parts[1]).url)
        XCTAssertEqual(HerdrPlace(place)?.isAbsolute, true)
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
        print("HERDR_LIVE", HerdrPlace(place)?.folder ?? "", routes.map(\.label))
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
                             delivery: ExecutionRouter(herdr: HerdrDelivery(run: HerdrDelivery.process)),
                             isPrivate: { false })
        let desk = store.executions
        desk.watchInterval = .seconds(5)
        func wait(_ seconds: Int, _ done: @escaping () -> Bool, line: UInt = #line) async throws {
            for _ in 0..<seconds * 5 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(200))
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
        desk.submit(draft, route: live, workspace: "synthetic", document: "Test X **[D12]**")
        try await wait(240) { !desk.busy && !desk.notice.isEmpty }
        let attempt = try XCTUnwrap(desk.history.first, desk.notice)
        print("HERDR_RUN", attempt.id.uuidString, desk.notice)
        XCTAssertTrue(desk.notice.contains("запущено"), desk.notice)
        guard desk.notice.contains("запущено") else { return }
        try await wait(20 * 60) { desk.history.first?.finished == true || desk.checked == attempt.id }
        let record = try XCTUnwrap(desk.history.first)
        print("HERDR_RESULT", record.state.rawValue, record.events.count,
              record.events.last?.result ?? record.events.last?.question ?? desk.notice)
        XCTAssertEqual(record.state, .answered, desk.notice)
        XCTAssertNil(desk.checked)
        XCTAssertEqual(store.announcement?.hasPrefix("D12"), true)
    }

    func testDeskStartsAndGetsTheAnswerByItself() async throws {
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let path = dir.appendingPathComponent("history.json")
        let host = FakeHost()
        host.edit { $0.routes = [route] }
        let delivery = ExecutionRouter(herdr: HerdrDelivery(run: host.run))
        func open() async throws -> VikTasks {
            let store = VikTasks(fixture: fixture, file: path, delivery: delivery, isPrivate: { false })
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
        host.edit { $0.events = [self.receipt(first.id, .running, 1)] }
        try await eventually { desk.history.first?.state == .running }

        // Studio restarts while the host works: the journal's unfinished attempt is picked up again.
        store = nil
        try await Task.sleep(for: .milliseconds(250))
        host.edit { $0.events.append(self.receipt(first.id, .answered, 2)) }
        store = try await open()
        desk = store!.executions
        try await eventually { desk.history.first?.state == .answered }
        XCTAssertEqual(desk.history.first?.events.count, 2)
        XCTAssertEqual(host.starts, 1)

        // A start that dies before the host claims it is reported, and may be replaced.
        host.edit {
            $0.diesAtStart = true
            $0.screen = "Route is not published on this computer\n"
        }
        let second = try await submit()
        XCTAssertNotEqual(second.id, first.id)
        try await eventually { desk.checked == second.id }
        XCTAssertTrue(desk.notice.contains("без квитанции") && desk.notice.contains("not published"), desk.notice)
        XCTAssertEqual(desk.history.first?.state, .queued)
    }
}
