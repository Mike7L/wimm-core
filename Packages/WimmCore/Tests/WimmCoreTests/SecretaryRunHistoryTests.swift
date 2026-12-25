import Foundation
import XCTest
@testable import WimmSecretary
import WimmDomain

/// The secretary window's read side: run history, format switch, effort preference.
final class SecretaryRunHistoryTests: XCTestCase {
    private var root: URL!
    private var workspace: SecretaryWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("run-history-\(UUID().uuidString)")
        for name in ["docs", "secretary/protocol", "secretary/runs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "# Документ\n".write(to: root.appendingPathComponent("docs/me.md"), atomically: true, encoding: .utf8)
        try useBuiltCore()
        workspace = try XCTUnwrap(SecretaryWorkspace(document: root.appendingPathComponent("docs/me.md")))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func run(_ id: String, cost: Double, report: [String: Any]? = nil) throws {
        let directory = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var record = SecretaryRunRecord(id: id, kind: .pass, doc: "me", executor: "claude", threadIDs: [], startedAt: "2026-10-31T20:00:00Z")
        record.outcome = .succeeded; record.costUSD = cost
        record.hostQueues = SecretaryHostQueues(waitingForText: 3, waitingForViewing: 1, skipped: 2, unfinished: 4)
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("run.json"))
        if let report {
            try JSONSerialization.data(withJSONObject: report).write(to: directory.appendingPathComponent(SecretaryEditsReport.fileName))
        }
    }

    private func source(_ id: String, _ outcome: String, _ reason: String? = nil, file: String? = nil) -> [String: Any] {
        var fields = ["id": id, "file": file.map { "/library/\($0)" } ?? "\(id).txt", "sha256": "x", "text": "t", "analysis": "a", "outcome": outcome]
        fields["reason"] = reason
        return fields
    }

    private func edit(_ operation: String, _ block: String, _ source: String, deleted: String? = nil) -> [String: Any] {
        var fields: [String: Any] = ["index": 0, "operation": operation, "target": block, "sources": [source]]
        fields["deleted"] = deleted
        return fields
    }

    private func report(accepted: Bool = true, edits: [[String: Any]], sources: [[String: Any]]) -> [String: Any] {
        var fields: [String: Any] = ["format": 2, "accepted": accepted, "edits": edits, "sources": sources,
                                     "ignoredSources": [String](), "lazyReply": false, "summary": "Итог"]
        if !accepted { fields["rejection"] = "нет источников" }
        return fields
    }

    func testRecentListsRunsNewestFirstAndSkipsNonRuns() throws {
        try run("20261031-190000-aaaa", cost: 0.1)
        try run("20261031-200000-bbbb", cost: 0.3)
        try FileManager.default.createDirectory(at: workspace.runDirectory("context-sample-20261031"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace.runDirectory("20261031-210000-cccc"), withIntermediateDirectories: true)

        let runs = SecretaryRunHistory.recent(workspace)
        XCTAssertEqual(runs.map(\.id), ["20261031-200000-bbbb", "20261031-190000-aaaa"])
        XCTAssertEqual(runs.first?.record?.costUSD, 0.3)
        XCTAssertEqual(runs.first?.record?.hostQueues?.unfinished, 4)
        XCTAssertNotNil(runs.first?.startedAt)
        XCTAssertEqual(SecretaryRunHistory.recent(workspace, limit: 1).count, 1)
    }

    func testFormatTwoReportIsSummarized() throws {
        let report = report(
            edits: [edit("replace_text", "b3", "S1", deleted: "старый текст"), edit("insert_under_heading", "b5", "S2")],
            sources: [source("S1", "used"), source("S2", "used"), source("S3", "reviewed"),
                      source("S4", "unfinished", "нужен раздел"), source("S5", "unmentioned")])
        try run("20261031-200000-bbbb", cost: 0.3, report: report)

        let edits = try XCTUnwrap(SecretaryRunHistory.recent(workspace).first?.edits)
        XCTAssertTrue(edits.accepted)
        XCTAssertEqual(edits.editCount, 2)
        XCTAssertEqual(edits.count("used"), 2)
        XCTAssertEqual(edits.count("reviewed"), 1)
        XCTAssertEqual(edits.count("unmentioned"), 1)
        XCTAssertEqual(edits.count("rejected"), 0)
        XCTAssertEqual(edits.unfinished, [.init(source: "S4", detail: "нужен раздел")])
        XCTAssertEqual(edits.deleted, [.init(source: "S1", detail: "старый текст")])
    }

    func testDigestCountsChangesAndNamesTheSourcesAndQuestions() throws {
        var report = report(
            edits: [edit("replace_text", "b3", "S1", deleted: "старый текст"), edit("insert_after", "b5", "S2"), edit("insert_after", "b6", "S2", deleted: "")],
            sources: [source("S1", "used", file: "Wimm_2026-11-20_09-15-00.m4a"),
                      source("S2", "used", file: "Wimm_2026-11-21_18-42-10.txt"),
                      source("S3", "reviewed", "повтор записи от 18 ноября", file: "Wimm_2026-11-19_08-00-00.m4a"),
                      source("S4", "unfinished", "расшифровка оборвана", file: "Wimm_2026-11-21_10-00-00.m4a"),
                      source("S5", "unmentioned", file: "Wimm_2026-11-21_11-00-00.m4a"),
                      source("S6", "rejected", file: "Wimm_2026-11-21_12-00-00.m4a")])
        report["previews"] = [["id": "S7", "file": "/library/import.pdf", "outcome": "not_a_note", "reason": "прайс-лист"],
                              ["id": "S8", "file": "/library/big.pdf", "outcome": "left_blocked"]]
        report["statusUpdates"] = [["block": "b9", "heading": "Работа", "accepted": true],
                                   ["block": "b10", "heading": "Деньги", "accepted": false, "reason": "без даты"]] as [[String: Any]]
        let id = "20261121-231206-aaaa"
        try run(id, cost: 0.1, report: report)
        var record = try XCTUnwrap(SecretaryRunRecord.read(workspace.runDirectory(id)))
        record.result = SecretaryResult(summary: "Итог", reviewedSources: [], sourceDecisions: [], changedFiles: [],
                                        questions: ["Договор подписан?", "Залог или оплата?"])
        try JSONEncoder().encode(record).write(to: workspace.runDirectory(id).appendingPathComponent("run.json"))
        try "## Открытые вопросы\n\n- **Q41.** Старый вопрос?\n\n## Разрешено\n\n- Q57. Закрытый.\n"
            .write(to: workspace.runDirectory(id).appendingPathComponent(SecretaryEditsReport.queueBeforeName), atomically: true, encoding: .utf8)

        let digest = try XCTUnwrap(SecretaryRunHistory.recent(workspace).first?.digest)
        XCTAssertTrue(digest.accepted)
        XCTAssertEqual(digest.sourceCount, 8)
        XCTAssertEqual(digest.changed, 2, "one replacing edit and one rewritten status line")
        XCTAssertEqual(digest.added, 2)
        XCTAssertEqual(digest.used.map(\.id), ["S1", "S2"])
        XCTAssertEqual(digest.leftOut, [.init(id: "S3", file: "/library/Wimm_2026-11-19_08-00-00.m4a", reason: "повтор записи от 18 ноября"),
                                        .init(id: "S7", file: "/library/import.pdf", reason: "прайс-лист")])
        XCTAssertEqual(digest.unfinished.map(\.reason), ["расшифровка оборвана"])
        XCTAssertEqual(digest.returned.map(\.id), ["S5", "S6"])
        XCTAssertEqual(digest.questions, [58, 59], "numbered after the highest Q in the queue before the pass, resolved ones included")
        let dates = try XCTUnwrap(digest.noteDates)
        XCTAssertEqual(dates.lowerBound, FileStore.recordingDateFromFileName(URL(fileURLWithPath: "Wimm_2026-11-19_08-00-00.m4a")))
        XCTAssertEqual(dates.upperBound, FileStore.recordingDateFromFileName(URL(fileURLWithPath: "Wimm_2026-11-21_18-42-10.txt")))
    }

    func testDigestOfARefusedReplyWritesNothing() throws {
        let report = report(accepted: false, edits: [edit("insert_after", "b5", "S1")], sources: [source("S1", "rejected")])
        try run("20261121-231206-bbbb", cost: 0.1, report: report)

        let digest = try XCTUnwrap(SecretaryRunHistory.recent(workspace).first?.digest)
        XCTAssertFalse(digest.accepted)
        XCTAssertEqual([digest.changed, digest.added, digest.questions.count], [0, 0, 0])
        XCTAssertEqual(digest.returned.map(\.id), ["S1"])
        XCTAssertNil(digest.noteDates)
        XCTAssertNil(SecretaryRunHistory.load(workspace.runDirectory("missing")).digest)
    }

    func testEffortPreferenceIgnoresUnknownValues() {
        let defaults = UserDefaults(suiteName: "effort-\(UUID().uuidString)")!
        XCTAssertEqual(SecretaryEffortSetting.preferred(defaults: defaults), "")
        SecretaryEffortSetting.store("high", defaults: defaults)
        XCTAssertEqual(SecretaryEffortSetting.preferred(defaults: defaults), "high")
        defaults.set("max", forKey: SecretaryEffortSetting.defaultsKey)
        XCTAssertEqual(SecretaryEffortSetting.preferred(defaults: defaults), "")
        SecretaryEffortSetting.store("", defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SecretaryEffortSetting.defaultsKey))
    }
}
