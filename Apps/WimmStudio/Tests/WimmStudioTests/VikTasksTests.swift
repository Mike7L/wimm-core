import Foundation
import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

func syntheticWorkerFixture(_ folder: URL, body: String) throws -> URL {
    guard ProcessInfo.processInfo.environment["WIMM_TEST_WORKER"] != nil else {
        throw XCTSkip("Set WIMM_TEST_WORKER to the built wimm-worker executable")
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let binary = folder.appendingPathComponent("synthetic-agy")
    try ("#!/bin/sh\nset -eu\nIFS= read -r line\necho \"$line\" >> launches\n" + body + "\n")
        .write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    return binary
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
        XCTAssertEqual(VikTaskCommand.answer("Да."), .start)
        XCTAssertEqual(VikTaskCommand.answer("нет, не надо"), .cancel)
        XCTAssertNil(VikTaskCommand.answer("да а что там с погодой сегодня"))
        XCTAssertNil(VikTaskCommand.answer("запусти секретаря"))
    }

    let session = UUID().uuidString
    var success: String {
        """
        echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"\(session)","response":"synthetic"}}'
        """
    }
    var start: String { "echo '{\"event\":\"init\",\"conversation_id\":\"\(session)\"}'" }
    var launches: [Substring] {
        ((try? String(contentsOf: folder.appendingPathComponent("launches"), encoding: .utf8)) ?? "").split(separator: "\n")
    }

    private func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Worker response timed out", line: line)
    }

    private func open(_ body: String, isPrivate: @escaping () -> Bool = { false }) async throws -> VikTasks {
        let binary = try syntheticWorkerFixture(folder, body: body)
        let store = VikTasks(fixture: binary, file: journal, isPrivate: isPrivate)
        try await wait { store.ready || store.warning != nil }
        XCTAssertNil(store.warning)
        return store
    }

    private func submit(_ text: String, to store: VikTasks) {
        _ = store.handle(.draft(text, continuing: false), folder: folder.path)
        _ = store.handle(.start, folder: folder.path)
    }

    func testApprovalContinuationPrivacyAndExclusiveOwner() async throws {
        var blocked = false
        let store = try await open(success, isPrivate: { blocked })
        let draft = VikTaskCommand.draft("тест", continuing: false)
        _ = store.handle(draft, folder: folder.path)
        _ = store.handle(.start, folder: folder.path, now: Date().addingTimeInterval(301))
        XCTAssertTrue(store.jobs.isEmpty)
        _ = store.handle(draft, folder: folder.path)
        blocked = true
        _ = store.handle(.start, folder: folder.path)
        XCTAssertNil(store.draft)
        XCTAssertTrue(launches.isEmpty)
        blocked = false
        submit("approved", to: store)
        _ = store.handle(.start, folder: folder.path)
        try await wait { store.jobs.first?.state == .answered }
        XCTAssertEqual(launches.count, 1)
        _ = store.handle(.draft("ещё", continuing: true), folder: folder.path)
        XCTAssertEqual(store.draft?.request.conversation, session)
        let second = VikTasks(fixture: folder.appendingPathComponent("synthetic-agy"), file: journal, isPrivate: { false })
        try await wait { second.warning != nil }
        XCTAssertFalse(second.ready)
        _ = store.handle(.start, folder: folder.path)
        try await wait { store.jobs.count == 2 && store.jobs.first?.state == .answered }
        XCTAssertEqual(store.jobs.first?.resumeID, session)
    }

    func testFIFOAndEarlySession() async throws {
        let store = try await open("""
        \(start)
        while [ ! -f proceed ]; do /bin/sleep 0.02; done
        \(success)
        """)
        defer { store.suspend() }
        for word in ["first", "second", "third"] { submit(word, to: store) }
        try await wait { store.active?.conversation != nil && store.jobs.count == 3 }
        XCTAssertEqual(store.pending.map(\.prompt), ["second", "third"])
        XCTAssertEqual(store.active?.conversation, session)
        XCTAssertEqual(launches.count, 1)
        try Data().write(to: folder.appendingPathComponent("proceed"))
        try await wait { store.jobs.filter { $0.state == .answered }.count == 3 }
        XCTAssertEqual(launches.count, 3)
        for (line, word) in zip(launches, ["first", "second", "third"]) { XCTAssertTrue(line.contains(word)) }
        for _ in 0..<3 { XCTAssertTrue(store.takeAnnouncement()?.contains("synthetic") == true) }
        XCTAssertNil(store.takeAnnouncement())
    }

    func testChangingFolderPausesBeforeNextLaunch() async throws {
        let store = try await open("\(start)\n/bin/sleep 0.3\n\(success)")
        submit("one", to: store)
        submit("two", to: store)
        try await wait { store.active?.conversation != nil }
        store.folderChanged()
        try await wait { store.jobs.last?.state == .answered }
        _ = store.handle(.resume, folder: folder.deletingLastPathComponent().path)
        XCTAssertEqual(store.jobs.map(\.state), [.queued, .answered])
        XCTAssertEqual(VikTaskCommand.parse("возобнови очередь Antigravity"), .resume)
        _ = store.handle(.resume, folder: folder.path)
        try await wait { store.jobs.first?.state == .answered }
    }

    func testPrivateModeBlocksAnOfferAndRequiresManualResume() async throws {
        var blocked = false
        let store = try await open(success, isPrivate: { blocked })
        submit("first", to: store)
        // No MainActor event can process the offer until the next await.
        blocked = true
        try await wait { store.pending.count == 1 }
        store.suspend()
        XCTAssertTrue(launches.isEmpty)
        blocked = false
        _ = store.handle(.resume, folder: folder.path)
        try await wait { store.jobs.first?.state == .answered }
        XCTAssertEqual(launches.count, 1)
    }

    func testCancelRunningProcessDoesNotDeliverLateSuccess() async throws {
        let store = try await open("\(start)\n/bin/sleep 6\n\(success)")
        submit("first", to: store)
        submit("second", to: store)
        try await wait { store.active?.conversation != nil }
        _ = store.handle(.cancel, folder: folder.path)
        try await wait { store.jobs.last?.state == .cancelled }
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(store.jobs.first?.state, .queued)
        XCTAssertNil(store.announcement)
    }

    func testMismatchedResultKeepsOriginalSessionAndPauses() async throws {
        let store = try await open("\(start)\n/bin/sleep 0.1\n" + success.replacingOccurrences(of: session, with: UUID().uuidString))
        submit("first", to: store)
        submit("second", to: store)
        try await wait { store.jobs.last?.state == .interrupted }
        XCTAssertEqual(store.jobs.map(\.state), [.queued, .interrupted])
        XCTAssertEqual(store.jobs.last?.conversation, session)
        XCTAssertEqual(launches.count, 1)
    }

    func testLostStreamAfterInitPersistsSessionWithoutReplay() async throws {
        var store: VikTasks? = try await open("\(start)\nexit 1")
        submit("first", to: try XCTUnwrap(store))
        try await wait { store?.jobs.last?.state == .interrupted }
        let id = store?.jobs.first?.id
        store = nil
        let reopened = try await open(success)
        XCTAssertEqual(reopened.jobs.first?.id, id)
        XCTAssertEqual(reopened.jobs.first?.conversation, session)
        XCTAssertEqual(reopened.jobs.first?.state, .interrupted)
        XCTAssertEqual(launches.count, 1)
    }

    func testLegacyHistoryAndResumeOnlyQueued() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = (0...12).map { VikJob(id: UUID(), created: Date(), folder: folder.resolvingSymlinksInPath(),
            prompt: String($0), state: $0 == 0 ? .running : .queued) }
        try JSONEncoder().encode(old.reversed().map { $0 }).write(to: journal)
        let store = try await open(success)
        XCTAssertEqual(store.jobs.last?.state, .interrupted)
        XCTAssertEqual(store.pending.count, 12)
        XCTAssertTrue(launches.isEmpty)
        store.removePending(try XCTUnwrap(store.pending.last?.id))
        _ = store.handle(.resume, folder: folder.path)
        try await wait { store.jobs.filter { $0.state == .answered }.count == 11 }
        XCTAssertEqual(store.jobs.first?.state, .cancelled)
        XCTAssertEqual(launches.count, 11)
    }

    // A task draft from the phone relay (`PhoneTaskDraft`): invented texts, a temp folder.

    private let draftText = "Сверь расписание парома на субботу с афишей у причала. Результат: список рейсов."
    /// A minute ago: the note's date has whole seconds and is never ahead of the clock.
    private let drafted = Date().addingTimeInterval(-60)

    /// One draft the way the phone leaves it: a marked note with its sidecar.
    private func phoneDraft(_ text: String? = nil, at date: Date? = nil) throws -> PhoneTaskDraft.Item {
        let text = text ?? draftText
        let recordings = folder.appendingPathComponent("Recordings")
        _ = try VoiceNoteCreate.saveTaskDraft(text: text, client: "claude", allowed: { true }, directory: recordings,
                                              receipts: folder.appendingPathComponent("Cache/receipts.json"),
                                              now: date ?? drafted)
        return try XCTUnwrap(PhoneTaskDraft.waiting(in: recordings).first { $0.text == text })
    }

    func testPhoneDraftStartsOnceUnderItsNoteID() async throws {
        let item = try phoneDraft()
        do {
            let store = try await open(success)
            store.setPhoneDrafts([item])
            XCTAssertEqual(store.shownPhoneDrafts, [item])
            let first = await store.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
            XCTAssertEqual(first, "Передаю поручение в очередь Wimm Worker.")
            XCTAssertTrue(store.shownPhoneDrafts.isEmpty, "the card goes before the journal answers")
            let second = await store.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
            XCTAssertEqual(second, "Это поручение уже запускалось.")
            try await wait { store.jobs.first?.state == .answered }
            XCTAssertEqual(store.jobs.map(\.id), [item.id])
            XCTAssertEqual(store.jobs.first?.prompt, draftText)
            XCTAssertEqual(launches.count, 1)
        }
        // A new Studio: the journal replays the run id, so the same note is no draft any more.
        let reopened = try await open(success)
        reopened.setPhoneDrafts([item])
        XCTAssertTrue(reopened.shownPhoneDrafts.isEmpty)
        let replayed = await reopened.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
        XCTAssertEqual(replayed, "Это поручение уже запускалось.")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reopened.jobs.map(\.id), [item.id])
        XCTAssertEqual(launches.count, 1)
    }

    func testPhoneDraftRefusalsEnqueueNothing() async throws {
        var blocked = false
        let store = try await open(success, isPrivate: { blocked })
        let item = try phoneDraft()
        store.setPhoneDrafts([item])

        blocked = true
        XCTAssertTrue(store.shownPhoneDrafts.isEmpty)
        let inPrivate = await store.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
        XCTAssertEqual(inPrivate, "В приватном режиме поручения недоступны.")
        blocked = false
        XCTAssertEqual(store.shownPhoneDrafts, [item], "private mode hides the card; the draft waits in its note")

        for missing in ["", folder.appendingPathComponent("no-such-folder").path] {
            let refused = await store.startPhoneDraft(item.id, shown: item.text, folder: missing)
            XCTAssertEqual(refused, "Выбери папку для поручений в настройках Алёны.")
        }

        // Another owner holds the journal: this one has a warning and no worker.
        let other = VikTasks(fixture: folder.appendingPathComponent("synthetic-agy"), file: journal, isPrivate: { false })
        try await wait { other.warning != nil }
        other.setPhoneDrafts([item])
        XCTAssertTrue(other.shownPhoneDrafts.isEmpty)
        let warned = await other.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
        XCTAssertEqual(warned, other.warning)

        // The note says something else than the card showed.
        let rewritten = "Сверь расписание автобуса у вокзала."
        try Data(rewritten.utf8).write(to: item.file)
        let changed = await store.startPhoneDraft(item.id, shown: item.text, folder: folder.path)
        XCTAssertEqual(changed, "Текст черновика изменился. Прочитайте его заново.")
        XCTAssertEqual(store.shownPhoneDrafts.map(\.text), [rewritten])

        let late = await store.startPhoneDraft(item.id, shown: rewritten, folder: folder.path,
                                               now: item.created.addingTimeInterval(PhoneTaskDraft.lifetime))
        XCTAssertEqual(late, "Черновик уже убран или устарел.")
        XCTAssertTrue(store.phoneDrafts.isEmpty)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(store.jobs.isEmpty)
        XCTAssertTrue(launches.isEmpty)
    }

    func testPhoneDraftListMergesByNoteAndExpires() throws {
        // No worker: the list needs none, and nothing is shown before the journal is read.
        let store = VikTasks(file: journal, isPrivate: { false })
        let older = try phoneDraft("Проверь часы работы пункта выдачи.", at: drafted.addingTimeInterval(-3_600))
        let newer = try phoneDraft()
        store.mergePhoneDrafts([newer])
        store.mergePhoneDrafts([older, newer])
        XCTAssertEqual(store.phoneDrafts, [older, newer])
        XCTAssertTrue(store.shownPhoneDrafts.isEmpty)
        store.expirePhoneDrafts(now: older.created.addingTimeInterval(PhoneTaskDraft.lifetime - 1))
        XCTAssertEqual(store.phoneDrafts, [older, newer])
        store.expirePhoneDrafts(now: older.created.addingTimeInterval(PhoneTaskDraft.lifetime))
        XCTAssertEqual(store.phoneDrafts, [newer])
    }
}
