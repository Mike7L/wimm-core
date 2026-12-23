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
    private static let missing = #"{"error":{"code":"phone_snapshot_missing","message":""}}"#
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

    private func notes() throws -> PhoneNotes {
        try XCTUnwrap(PhoneNotes(functions: .init(
            open: { _ in OpaquePointer(bitPattern: 1) },
            call: { _, request in Stub.shared.call(String(cString: request)).flatMap { strdup($0) } },
            free: { free($0) }, close: { _ in }), base: root))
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

    func testPrivateModeRefusesBeforeAndAfterTheCall() async throws {
        let notes = try notes()
        Stub.shared.reset(Self.found) { setenv("WIMM_PRIVATE_MODE", "1", 1) }
        XCTAssertThrowsError(try notes.search(.init(query: "маяк"))) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        XCTAssertEqual(Stub.shared.asked.count, 1)
        for read in [{ try notes.search(.init(query: "маяк")) }, { try notes.recent(.init()) }, { try notes.note(.init(id: "A")) }] {
            XCTAssertThrowsError(try read()) { XCTAssertTrue(PrivateMode.isRefusal($0)) }
        }
        do {
            _ = try await notes.publish()
            XCTFail("Private mode must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error)) }
        XCTAssertEqual(Stub.shared.asked.count, 1, "and nothing more is asked")
    }

    /// The Swift reader's file answers until the updated app has run, and only then.
    func testTheOldFileStandsInOnlyWhileThereIsNoNewOne() async throws {
        try put("Wimm_2026-10-21_12-00-01.txt", "Корзина у маяка")
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: VoiceNoteSearch.directory)
        let old = VoiceNoteSearch.directory.appendingPathComponent(LibraryRecallSource.cacheFileName)
        let notes = try notes()

        Stub.shared.reset(Self.missing)
        XCTAssertThrowsError(try notes.search(.init(query: "корзина"))) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile, "the notification asks to open Wimm")
        }
        try await source.publishForVoiceSearch()
        let hits = try notes.search(.init(query: "корзина"))
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.snippets, ["Корзина у маяка"])
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(hits.text).utf8)) as? [[String: Any]])
        XCTAssertEqual(Set(items[0].keys), ["id", "date", "text"])
        XCTAssertEqual(try notes.recent(.init()).count, 1)
        let one = try notes.note(.init(id: XCTUnwrap(items[0]["id"] as? String)))
        XCTAssertTrue(try XCTUnwrap(one.text).contains("Корзина у маяка"))
        XCTAssertNil(try notes.note(.init(id: "нет")).text)

        for code in ["phone_snapshot_outdated", "phone_snapshot_locked", "internal"] {
            Stub.shared.reset(#"{"error":{"code":"\#(code)","message":""}}"#)
            XCTAssertThrowsError(try notes.search(.init(query: "корзина"))) {
                XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: code))
            }
        }

        Stub.shared.reset(#"{"error":{"code":"phone_snapshot_not_written","message":""}}"#)
        do {
            _ = try await notes.publish()
            XCTFail("must fail")
        } catch { XCTAssertEqual(error as? NoteReadError, NoteReadError(code: "phone_snapshot_not_written")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "still needed")
        Stub.shared.reset(#"{"ok":{"path":"/x","notes":1,"failed":0,"read":1,"written":true}}"#)
        let published = try await notes.publish()
        XCTAssertEqual(published.notes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(try VoiceNoteSearch.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// The real core: the answers have the old form, and differ only as ADR 001 says.
    func testTheRustCoreAnswersInTheSameForm() async throws {
        guard let path = ProcessInfo.processInfo.environment["WIMM_TEST_SEARCH_DYLIB"] else {
            throw XCTSkip("WIMM_TEST_SEARCH_DYLIB names no library")
        }
        let notes = try XCTUnwrap(PhoneNotes(functions: .init(library: URL(fileURLWithPath: path)), base: root))
        try put("Wimm_2026-10-21_12-00-01.txt", "Корзина у маяка / \"в кавычках\"\nвторая строка")
        try put("Wimm_2026-10-22_12-00-01.txt", "Две корзины: корзина и корзина", ["title": "Берег"])
        try put("Wimm_2026-10-23_12-00-01.txt", String(repeating: "Привет мир! ", count: 1200))
        try put("Wimm_2026-10-24_12-00-01.txt", "Ёлка в корзине")
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: VoiceNoteSearch.directory)
        try await source.publishForVoiceSearch()

        func decoded(_ answer: PhoneNotes.Answer) throws -> NSObject {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(answer.text).utf8)) as? NSObject)
        }
        func answers() throws -> [NSObject] {
            let ids = try identifiers(decoded(notes.recent(.init())))
            return try [
                decoded(notes.search(.init(query: "корзина"))), decoded(notes.search(.init(query: "корзина", limit: 1))),
                decoded(notes.search(.init(query: "нигде"))),
                decoded(notes.search(.init(query: "корзина", since: "2026-10-22", until: "2026-10-24T00:00"))),
                decoded(notes.recent(.init())), decoded(notes.recent(.init(since: "2026-10-22", limit: 2))),
            ] + ids.map { try decoded(notes.note(.init(id: $0))) }
        }
        XCTAssertFalse(notes.isReady)
        let before = try answers()
        let published = try await notes.publish()
        XCTAssertEqual([published.notes, published.failed, published.read], [4, 0, 4])
        XCTAssertTrue(notes.isReady)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: VoiceNoteSearch.directory.appendingPathComponent(LibraryRecallSource.cacheFileName).path))
        let after = try answers()
        XCTAssertEqual(before.count, 10)
        for (index, pair) in zip(before, after).enumerated() { XCTAssertEqual(pair.0, pair.1, "answer \(index)") }

        XCTAssertEqual(try notes.search(.init(query: "елка")).count, 1, "ё is е")
        XCTAssertEqual(try notes.search(.init(query: "берег")).snippets, ["Берег · Две корзины: корзина и корзина"], "a title is searched")
        XCTAssertThrowsError(try notes.search(.init(query: "?"))) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "invalid_request"))
        }
    }

    private func identifiers(_ items: NSObject) throws -> [String] {
        try XCTUnwrap(items as? [[String: Any]]).compactMap { $0["id"] as? String }
    }
}
