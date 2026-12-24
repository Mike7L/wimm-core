import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// The notification extension's note reads: what Swift asks of the Rust core,
/// with invented C functions in its place, and both together when
/// `WIMM_TEST_SEARCH_DYLIB` names a built `libwimm_core.dylib`.
final class PhoneNotesTests: XCTestCase {
    /// C functions capture nothing, so the invented core keeps its state here.
    private final class Stub: @unchecked Sendable {
        static let shared = Stub()
        private let lock = NSLock()
        private var requests: [[String: Any]] = []
        private var reply: String?
        private var onCall: (@Sendable () -> Void)?

        func reset(_ reply: String?, onCall: (@Sendable () -> Void)? = nil) {
            lock.withLock { requests = []; self.reply = reply; self.onCall = onCall }
        }
        var asked: [[String: Any]] { lock.withLock { requests } }
        func call(_ json: String) -> String? {
            let request = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            let (reply, action) = lock.withLock { requests.append(request); return (self.reply, onCall) }
            action?()
            return reply
        }
    }

    private static let found = #"{"ok":{"text":"[1]","count":1,"snippets":["маяк"],"stale":2}}"#
    private var root: URL!
    private var saved: [String: String?] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        for (name, value) in ["WIMM_BASE_DIR": root.path, "WIMM_PRIVATE_MODE": "0"] {
            saved[name] = ProcessInfo.processInfo.environment[name]
            setenv(name, value, 1)
        }
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        Stub.shared.reset(Self.found)
    }

    override func tearDown() {
        for (name, value) in saved {
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func notes(isTest: Bool = false) throws -> PhoneNotes {
        try XCTUnwrap(PhoneNotes(functions: .init(
            open: { _ in OpaquePointer(bitPattern: 1) },
            call: { _, request in Stub.shared.call(String(cString: request)).flatMap { strdup($0) } },
            free: { free($0) }, close: { _ in }), base: root, isTest: isTest))
    }

    private func put(_ name: String, _ text: String, _ fields: [String: Any] = [:]) throws {
        let file = FileStore.recordingsDirectory().appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { meta in
            meta["recordingId"] = UUID().uuidString
            meta.merge(fields) { $1 }
            return true
        }
    }

    func testRequestsCarryDatesAsMillisecondsAndNoEmptyFields() throws {
        let notes = try notes()
        XCTAssertEqual(try notes.search(.init(query: "маяк", since: "2026-12-05T08:00:00Z", until: " ", limit: 3)),
                       PhoneNotes.Answer(text: "[1]", count: 1, snippets: ["маяк"]))
        _ = try notes.recent(.init(days: 900), now: Date(timeIntervalSince1970: 100_000_000))
        _ = try notes.recent(.init(days: 7, since: "2026-12-05T08:00:00Z"))
        _ = try notes.recent(.init())
        _ = try notes.note(.init(id: "ABC"))
        let asked = Stub.shared.asked
        XCTAssertEqual(asked.map { Set($0.keys) }, [
            ["op", "private", "query", "since", "limit"], ["op", "private", "since"], ["op", "private", "since"],
            ["op", "private"], ["op", "private", "id"],
        ])
        XCTAssertTrue(asked.allSatisfy { $0["private"] as? Bool == false })
        XCTAssertEqual(asked[0]["since"] as? Int, 1_796_457_600_000)
        XCTAssertEqual(asked[1]["since"] as? Int, (100_000_000 - 365 * 86_400) * 1000)
        XCTAssertEqual(asked[2]["since"] as? Int, 1_796_457_600_000, "a date goes before a number of days")
        XCTAssertThrowsError(try notes.search(.init(query: "маяк", since: "вчера")))
    }

    func testDocumentRequestsArePassedOnAsTheRelaySentThem() throws {
        let notes = try notes()
        Stub.shared.reset(#"{"ok":{"text":null,"count":0,"snippets":[]}}"#)
        func sent<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }
        XCTAssertNil(try notes.outline(sent(#"{"max_depth":2,"offset":5}"#)).text, "no copy on this iPhone")
        _ = try notes.section(sent(#"{"sections":["Дом"],"offset":3,"limit_bytes":2000}"#))
        _ = try notes.find(sent(#"{"queries":["маяк","порт"]}"#))
        _ = try notes.openItems(sent("{}"))
        XCTAssertEqual(Stub.shared.asked as NSArray, [
            ["op": "phone_outline", "private": false, "max_depth": 2, "offset": 5],
            ["op": "phone_section", "private": false, "sections": ["Дом"], "offset": 3, "limit_bytes": 2000],
            ["op": "phone_find", "private": false, "queries": ["маяк", "порт"]],
            ["op": "phone_open_items", "private": false],
        ] as NSArray)
    }

    func testASavedNoteLeavesAHandOffOnce() throws {
        let notes = try notes(), offset = TimeZone.current.secondsFromGMT()
        try put("Wimm_1.md", "У калитки семь ступеней.")
        func reset(fresh: Bool) {
            Stub.shared.reset(#"{"ok":{"text":"{}","id":"A","file":"Wimm_1.md","repeated":\#(!fresh),"fresh":\#(fresh)}}"#)
        }
        reset(fresh: false)
        let request = try JSONDecoder().decode(PhoneNotes.CreateRequest.self, from: Data(#"{"title":"Т","markdown":"т"}"#.utf8))
        XCTAssertTrue(try notes.create(request).repeated)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0)
        XCTAssertEqual(Stub.shared.asked as NSArray, [
            ["op": "phone_create", "private": false, "title": "Т", "markdown": "т", "utc_offset": offset],
        ] as NSArray)

        reset(fresh: true)
        let test = try XCTUnwrap(self.notes(isTest: true))
        _ = try test.createDraft("т", client: nil, allowed: false)
        XCTAssertEqual(ShareUploadHandoff.pending().count, 0, "a test place sends nothing")
        let saved = try notes.createDraft("т", client: "claude", allowed: true)
        XCTAssertEqual(saved.file.lastPathComponent, "Wimm_1.md")
        XCTAssertEqual(ShareUploadHandoff.pending().map(\.handoff.syncId), [RecordingSyncMetadata.readSyncID(for: saved.file)?.rawValue])
        XCTAssertNil(RecordingSyncMetadata.readExplicitSyncID(for: saved.file), "the sidecar is not written again")
        XCTAssertEqual(Stub.shared.asked as NSArray, [
            ["op": "phone_draft", "private": false, "text": "т", "allowed": false, "test": true, "utc_offset": offset],
            ["op": "phone_draft", "private": false, "text": "т", "client": "claude", "allowed": true, "test": false, "utc_offset": offset],
        ] as NSArray)
    }

    func testPrivateModeRefusesBeforeAndAfterTheCall() async throws {
        let notes = try notes()
        Stub.shared.reset(Self.found) { setenv("WIMM_PRIVATE_MODE", "1", 1) }
        XCTAssertThrowsError(try notes.search(.init(query: "маяк"))) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        XCTAssertEqual(Stub.shared.asked.count, 1)
        for read in [
            { try notes.search(.init(query: "маяк")) }, { try notes.recent(.init()) }, { try notes.note(.init(id: "A")) },
            { try notes.outline(.init()) }, { try notes.section(.init(sections: ["Дом"])) },
            { try notes.find(.init(queries: ["маяк"])) }, { try notes.openItems(.init()) },
        ] {
            XCTAssertThrowsError(try read()) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        }
        for save in [{ try notes.create(.init(title: "Т", markdown: "т")) }, { try notes.createDraft("т", client: nil, allowed: true) }] {
            XCTAssertThrowsError(try save()) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        }
        do {
            _ = try await notes.publish()
            XCTFail("Private mode must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error)) }
        XCTAssertEqual(Stub.shared.asked.count, 1, "and nothing more is asked")
    }

    func testErrorsKeepTheirCodeAndAPublishRemovesTheOldFile() async throws {
        let notes = try notes()
        // The notification tells by the code whether to open Wimm.
        for code in ["phone_snapshot_missing", "phone_snapshot_outdated", "phone_snapshot_locked", "internal"] {
            Stub.shared.reset(#"{"error":{"code":"\#(code)","message":""}}"#)
            for read in [{ try notes.search(.init(query: "корзина")) }, { try notes.recent(.init()) }, { try notes.note(.init(id: "A")) }] {
                XCTAssertThrowsError(try read()) { XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: code)) }
            }
        }

        let old = PhoneNotes.directory.appendingPathComponent(LibraryRecallSource.cacheFileName)
        try FileManager.default.createDirectory(at: PhoneNotes.directory, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: old)
        Stub.shared.reset(#"{"ok":{"path":"/x","notes":1,"failed":0,"read":1,"written":true}}"#)
        let published = try await notes.publish()
        XCTAssertEqual(published.notes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(try PhoneNotes.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        Stub.shared.reset(#"{"error":{"code":"phone_snapshot_not_written","message":""}}"#)
        do {
            _ = try await notes.publish()
            XCTFail("must fail")
        } catch { XCTAssertEqual(error as? NoteReadError, NoteReadError(code: "phone_snapshot_not_written")) }
    }

    /// The real core, in the form the relay's tools have had since the Swift reader.
    func testTheRustCoreAnswersTheRelaysTools() async throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
        }
        let notes = try XCTUnwrap(PhoneNotes(functions: .init(library: URL(fileURLWithPath: path)), base: root))
        try put("Wimm_2026-10-21_12-00-01.txt", "Корзина у маяка / \"в кавычках\"\nвторая строка")
        try put("Wimm_2026-10-22_12-00-01.txt", "Две корзины: корзина и корзина", ["title": "Берег"])
        try put("Wimm_2026-10-23_12-00-01.txt", String(repeating: "Привет мир! ", count: 1200))
        try put("Wimm_2026-10-24_12-00-01.txt", "Ёлка в корзине")

        XCTAssertFalse(notes.isReady)
        XCTAssertThrowsError(try notes.search(.init(query: "корзина"))) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "phone_snapshot_missing"))
        }
        let published = try await notes.publish()
        XCTAssertEqual([published.notes, published.failed, published.read], [4, 0, 4])
        XCTAssertTrue(notes.isReady)

        func items(_ answer: PhoneNotes.Answer) throws -> [[String: Any]] {
            let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(answer.text).utf8)) as? [[String: Any]])
            XCTAssertEqual(items.count, answer.count)
            for item in items {
                XCTAssertEqual(Set(item.keys), ["id", "date", "text"])
                XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(item["date"] as? String)))
            }
            return items
        }
        func texts(_ answer: PhoneNotes.Answer) throws -> [String] { try items(answer).compactMap { $0["text"] as? String } }
        let basket = #"Корзина у маяка / "в кавычках" вторая строка"#

        // The most hits first, then the newest.
        XCTAssertEqual(try texts(notes.search(.init(query: "корзина"))),
                       ["Две корзины: корзина и корзина", "Ёлка в корзине", basket])
        XCTAssertEqual(try texts(notes.search(.init(query: "корзина", limit: 1))), ["Две корзины: корзина и корзина"])
        XCTAssertEqual(try texts(notes.search(.init(query: "нигде"))), [])
        XCTAssertEqual(try texts(notes.search(.init(query: "корзина", since: "2026-10-22", until: "2026-10-24T00:00"))),
                       ["Две корзины: корзина и корзина"])
        XCTAssertEqual(try notes.search(.init(query: "елка")).count, 1, "ё is е")
        XCTAssertEqual(try notes.search(.init(query: "берег")).snippets, ["Берег · Две корзины: корзина и корзина"], "a title is searched")
        XCTAssertThrowsError(try notes.search(.init(query: "?"))) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "invalid_request"))
        }

        let recent = try items(notes.recent(.init()))
        let previews = recent.compactMap { $0["text"] as? String }
        XCTAssertEqual(previews.count, 4)
        XCTAssertEqual([previews[0], previews[2], previews[3]], ["Ёлка в корзине", "Две корзины: корзина и корзина", basket])
        XCTAssertEqual(previews[1].count, 301)
        XCTAssertTrue(previews[1].hasPrefix("Привет мир! ") && previews[1].hasSuffix("…"))
        XCTAssertEqual(try texts(notes.recent(.init(since: "2026-10-22", limit: 2))), Array(previews.prefix(2)))

        for (index, item) in recent.enumerated() {
            let id = try XCTUnwrap(item["id"] as? String)
            let answer = try notes.note(.init(id: id.lowercased()))
            let note = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(answer.text).utf8)) as? [String: Any])
            XCTAssertEqual(Set(note.keys), ["id", "date", "text", "truncated"])
            XCTAssertEqual(note["id"] as? String, id)
            XCTAssertEqual(note["date"] as? String, item["date"] as? String)
            XCTAssertEqual(note["truncated"] as? Bool, index == 1)
            XCTAssertLessThanOrEqual(try XCTUnwrap(note["text"] as? String).utf8.count, 12_000)
        }
        XCTAssertNil(try notes.note(.init(id: "нет")).text)
    }

    /// A draft that the real core saves is one that Studio offers, and the note
    /// has the ID by which the app lists it.
    func testTheRustCoreSavesNotesAndDrafts() async throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
        }
        let notes = try XCTUnwrap(PhoneNotes(functions: .init(library: URL(fileURLWithPath: path)), base: root))
        let text = "Сверь расписание парома на субботу.\nРезультат: список рейсов."
        XCTAssertThrowsError(try notes.createDraft(text, client: "claude", allowed: false)) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "create_disabled"))
        }
        let draft = try notes.createDraft(text, client: "claude", allowed: true)
        let item = try XCTUnwrap(PhoneTaskDraft.waiting().first)
        XCTAssertEqual(item.text, text)
        XCTAssertEqual(item.client, "claude")
        XCTAssertEqual(ShareUploadHandoff.pending().map(\.handoff.syncId), [item.id.uuidString])
        XCTAssertEqual(ShareUploadHandoff.pending().map(\.handoff.relativePath), [FileStore.relativePath(for: draft.file)])
        for text in ["шов\u{200B}шов", "первое\n\n\nвторое", "а" + String(repeating: " ", count: 41) + "б"] {
            XCTAssertThrowsError(try notes.createDraft(text, client: nil, allowed: true))
        }

        let plain = try notes.create(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней."))
        XCTAssertEqual(try notes.create(.init(title: "Калитка", markdown: "У зелёной калитки семь ступеней.")).id, plain.id)
        XCTAssertEqual(PhoneTaskDraft.waiting().count, 1, "the plain note is no draft")
        for saved in [draft, plain] {
            let note = await NoteBuilder.build(file: saved.file, index: 0, metaRepo: MetadataRepository(),
                                               transcriptRepo: TranscriptRepository())
            XCTAssertEqual(note.id.uuidString, saved.id)
        }
        XCTAssertEqual(try notes.note(.init(id: plain.id)).snippets, ["У зелёной калитки семь ступеней."])
    }

    /// The copy as the app's sync stores it, read by the real core.
    func testTheRustCoreReadsTheSyncedDocument() throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
        }
        let notes = try XCTUnwrap(PhoneNotes(functions: .init(library: URL(fileURLWithPath: path)), base: root))
        XCTAssertNil(try notes.outline(.init()).text)

        let data = Data("# Личный документ\n\n## Друзья\n\nИван и Мария / \"в кавычках\".\n\n## Дела\n\nПозвонить Борису **[D12]**.\n".utf8)
        let digest = PersonalDocumentSnapshotInfo.digest(data)
        try PersonalDocumentSnapshotCache().store(
            .init(sha256: digest, byteCount: data.count, fileName: "doc.md",
                  publishedAt: Date(timeIntervalSince1970: 1_765_000_000), originDeviceId: "test-mac"), text: data)
        let version = digest.prefix(12)

        XCTAssertEqual(try notes.outline(.init(max_depth: 1)), PhoneNotes.Answer(
            text: ##"{"headings":[{"bytes":\##(data.count),"depth":1,"id":"b0","title":"# Личный документ"}],"total":1,"version":"\##(version)"}"##,
            count: 1, snippets: ["# Личный документ"]))
        let section = try notes.section(.init(sections: ["Друзья"]))
        XCTAssertEqual(section.snippets, ["## Друзья", #"Иван и Мария / "в кавычках"."#])
        XCTAssertTrue(try XCTUnwrap(section.text).contains(#"Мария / \"в кавычках\""#), "slashes stay as they are")
        XCTAssertEqual(try notes.find(.init(queries: ["Иван"])).count, 2)
        XCTAssertEqual(try notes.openItems(.init()), PhoneNotes.Answer(
            text: ##"{"items":[{"id":"b4","number":12,"path":"# Личный документ › ## Дела","text":"Позвонить Борису **[D12]**."}],"total":1,"version":"\##(version)"}"##,
            count: 1, snippets: ["Позвонить Борису **[D12]**."]))
        XCTAssertThrowsError(try notes.find(.init(queries: [" "]))) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "invalid_request"))
        }
    }
}
