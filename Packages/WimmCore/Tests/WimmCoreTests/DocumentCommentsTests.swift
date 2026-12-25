import XCTest
@testable import WimmInfrastructure

/// Comments over the real core: the file, the anchors and the places.
final class DocumentCommentsTests: XCTestCase {
    private var root: URL!
    private var document: URL { root.appendingPathComponent("docs/me.md") }

    override func setUpWithError() throws {
        try useBuiltCore()
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("secretary"), withIntermediateDirectories: true)
    }
    override func tearDown() { if let root { try? FileManager.default.removeItem(at: root) } }

    private func target(_ quote: TextQuoteSelector) -> CommentTarget {
        CommentTarget(documentURL: document, section: "work", heading: "Работа", selector: quote)
    }

    func testAThreadIsWrittenAnsweredAndPlaced() async throws {
        let text = "<a id=\"work\"></a>\n## Работа\n\nУтро: **кофе**. Вечер: кофе с молоком.\n"
        let store = try DocumentCommentStore(document: document)
        XCTAssertEqual(store.doc, "docs/me.md")
        XCTAssertEqual(store.fileURL.lastPathComponent, "threads.jsonl")
        let empty = try await store.load()
        XCTAssertTrue(empty.threads.isEmpty, "no file yet")

        let drawn = "Утро: кофе. Вечер: кофе с молоком."
        let second = (drawn as NSString).range(of: "кофе", options: .backwards)
        let selector = try await QuotedText(second, of: drawn).selector()
        let ranges = try await TextQuoteSelector.ranges(of: [selector, .init(quote: "чай", prefix: "", suffix: "")], in: drawn)
        XCTAssertEqual(ranges, [second, nil])

        try await store.add(on: target(selector), text: "Какой?", reaction: nil, via: "voice:Recordings/a.m4a.meta.json#t=4.2-11.8")
        try await store.add(on: target(selector), text: nil, reaction: "🔥")
        try await store.add(on: target(.init(quote: "чай", prefix: "", suffix: "")), text: nil, reaction: DocumentReaction.unclear.emoji)
        let written = try await store.load().threads
        XCTAssertEqual(written.map(\.isReaction), [false, true, true])
        XCTAssertEqual(written.map(\.root.intent), [nil, "custom", "unclear"])
        XCTAssertEqual(written[0].root.via, "voice:Recordings/a.m4a.meta.json#t=4.2-11.8")
        XCTAssertEqual(written[0].selector, selector)
        XCTAssertEqual(written[0].root.author, DocumentCommentAuthor.owner)

        try await store.reply(to: written[0].id, text: "Чёрный", author: DocumentCommentAuthor.secretary, status: .answered)
        try await store.setStatus(.resolved, of: written[1].id, author: DocumentCommentAuthor.owner)
        // An agent left a broken line.
        let handle = try FileHandle(forWritingTo: store.fileURL)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{not json\n".utf8)); try handle.close()
        let snapshot = try await store.load()
        XCTAssertEqual(snapshot.skipped, 1)
        XCTAssertEqual(snapshot.threads.map(\.status), [.answered, .resolved, .open])
        XCTAssertEqual(snapshot.threads[0].replies.map(\.text), ["Чёрный"])

        // The threads go back as they were listed, replies and all.
        let shown = try await PersonalDocument(text: text)
        let places = try await shown.place(snapshot.threads)
        let body = try XCTUnwrap(shown.blocks.last)
        XCTAssertEqual(places, [written[0].id: body.id, written[1].id: body.id])
    }

    func testOutsideAWorkspaceTheCommentsStandBesideTheDocument() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("secretary"))
        let store = try DocumentCommentStore(document: document)
        XCTAssertEqual(store.fileURL.lastPathComponent, "me.threads.jsonl")
        XCTAssertEqual(store.doc, "me.md")
    }
}
