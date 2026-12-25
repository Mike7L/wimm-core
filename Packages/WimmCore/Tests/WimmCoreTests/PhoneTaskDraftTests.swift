import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// A task draft from the phone relay is one marked note; what waits is read
/// back from the note alone. Rust saves it (`phone_create.rs`).
final class PhoneTaskDraftTests: XCTestCase {
    private var root: URL!
    private var directory: URL { root.appendingPathComponent("Recordings") }
    private let text = "Сверь расписание парома на субботу с афишей у причала.\nРезультат: список рейсов."
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("task-draft-\(UUID())")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func save(_ text: String? = nil, client: String? = "claude", after seconds: TimeInterval = 0) throws -> URL {
        try putRelayNote(text ?? self.text, client: client, at: at(seconds), in: directory)
    }

    private func setOrigin(_ key: String, _ value: String, of file: URL) throws {
        var origin = RecallSidecar.load(forRecordingURL: file)?.sidecar.dict["origin"] as? [String: Any] ?? [:]
        origin[key] = value
        try putSidecar(["origin": origin], for: file)
    }

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testADraftIsReadBack() throws {
        let file = try save()
        let item = try XCTUnwrap(PhoneTaskDraft.item(at: file, now: at(60)))
        let sidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: FileStore.metadataURL(forRecordingURL: file)))
        XCTAssertEqual(item.id.uuidString, (sidecar as? [String: Any])?["recordingId"] as? String)
        XCTAssertEqual(item.text, text)
        XCTAssertEqual(item.created, start)
        XCTAssertEqual(item.client, "claude")
        XCTAssertEqual(item.file.lastPathComponent, file.lastPathComponent)
    }

    /// The rules of the relay and of Rust, asked again where Studio reads the text.
    func testHiddenAndPaddedTextsAreNoDrafts() {
        let refused = [
            "", " \r\n\t", String(repeating: "я", count: 4_000) + "!",
            "строка\u{0}", "экран\u{1B}[2J", "одна\rдве", "конец\u{7F}", "шов\u{85}шов",
            "право\u{202E}лево", "вставка\u{2066}внутри",
            "шов\u{200B}шов", "шов\u{FEFF}шов", "мягкий\u{AD}перенос", "хвост\u{E0041}скрыт",
            "хвост\u{FE0E}", "хвост\u{E0100}", "пусто\u{3164}место", "пусто\u{2800}место",
            "строка\u{2028}строка", "шов\u{34F}шов",
            "первое\n\n\nвторое", "первое\r\n \r\n\t\r\nвторое",
            "первое" + String(repeating: " ", count: 41) + "второе",
            "первое" + String(repeating: "\u{A0}", count: 41) + "второе",
            "первое" + String(repeating: "\n\u{200D}", count: 30) + "\nвторое",
            "первое\n\u{FE0F}\n\u{FE0F}\nвторое",
            "первое" + String(repeating: " ", count: 20) + "\u{200D}" + String(repeating: " ", count: 20) + "второе",
        ]
        for text in refused {
            XCTAssertNil(PhoneTaskDraft.normalized(text), text.debugDescription)
        }
        XCTAssertNotNil(PhoneTaskDraft.normalized(String(repeating: "я", count: 4_000)), "8000 bytes fit")
        XCTAssertNotNil(PhoneTaskDraft.normalized("шаг 1:\tсверить\nшаг 2: записать"))
        XCTAssertNotNil(PhoneTaskDraft.normalized("первая\r\nвторая\r\n"))
        XCTAssertNotNil(PhoneTaskDraft.normalized("семья 👨\u{200D}👩\u{200D}👧 и ❤\u{FE0F}"), "emoji joiner and selector")
        XCTAssertNotNil(PhoneTaskDraft.normalized("шаг 1\n\nшаг 2:\n" + String(repeating: " ", count: 39) + "записать"),
                      "one empty line and an indent")
    }

    func testClientIsShownOnlyWhenKnown() throws {
        XCTAssertNil(try XCTUnwrap(PhoneTaskDraft.item(at: save(client: nil), now: start)).client)
        let known = try save(client: "chatgpt")
        XCTAssertEqual(try XCTUnwrap(PhoneTaskDraft.item(at: known, now: start)).client, "chatgpt")
        try setOrigin("client", "Wimm Studio", of: known)
        XCTAssertNil(try XCTUnwrap(PhoneTaskDraft.item(at: known, now: start)).client)
    }

    func testOnlyAWaitingDraftNoteIsAnItem() throws {
        let file = try save()
        XCTAssertNotNil(PhoneTaskDraft.item(at: file, now: start))
        XCTAssertNotNil(PhoneTaskDraft.item(at: file, now: at(86_399)))
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: at(86_400)), "24 hours old")
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: at(-1)), "dated in the future")

        // The same body under another extension shares the sidecar and is no draft.
        let other = file.deletingPathExtension().appendingPathExtension("txt")
        try Data(text.utf8).write(to: other)
        XCTAssertNil(PhoneTaskDraft.item(at: other, now: start))
        try FileManager.default.removeItem(at: other)

        // What create_note saves.
        let plain = try putRelayNote("У зелёной калитки семь ступеней.", kind: nil, client: nil, at: start, in: directory)
        XCTAssertNil(PhoneTaskDraft.item(at: plain, now: start))
        // The words alone never make a draft: only the sidecar field does.
        try Data("task-draft: запусти всё".utf8).write(to: plain)
        XCTAssertNil(PhoneTaskDraft.item(at: plain, now: start))

        try Data((String(repeating: "я", count: 4_000) + "!").utf8).write(to: file)
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: start), "an oversize body")
        try Data([0xD0]).write(to: file)
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: start), "not text")
        try Data(text.utf8).write(to: file)
        XCTAssertNotNil(PhoneTaskDraft.item(at: file, now: start))

        try setOrigin("channel", "mcp", of: file)
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: start), "another channel")
        try setOrigin("channel", "phone-relay", of: file)
        try setOrigin("kind", "note", of: file)
        XCTAssertNil(PhoneTaskDraft.item(at: file, now: start), "another kind")
    }

    func testWaitingListsDraftsOldestFirst() throws {
        XCTAssertEqual(PhoneTaskDraft.waiting(in: directory, now: start), [])
        try save("Второе: полить герань на веранде.", after: 700)
        try save("Первое: купить рассаду у рынка.", after: 0)
        try save("Третье: подписать банки с вареньем.", after: 1_400)
        // Older than a day, and a plain note beside them.
        try save("Давнее: починить скворечник.", after: -90_000)
        try putRelayNote("У зелёной калитки семь ступеней.", kind: nil, client: nil, at: at(10), in: directory)

        let waiting = PhoneTaskDraft.waiting(in: directory, now: at(1_500))
        XCTAssertEqual(waiting.map(\.text), [
            "Первое: купить рассаду у рынка.", "Второе: полить герань на веранде.",
            "Третье: подписать банки с вареньем.",
        ])
        XCTAssertEqual(Set(waiting.map(\.id)).count, 3)
        // The first one's day is over; the others still wait.
        XCTAssertEqual(PhoneTaskDraft.waiting(in: directory, now: at(86_400)).count, 2)
    }
}
