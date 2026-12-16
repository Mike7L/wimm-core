import Foundation
import XCTest
@testable import WimmStudio

/// Opt-in, two-phase check. This test never starts a model or invokes SSH.
/// An operator transfers the packet and authorizes one execution between phases.
@MainActor
final class SofiaRoundTripTests: XCTestCase {
    private func waitUntil(_ done: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ExecutionError("Worker timeout")
    }

    func testCodexReceipt() async throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_SOFIA_TRIAL"],
              path.hasPrefix("/private/tmp/wimm-live."), !path.dropFirst("/private/tmp/wimm-live.".count).contains("/")
        else { throw XCTSkip("Requires a disposable Sofia trial directory") }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let exchange = root.appendingPathComponent("exchange", isDirectory: true)
        let fixture = try syntheticWorkerFixture(root, body: "exit 1")
        let tasks = VikTasks(fixture: fixture, file: root.appendingPathComponent("history.json"), isPrivate: { false })
        try await waitUntil { tasks.ready }
        let desk = tasks.executions
        let retry = ProcessInfo.processInfo.environment["WIMM_SOFIA_RETRY"] == "1"
        let direct = ProcessInfo.processInfo.environment["WIMM_SOFIA_DIRECT"] == "1"
        let environment = direct ? "parcel-check" : (retry ? "price-check-verified" : "price-check")
        if desk.history.isEmpty || (retry && desk.history.count == 1) {
            if retry {
                let prior = try XCTUnwrap(desk.history.first)
                XCTAssertEqual(prior.state, .answered)
                guard prior.state == .answered else { return }
                if prior.reviews.isEmpty {
                    desk.review(prior, accepted: false, reason: "No exit status from the Windows shell")
                    try await waitUntil { !desk.busy }
                }
            }
            desk.discover(exchange)
            try await waitUntil { !desk.busy }
            let route = try XCTUnwrap(desk.routes.first {
                $0.host == "Sofia-01" && $0.executor == "Codex" && $0.environment == environment
            })
            let directPrompt = """
                Use your own shell tools in the current folder. Run Get-Content on parcel.cjs and check.cjs,                 then run node check.cjs once as a separate command. Diagnose the failure. No edits.                 Give the source audit marker, actual and expected values, command exit code and cause in Russian.
                """
            let draft = ExecutionDesk.Draft(number: "D12",
                prompt: direct ? directPrompt : retry ? "Diagnose test X using only the two source files and the Windows adapter test log supplied below. The adapter has run the test for you. Do not use any tools. Reply briefly in Russian." : "Run node check.cjs once in the current folder. Inspect check.cjs and price.cjs. Diagnose test X. Do not edit files. Reply briefly in Russian.",
                acceptance: direct ? "Independent source inspection and test execution with evidence." : "Give actual and expected integer values and explain the incorrect formula. Include the command exit status.",
                owner: "QA", tests: true, continuing: retry)
            desk.submit(draft, route: route, workspace: "synthetic", document: "Test X **[D12]**")
            try await waitUntil { !desk.busy }
            let attempt = try XCTUnwrap(desk.history.first, desk.notice)
            let url = exchange.appendingPathComponent(attempt.id.uuidString + ".request.json")
            XCTAssertEqual(try JSONDecoder().decode(ExecutionRequest.self, from: Data(contentsOf: url)), attempt.request)
            print("SOFIA_RUN=" + attempt.id.uuidString)
        } else {
            XCTAssertEqual(desk.history.count, retry ? 2 : 1)
            if retry {
                XCTAssertEqual(desk.history.first?.request.parentRunID, desk.history.last?.id)
                XCTAssertEqual(desk.history.last?.reviews.last?.accepted, false)
            }
            let attempt = try XCTUnwrap(desk.history.first)
            desk.refresh(attempt)
            try await waitUntil { !desk.busy }
            let record = try XCTUnwrap(desk.history.first)
            XCTAssertEqual(record.id, attempt.id)
            XCTAssertEqual(record.request.matter, "D12")
            XCTAssertEqual(record.state, .answered, desk.notice)
            XCTAssertEqual(record.events.map(\.sequence), [1, 2])
            let last = try XCTUnwrap(record.events.last)
            XCTAssertTrue(last.evidence.contains { $0.contains("check.cjs") && $0.contains("exit 1") })
            let answer = try XCTUnwrap(last.result).filter { !$0.isWhitespace }
            if direct {
                XCTAssertEqual(record.request.route.environment, environment)
                XCTAssertEqual(record.request.context, "")
                XCTAssertFalse(record.request.prompt.contains("ORBIT"))
                XCTAssertNotNil(last.sessionID)
                XCTAssertTrue(last.evidence.contains { $0.contains("parcel.cjs") && $0.contains("exit 0") })
                XCTAssertTrue(last.evidence.contains { $0.contains("node check.cjs") && $0.contains("exit 1") })
                XCTAssertTrue(answer.contains("ORBIT-6492") && answer.contains("40") && answer.contains("41"))
            } else {
                XCTAssertTrue(answer.contains("2055") && answer.contains("11645"))
            }
            XCTAssertTrue(tasks.takeAnnouncement()?.contains("D12") == true)
            XCTAssertTrue(record.reviews.isEmpty)
        }
        XCTAssertTrue(tasks.jobs.isEmpty)
    }
}
