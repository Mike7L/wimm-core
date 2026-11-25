import XCTest
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

final class DocumentFeedLogicTests: XCTestCase {
    private let baseline = """
    # Дом

    ## Кухня

    Смету пришлют до пятницы.

    Плитку берём ту же.
    """

    func testUnreadSkipsHeadingsAndReadParagraphs() {
        let current = PersonalDocument(text: """
        # Дом

        ## Кухня и ванная

        Смету пришлют до пятницы, мастер уже есть.

        Плитку берём ту же.

        Новый абзац про свет.
        """)
        let diff = StudioInbox.diff(baseline: baseline, current: current)
        let unread = DocumentFeed.unread(diff, current: current, seen: [])
        XCTAssertEqual(unread.map(\.text), ["Смету пришлют до пятницы, мастер уже есть.", "Новый абзац про свет."])

        let afterRead = DocumentFeed.unread(diff, current: current, seen: [unread[0].hash])
        XCTAssertEqual(afterRead.map(\.text), ["Новый абзац про свет."])
    }

    func testAnsweredQuestionsHideUntilTheQueueDropsThem() {
        let queue = """
        ## Открытые вопросы

        - **Q12. Кухня.** Какую плитку? [S4]
          - a) Ту же
          - b) Новую
        - Q11. Когда смета?
        """
        let answered: [Int: DocumentFeedState.Answer] = [12: .init(text: "вариант a: Ту же", noteFile: "n.txt"),
                                                        9: .init(text: "x", noteFile: "old.txt")]
        XCTAssertEqual(DocumentFeed.openQuestions(queue: queue, answered: answered).map(\.number), [11])
        XCTAssertEqual(Set(DocumentFeed.pruned(answered, queue: queue).keys), [12], "Q9 left the queue")
    }

    func testHeadingPathsAndReadingText() {
        let document = PersonalDocument(text: baseline)
        let body = document.blocks.first { if case .body = $0.kind { return true }; return false }!
        XCTAssertEqual(DocumentFeed.headingPaths(in: document)[body.id], ["Дом", "Кухня"])
        XCTAssertEqual(DocumentFeed.readingMarkdown("Плитку берём ту же. **[Q12]**"), "Плитку берём ту же.")
        XCTAssertEqual(DocumentFeed.readingMarkdown("Заказать плитку [S4] **[D7]** **[Q12]**"), "Заказать плитку [S4]",
                       "an open-matter marker is bookkeeping, not text")
        XCTAssertEqual(DocumentFeed.readingMarkdown("Заказать плитку [S4] **[D]**"), "Заказать плитку [S4]")
    }

    func testReplyAnchorCarriesTheParagraphAndMergesIntoOrigin() throws {
        let document = PersonalDocument(text: baseline)
        let body = document.blocks.last!
        let anchor = DocumentReplyAnchor(block: body, in: document, docName: "me.md").reacting(.unclear)
        XCTAssertEqual(anchor.originFields["source"], "personal-document")
        XCTAssertEqual(anchor.originFields["heading"], "Кухня")
        XCTAssertEqual(anchor.originFields["quote"], "Плитку берём ту же.")
        XCTAssertTrue(anchor.originFields["prompt"]?.contains("❓") == true)

        try FileStore.ensureDirectoryExists()
        let note = FileStore.recordingsDirectory().appendingPathComponent("reply-\(UUID().uuidString).txt")
        try Data("❓ Непонятно".utf8).write(to: note)
        FileStore.upsertMetadata(for: note, updates: [NoteOrigin.metadataKey: ["platform": "iPhone"]])
        try anchor.stamp(note)
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: note))
        let origin = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["origin"] as? [String: Any])
        XCTAssertEqual(origin["platform"] as? String, "iPhone", "device keys stay")
        XCTAssertEqual(origin["heading"] as? String, "Кухня")
    }

    func testQuestionAnchorNamesTheQuestion() {
        let question = SecretaryReviewQueue.Question(number: 58, text: "Куда поставить абзац?", sources: [])
        let anchor = DocumentReplyAnchor(question: question)
        XCTAssertEqual(anchor.question, 58)
        XCTAssertEqual(anchor.originFields["source"], "review-question")
        XCTAssertTrue(anchor.originFields["prompt"]?.contains("Q58") == true)
    }
}
