import XCTest
import WimmDocumentUI
import WimmInfrastructure
@testable import WimmStudio

final class StudioInboxTests: XCTestCase {
    /// The model over the real core: what changed since the copy before the last pass, the questions with their
    /// paragraphs, and the pass itself.
    @MainActor
    func testTheInboxShowsWhatAPassLeft() async throws {
        _ = try openTestLibrary()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["docs/.backups", "secretary/runs/20261031-184217-1f66"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        func write(_ text: String, _ name: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        let copy = "docs/.backups/me.2026-10-31-184217-before-secretary.md"
        try write("# Дом\n\n## Кухня\n\nСмету пришлют до пятницы.\n\nПлитку берём ту же.\n", copy)
        let text = "# Дом\n\n## Кухня\n\nСмету пришлют до пятницы, мастер уже есть. **[Q2]**\n\nПлитку берём ту же.\n"
        try write(text, "docs/me.md")
        try write("## Открытые вопросы\n\n- Q2. Кто мастер?\n", "secretary/review_queue.md")
        try write("2026-10-31T18:42:17+01:00 · 20261031-184217-1f66 · packet · S1 · Задач: 1.\n", "secretary/change_log.md")
        try write(#"{"backup":"\#(copy)"}"#, "secretary/runs/20261031-184217-1f66/run.json")

        let url = root.appendingPathComponent("docs/me.md"), inbox = StudioInboxModel()
        let document = try await PersonalDocument(file: url)
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }
        inbox.update(document: document, url: url)
        try await settle { !inbox.changes.isEmpty && !inbox.questions.isEmpty && !inbox.passes.isEmpty }
        let body = try XCTUnwrap(document.blocks.first { $0.markdown.hasPrefix("Смету") })
        XCTAssertEqual(inbox.changes.map(\.blockID), [body.id])
        XCTAssertEqual(inbox.changes.first?.previous, "Смету пришлют до пятницы.")
        XCTAssertEqual(inbox.questionsByBlock[body.id]?.map(\.number), [2])
        XCTAssertEqual(inbox.passes.map(\.runID), ["20261031-184217-1f66"])
        XCTAssertEqual(inbox.runBackups["20261031-184217-1f66"], inbox.baseline)
        XCTAssertEqual(inbox.headingsWithChanges(in: document), Set(document.headings(around: body.id).map(\.id)))
        XCTAssertNil(inbox.errorMessage)

        // Another version of the text: no place in the old one is shown for it.
        let next = try await PersonalDocument(text: "Вступление.\n\n" + text)
        inbox.update(document: next, url: url)
        XCTAssertTrue(inbox.changes.isEmpty)
        XCTAssertTrue(inbox.questionsByBlock.isEmpty)
        try await settle { !inbox.changes.isEmpty && !inbox.questionsByBlock.isEmpty }
        XCTAssertEqual(inbox.changes.map(\.blockID), [0, body.id + 1])
        XCTAssertEqual(inbox.questionsByBlock.keys.sorted(), [body.id + 1])

        inbox.markAllRead(next)
        XCTAssertEqual(inbox.baseline?.kind, .seen)
        try await settle { !inbox.isComputing }
        XCTAssertTrue(inbox.changes.isEmpty)
        inbox.clearWorkspace()
    }

    func testAnswerArchiveRoundTripsAndLoadsOlderInboxState() throws {
        let data = Data(#"{"seenBlocks":[],"questionsSeen":[2]}"#.utf8)
        var state = try JSONDecoder().decode(StudioInboxSeen.self, from: data)
        XCTAssertEqual(state.questionsSeen, [2])
        XCTAssertNil(state.answers)

        state.answers = [2: .init(question: .init(number: 2, text: "Когда?", sources: ["S1"]), text: "В августе.")]
        XCTAssertEqual(try JSONDecoder().decode(StudioInboxSeen.self, from: JSONEncoder().encode(state)), state)
    }

    func testUnreadableSeenFileIsSetAsideBeforeTheFirstSave() throws {
        let document = URL(fileURLWithPath: "/invented/\(UUID().uuidString)/me.md")
        let directory = StudioInboxSeen.directory(for: document)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let damaged = Data(#"{"seenBlocks":["маяк""#.utf8)
        try damaged.write(to: StudioInboxSeen.stateURL(for: document))

        var state = StudioInboxSeen.load(for: document)
        XCTAssertEqual(state, StudioInboxSeen())
        state.seenBlocks = ["новый"]
        state.save(for: document)
        state.save(for: document)
        XCTAssertEqual(StudioInboxSeen.load(for: document), state)
        let kept = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("seen.json.unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [damaged])
    }
}
