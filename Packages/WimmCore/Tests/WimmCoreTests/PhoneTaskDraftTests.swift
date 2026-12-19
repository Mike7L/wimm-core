import CryptoKit
import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// A task draft from the phone relay is one marked note. Saving it starts
/// nothing; what waits is read back from the note alone.
final class PhoneTaskDraftTests: XCTestCase {
    private var root: URL!
    private var directory: URL { root.appendingPathComponent("Recordings") }
    private var receipts: URL { root.appendingPathComponent("Cache/receipts.json") }
    private let text = "Сверь расписание парома на субботу с афишей у причала.\nРезультат: список рейсов."
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("task-draft-\(UUID())")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func save(_ text: String? = nil, client: String? = "claude", after seconds: TimeInterval = 0,
                      allowed: Bool = true, isPrivate: Bool = false) throws -> PhoneTaskDraft.Reply {
        try VoiceNoteCreate.saveTaskDraft(text: text ?? self.text, client: client, allowed: { allowed },
                                          directory: directory, receipts: receipts,
                                          now: start.addingTimeInterval(seconds), isPrivate: { isPrivate })
    }

    private func notes(in place: URL? = nil) throws -> [URL] {
        let directory = place ?? self.directory
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
    }

    private func sidecar(of file: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func setOrigin(_ key: String, _ value: String, of file: URL) throws {
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { metadata in
            var origin = metadata["origin"] as? [String: Any] ?? [:]
            origin[key] = value
            metadata["origin"] = origin
            return true
        }
    }

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testSavedDraftIsAnOrdinaryMarkedNoteAndReadsBack() async throws {
        let reply = try save()
        XCTAssertFalse(reply.repeated)
        let file = try XCTUnwrap(notes().first)
        XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
        let raw = try sidecar(of: file)
        XCTAssertEqual(raw["origin"] as? [String: String],
                       ["source": "agent-discussion", "channel": "phone-relay", "kind": "task-draft", "client": "claude"])
        XCTAssertEqual(raw["title"] as? String, "Поручение: Сверь расписание парома на субботу с афишей у причала.")
        let note = await NoteBuilder.build(file: file, index: 0, metaRepo: MetadataRepository(),
                                           transcriptRepo: TranscriptRepository())
        XCTAssertEqual(note.id.uuidString, reply.id)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(reply)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(json.keys),
                       ["status", "id", "created", "expires", "bytes", "repeated", "started", "delivery", "next"])
        XCTAssertEqual(json["status"] as? String, "draft_saved")
        XCTAssertEqual(json["started"] as? Bool, false)
        XCTAssertEqual(json["bytes"] as? Int, text.utf8.count)
        XCTAssertEqual(json["delivery"] as? String, "test_only")
        XCTAssertEqual(reply.created, start)
        XCTAssertEqual(reply.expires, at(86_400))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("паром"), "the reply never echoes the text")
        let stored = try String(contentsOf: receipts, encoding: .utf8)
        XCTAssertFalse(stored.contains("паром"), "the receipts file holds no text")

        // The reply's id is the one get_note reads.
        let read = try XCTUnwrap(VoiceNoteCreate.note(id: reply.id, directory: directory, receipts: receipts))
        XCTAssertEqual(read.text, text)

        let item = try XCTUnwrap(PhoneTaskDraft.item(at: file, now: at(60)))
        XCTAssertEqual(item.id.uuidString, raw["recordingId"] as? String)
        XCTAssertEqual(item.text, text)
        XCTAssertEqual(item.created, start)
        XCTAssertEqual(item.client, "claude")
        XCTAssertEqual(item.file.lastPathComponent, file.lastPathComponent)
    }

    func testRepeatInsideWindowIsTheSameDraft() throws {
        let first = try save()
        let again = try save(after: 599)
        XCTAssertTrue(again.repeated)
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(again.created, first.created)
        // Line ends and outer blanks are not part of the text.
        let spaced = "  " + text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        XCTAssertEqual(try save(spaced, after: 5).id, first.id)
        XCTAssertEqual(try notes().count, 1)
        XCTAssertNotEqual(try save(after: 600).id, first.id, "after the window the same words are a new draft")
        XCTAssertEqual(try notes().count, 2)
    }

    func testNoteAndDraftWithTheSameWordsAreTwoNotes() throws {
        let request = VoiceNoteCreate.Request(title: PhoneTaskDraft.title(for: text), markdown: text)
        let note = try VoiceNoteCreate.save(request, directory: directory, receipts: receipts, now: start)
        let draft = try save(after: 1)
        XCTAssertFalse(draft.repeated)
        XCTAssertNotEqual(draft.id, note.id)
        XCTAssertEqual(try notes().count, 2)
        XCTAssertEqual(PhoneTaskDraft.waiting(in: directory, now: at(2)).count, 1, "the plain note is no draft")

        // A plain note's hash is what it was before drafts existed.
        var hasher = SHA256()
        hasher.update(data: Data(request.title.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(text.utf8))
        let plain = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipts)) as? [[String: Any]])
        XCTAssertEqual(entries.first?["hash"] as? String, plain)
        XCTAssertNotEqual(entries.last?["hash"] as? String, plain)
    }

    func testSaveCutOffIsFinishedNotDuplicated() throws {
        let first = try save()
        let file = try XCTUnwrap(notes().first)
        let sidecarFile = FileStore.metadataURL(forRecordingURL: file)
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipts)) as? [[String: Any]])
        entries[0]["note"] = nil
        let reserved = try JSONSerialization.data(withJSONObject: entries)

        // Died with half the text on disk and no sidecar.
        try reserved.write(to: receipts)
        try FileManager.default.removeItem(at: sidecarFile)
        try Data("Сверь".utf8).write(to: file)
        let resumed = try save(after: 6)
        XCTAssertEqual(resumed.id, first.id)
        XCTAssertTrue(resumed.repeated)
        XCTAssertEqual(resumed.created, first.created)
        XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
        XCTAssertEqual((try sidecar(of: file)["origin"] as? [String: String])?["kind"], "task-draft")
        // Died right after the reservation.
        try reserved.write(to: receipts)
        try FileManager.default.removeItem(at: sidecarFile)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try save(after: 9).id, first.id)
        XCTAssertEqual(try notes().count, 1)
    }

    func testRefusedDraftsWriteNothing() throws {
        XCTAssertThrowsError(try save(isPrivate: true)) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        XCTAssertThrowsError(try save(allowed: false)) { XCTAssertTrue($0 is VoiceNoteCreate.DraftDisabled) }
        // Private mode is asked first, the switch second, the text last.
        XCTAssertThrowsError(try save(" \n", allowed: false, isPrivate: true)) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        XCTAssertThrowsError(try save(" \n", allowed: false)) { XCTAssertTrue($0 is VoiceNoteCreate.DraftDisabled) }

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
            XCTAssertFalse(PhoneTaskDraft.accepts(text), text.debugDescription)
            XCTAssertThrowsError(try save(text), text.debugDescription) {
                XCTAssertFalse($0 is VoiceNoteCreate.DraftDisabled)
                XCTAssertFalse(PrivateMode.isRefusal($0))
            }
        }
        XCTAssertTrue(PhoneTaskDraft.accepts(String(repeating: "я", count: 4_000)), "8000 bytes fit")
        XCTAssertTrue(PhoneTaskDraft.accepts("шаг 1:\tсверить\nшаг 2: записать"))
        XCTAssertTrue(PhoneTaskDraft.accepts("первая\r\nвторая\r\n"))
        XCTAssertTrue(PhoneTaskDraft.accepts("семья 👨\u{200D}👩\u{200D}👧 и ❤\u{FE0F}"), "emoji joiner and selector")
        XCTAssertTrue(PhoneTaskDraft.accepts("шаг 1\n\nшаг 2:\n" + String(repeating: " ", count: 39) + "записать"),
                      "one empty line and an indent")

        XCTAssertEqual(try notes().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipts.path), "no reservation is left")
    }

    func testNoteThatLostItsMarkIsNotAnsweredAgain() throws {
        let first = try save()
        let file = try XCTUnwrap(notes().first)
        // A sidecar another writer made first carries no origin.
        _ = try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { dict in
            dict["origin"] = nil
            return true
        }
        XCTAssertThrowsError(try save(after: 5))
        let second = try save(after: 9)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertFalse(second.repeated)
        XCTAssertEqual(try notes().count, 2)
        // The note without the mark is never offered; the new one is.
        let waiting = PhoneTaskDraft.waiting(in: directory, now: start.addingTimeInterval(10))
        XCTAssertEqual(waiting.map(\.file.lastPathComponent),
                       try notes().map(\.lastPathComponent).filter { $0 != file.lastPathComponent })
    }

    func testClientIsKeptOnlyWhenKnown() throws {
        _ = try save(client: "gemini")
        let unknown = try XCTUnwrap(notes().first)
        XCTAssertEqual(try sidecar(of: unknown)["origin"] as? [String: String],
                       ["source": "agent-discussion", "channel": "phone-relay", "kind": "task-draft"])
        XCTAssertNil(try XCTUnwrap(PhoneTaskDraft.item(at: unknown, now: start)).client)

        _ = try save("Запиши показания счётчика воды в таблицу.", client: "chatgpt", after: 1)
        let known = try XCTUnwrap(notes().first { $0 != unknown })
        XCTAssertEqual(try XCTUnwrap(PhoneTaskDraft.item(at: known, now: at(1))).client, "chatgpt")
        // A name that reached the sidecar some other way is not shown either.
        try setOrigin("client", "Wimm Studio", of: known)
        XCTAssertNil(try XCTUnwrap(PhoneTaskDraft.item(at: known, now: at(1))).client)
    }

    func testOnlyAWaitingDraftNoteIsAnItem() throws {
        _ = try save()
        let file = try XCTUnwrap(notes().first)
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
        _ = try VoiceNoteCreate.save(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней."),
                                     directory: directory, receipts: receipts, now: start)
        let plain = try XCTUnwrap(notes().first { $0 != file })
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
        _ = try save("Второе: полить герань на веранде.", after: 700)
        _ = try save("Первое: купить рассаду у рынка.", after: 0)
        _ = try save("Третье: подписать банки с вареньем.", after: 1_400)
        // Older than a day, and a plain note beside them.
        _ = try save("Давнее: починить скворечник.", after: -90_000)
        _ = try VoiceNoteCreate.save(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней."),
                                     directory: directory, receipts: receipts, now: at(10))

        let waiting = PhoneTaskDraft.waiting(in: directory, now: at(1_500))
        XCTAssertEqual(waiting.map(\.text), [
            "Первое: купить рассаду у рынка.", "Второе: полить герань на веранде.",
            "Третье: подписать банки с вареньем.",
        ])
        XCTAssertEqual(Set(waiting.map(\.id)).count, 3)
        // The first one's day is over; the others still wait.
        XCTAssertEqual(PhoneTaskDraft.waiting(in: directory, now: at(86_400)).count, 2)
    }

    func testTitleIsTheFirstLineCut() {
        XCTAssertEqual(PhoneTaskDraft.title(for: "\n  Полить герань  \nи фикус"), "Поручение: Полить герань")
        XCTAssertEqual(PhoneTaskDraft.title(for: String(repeating: "я", count: 80)),
                       "Поручение: " + String(repeating: "я", count: 60))
        XCTAssertEqual(PhoneTaskDraft.title(for: " \n"), "Поручение")
    }

    /// The library save, as the notification extension calls it.
    func testLibraryDraftLeavesATagLessHandOffAndOneSidecarWrite() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", root.path, 1)
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        defer {
            unsetenv("WIMM_BASE_DIR")
            unsetenv("WIMM_PRIVATE_MODE")
        }
        try FileStore.ensureDirectoryExists()

        XCTAssertThrowsError(try VoiceNoteCreate.saveTaskDraft(text: text, client: "chatgpt", allowed: { false }))
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0, "a refused draft leaves no hand-off")

        let reply = try VoiceNoteCreate.saveTaskDraft(text: text, client: "chatgpt", allowed: { true })
        XCTAssertEqual(reply.delivery, "waits_for_phone_sync")
        XCTAssertFalse(reply.repeated)
        let file = try XCTUnwrap(notes(in: FileStore.recordingsDirectory()).first)
        let item = try XCTUnwrap(PhoneTaskDraft.item(at: file))

        let handoff = try XCTUnwrap(ShareUploadHandoff.pending().first?.handoff)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 1)
        XCTAssertEqual(handoff.syncId, item.id.uuidString)
        XCTAssertNil(handoff.changeTag)
        XCTAssertNil(handoff.uploadedAt)
        let named = FileStore.resolveRelativePath(handoff.relativePath)
        XCTAssertEqual(named.lastPathComponent, file.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: named.path))
        // The id is the note's own: nothing wrote the sidecar a second time.
        XCTAssertNil(RecordingSyncMetadata.readExplicitSyncID(for: file))
        XCTAssertNil(try sidecar(of: file)[RecordingSyncMetadata.syncUpdatedAtKey])

        // The app took the hand-off; a repeat leaves it again and makes no second note.
        try FileManager.default.removeItem(at: try XCTUnwrap(ShareUploadHandoff.pending().first?.file))
        let again = try VoiceNoteCreate.saveTaskDraft(text: text, client: "chatgpt", allowed: { true })
        XCTAssertTrue(again.repeated)
        XCTAssertEqual(again.id, reply.id)
        XCTAssertEqual(ShareUploadHandoff.pending().map { $0.handoff.syncId }, [item.id.uuidString])
        XCTAssertEqual(PhoneTaskDraft.waiting().map(\.id), [item.id])
    }
}
