import Foundation
import XCTest
import WimmDomain
@testable import WimmStudio

struct VikFakeExecutor: VikExecutor {
    let delay: Duration
    func run(_ request: VikExecution) async throws -> VikExecutionReport {
        try await Task.sleep(for: delay)
        return .init(conversation: request.conversation ?? UUID().uuidString, text: "Ответ получен?")
    }
}

@MainActor
final class VikTasksTests: XCTestCase {
    let folder = StoragePaths.baseDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
    var journal: URL { folder.appendingPathComponent("history.json") }

    func testOnlyExplicitCommands() async {
        XCTAssertEqual(VikTaskCommand.parse("Задача для AntiGravity: тест"), .draft("тест", continuing: false))
        XCTAssertEqual(VikTaskCommand.parse("Продолжи анти гравити, ещё"), .draft("ещё", continuing: true))
        XCTAssertEqual(VikTaskCommand.parse("Запусти Антигравити."), .start)
        XCTAssertNil(VikTaskCommand.parse("Он сказал запусти Antigravity"))
        XCTAssertNil(VikTaskCommand.parse("запусти Antigravity потом"))
        XCTAssertNil(VikTaskCommand.parse("Да"))
    }

    func testApprovalContinuationPrivacyAndRestart() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var blocked = false
        let store = VikTasks(executor: VikFakeExecutor(delay: .milliseconds(5)), file: journal, isPrivate: { blocked })
        let draft = VikTaskCommand.draft("тест", continuing: false)
        _ = store.handle(draft, folder: folder.path)
        XCTAssertTrue(store.jobs.isEmpty)
        _ = store.handle(.start, folder: folder.path, now: Date().addingTimeInterval(301))
        XCTAssertTrue(store.jobs.isEmpty)
        _ = store.handle(draft, folder: folder.path)
        blocked = true
        _ = store.handle(.start, folder: folder.path)
        XCTAssertTrue(store.jobs.isEmpty)
        XCTAssertNil(store.draft)
        blocked = false
        _ = store.handle(draft, folder: folder.path)
        _ = store.handle(.start, folder: folder.path)
        _ = store.handle(.start, folder: folder.path)
        XCTAssertEqual(store.jobs.count, 1)
        for _ in 0..<100 where store.running { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(store.jobs.first?.conversation)
        let next = VikTasks(executor: VikFakeExecutor(delay: .seconds(60)), file: journal, isPrivate: { blocked })
        _ = next.handle(.draft("ещё", continuing: true), folder: folder.path)
        XCTAssertEqual(next.draft?.request.conversation, id)
        _ = next.handle(.start, folder: folder.path)
        XCTAssertTrue(next.running)
        let restored = VikTasks(file: journal, isPrivate: { false })
        XCTAssertEqual(restored.jobs.first?.state, .interrupted)
        XCTAssertFalse(restored.running)
        blocked = true
        next.suspend()
        XCTAssertEqual(next.jobs.first?.state, .cancelled)
        XCTAssertNil(next.announcement)
    }

    func testCancelRunningProcessDoesNotDeliverLateSuccess() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("waiting-agy")
        let marker = folder.appendingPathComponent("started")
        try "#!/bin/sh\nread -r line\necho ready > started\nexec /bin/sleep 6\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let run = Task { try await AntigravityExecutor(executable: script)
            .run(.init(folder: folder, prompt: "тест", conversation: nil)) }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let start = Date()
        run.cancel()
        if case .success = await run.result { XCTFail("Cancelled run returned a report") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testRealPipeAndResultValidation() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("fake-agy")
        let id = UUID().uuidString
        let body = """
        #!/bin/sh
        case "$*" in
            *--sandbox*--disable-slash-commands*--conversation*\(id)) ;;
            *) exit 9 ;;
        esac
        IFS= read -r line || exit 5
        echo "$line" | /usr/bin/grep -q 'Задание' || exit 6
        echo '{"event":"init"}'
        echo '{"event":"step_update","step_update":{"text_delta":"wrong"}}'
        echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"\(id)","response":"готово"}}'
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let result = try await AntigravityExecutor(executable: script).run(.init(folder: folder, prompt: "Задание", conversation: id))
        XCTAssertEqual(result.text, "готово")
        XCTAssertEqual(result.conversation, id)
        for line in [#"{"event":"result","result":{"status":"ERROR","response":"готово"}}"#,
                     #"{"event":"result","result":{"status":"SUCCESS"}}"#, "invalid"] {
            XCTAssertThrowsError(try AntigravityExecutor.parse(Data(line.utf8)))
        }
    }
}
