import Foundation
import XCTest
import WimmDomain
@testable import WimmStudio

@MainActor
final class ExecutionTests: XCTestCase {
    let dir = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
    let route = ExecutionRoute(contractVersion: 1, executor: "fixture", host: "test",
                               environment: "demo", contextSnapshot: "v1", capabilities: ["readOnly","analysis"])
    private func eventually(_ done: @escaping () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timeout", line: line)
    }

    func testBothAdaptersThroughWorker() async throws {
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let store = VikTasks(fixture: fixture, file: dir.appendingPathComponent("history.json"), isPrivate: { false })
        try await eventually { store.ready }
        let desk = store.executions
        let script = try XCTUnwrap(ProcessInfo.processInfo.environment["WIMM_SIMULATE"])
        func simulate(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["node", script, dir.path] + args
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try simulate([])
        desk.discover(dir)
        try await eventually { !desk.busy }
        XCTAssertEqual(desk.routes.count, 2)
        for route in desk.routes {
            let tests = route.capabilities.contains("tests")
            let draft = ExecutionDesk.Draft(number: "D12", prompt: "check", acceptance: "proof", owner: "owner", tests: tests)
            desk.submit(draft, route: route, workspace: "fixture", document: "test **[D12]**")
            try await eventually { !desk.busy }
            let record = try XCTUnwrap(desk.history.first)
            try simulate([record.id.uuidString])
            try simulate([record.id.uuidString])
            desk.refresh(record)
            try await eventually { !desk.busy }
            XCTAssertEqual(desk.history.first?.state, .answered, desk.notice)
            XCTAssertEqual(desk.history.first?.events.count, 2)
            XCTAssertEqual(desk.history.first?.events.last?.sessionID != nil, tests)
        }
        XCTAssertEqual(desk.history.count, 2)
    }

    func testExchange() async throws {
        let fixture = try syntheticWorkerFixture(dir, body: "exit 1")
        let path = dir.appendingPathComponent("history.json")
        var blocked = false
        var store: VikTasks? = VikTasks(fixture: fixture, file: path, isPrivate: { blocked })
        let desk = store!.executions
        try await eventually { store?.ready == true }
        try JSONEncoder().encode(route).write(to: dir.appendingPathComponent("demo.route.json"))
        desk.discover(dir)
        try await eventually { !desk.busy }
        let doc = "Example **[D12]**"
        var draft = ExecutionDesk.Draft(number: "D12", prompt: "check", acceptance: "proof", owner: "owner", tests: true)
        func submit(_ replacing: UUID? = nil) {
            desk.submit(draft, route: route, workspace: "fixture", document: doc, replacing: replacing)
        }
        submit()
        XCTAssertTrue(desk.notice.contains("tests"))
        draft.tests = false
        desk.submit(draft, route: route, workspace: "fixture", document: "closed")
        XCTAssertTrue(desk.history.isEmpty)
        XCTAssertFalse(desk.busy)
        blocked = true
        submit()
        XCTAssertFalse(desk.busy)
        blocked = false
        submit()
        try await eventually { !desk.busy }
        let first = try XCTUnwrap(desk.history.first, desk.notice)
        let file = dir.appendingPathComponent(first.id.uuidString + ".request.json")
        let bytes = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("owner"))
        try FileManager.default.removeItem(at: file)
        desk.redeliver(first)
        try await eventually { !desk.busy }
        XCTAssertEqual(try JSONDecoder().decode(ExecutionRequest.self, from: Data(contentsOf: file)), first.request)
        func receipt(_ id: UUID, _ state: VikJob.State, _ n: Int) -> ExecutionEvent {
            ExecutionEvent(runID: id, sequence: n, state: state, time: "2026-01-01T10:30:00Z",
                           sessionID: nil, question: nil, result: state == .answered ? "done" : nil,
                           artifacts: [], evidence: ["fixture"])
        }
        func post(_ events: [ExecutionEvent]) throws {
            try JSONEncoder().encode(events).write(to: dir.appendingPathComponent(events[0].runID.uuidString + ".events.json"))
        }
        let started = receipt(first.id, .running, 1)
        var replay = first
        try replay.merge([started, started])
        XCTAssertEqual(replay.events.count, 1)
        XCTAssertThrowsError(try replay.merge([receipt(first.id, .answered, 1)]))
        try replay.merge([receipt(first.id, .answered, 2)])
        XCTAssertThrowsError(try replay.merge([receipt(first.id, .running, 3)]))
        try post([started])
        submit()
        try await eventually { !desk.busy }
        XCTAssertEqual(desk.history.count, 1)
        XCTAssertEqual(desk.history.first?.state, .running, desk.notice)
        _ = store?.takeAnnouncement()
        draft.continuing = true
        submit(first.id)
        try await eventually { !desk.busy }
        let next = try XCTUnwrap(desk.history.first)
        XCTAssertEqual(next.request.parentRunID, first.id)
        XCTAssertNotEqual(first.id, next.id)
        try post([started, receipt(first.id, .answered, 2)])
        desk.refresh(desk.history.last!)
        try await eventually { !desk.busy }
        XCTAssertNil(store?.takeAnnouncement())
        XCTAssertEqual(desk.history.last?.state, .answered)
        var copy = next
        XCTAssertThrowsError(try copy.merge([started]))
        XCTAssertThrowsError(try copy.merge([receipt(next.id, .answered, 2)]))
        try post([receipt(next.id, .answered, 1)])
        desk.refresh(next)
        try await eventually { !desk.busy }
        XCTAssertTrue(store?.takeAnnouncement()?.contains("done") == true)
        desk.review(desk.history[0], accepted: true, reason: "checked")
        try await eventually { !desk.busy }
        XCTAssertTrue(store!.jobs.isEmpty)
        store = nil
        try await Task.sleep(for: .milliseconds(250))
        let restored = VikTasks(fixture: fixture, file: path, isPrivate: { false })
        try await eventually { restored.ready }
        XCTAssertEqual(restored.executions.history.count, 2)
        XCTAssertEqual(restored.executions.history.first?.reviews.first?.accepted, true)
        XCTAssertNil(restored.announcement)
    }
}
