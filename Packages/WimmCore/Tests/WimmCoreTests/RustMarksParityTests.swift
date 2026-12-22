import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// The export runs via Rust/scripts/check-recall.sh. Invented text only.
///
/// Exports what `changed_notes`, `marked_notes` and `get_note` answer over one small library with
/// different marks files, damaged ones included, and what `mark_notes` and `set_pass_boundary` make
/// of each of them. The Rust port reads the frozen copy
/// (`Rust/crates/wimm-core/tests/swift_marks.json`).
final class RustMarksParityTests: XCTestCase {
    private struct Fixture {
        let name: String
        var body = ""
        var sidecar: String?
        /// When the file and its sidecar last changed, in milliseconds after `base`.
        var file = 0
        var meta = 0
    }

    private static let base = 1_796_457_600_000 // 2026-12-05T08:00:00Z

    private static func audio(_ id: String, _ transcript: String, _ more: String = "", at meta: Int) -> Fixture {
        Fixture(name: "Wimm_2026-12-01_10-00-00_\(id).m4a",
                sidecar: #"{"fileExtension":"m4a","duration":20,"transcription":{"transcript":"\#(transcript)","provider":"gemini","startedAt":"2026-12-05T08:00:10Z"}\#(more)}"#,
                meta: meta)
    }

    private static let fixtures = [
        audio("A0000001", "Позвонить на маяк", at: 1000),
        audio("A0000002", "Купить синюю краску", at: 2000),
        audio("A0000003", "Лодка стоит у причала.", at: 3000),
        audio("A0000004", "Проверить якорь", #","noteCard":{"schema":"NoteCard@v1","note_file":"a","title":"Якорь","summary":"Проверить якорь до пятницы","processed_at":818150420}"#, at: 4000),
        // Only a date written as text counts as a new analysis, and Swift lists no title or
        // summary from such a card, so it has none.
        audio("A0000005", "Починить фонарь", #","noteCard":{"processed_at":"2026-12-05T08:00:20Z"},"syncUpdatedAt":"2026-12-05T08:00:30Z""#, at: 5123),
        audio("A0000006", "Снять размеры, записать", #","noteCard":{"schema":"NoteCard@v1","note_file":"a","title":"Размеры","summary":"Записать размеры"}"#, at: 5123),
        audio("A0000007", "Без отметки", #","syncUpdatedAt":"2026-12-05T08:00:30Z""#, at: 6500),
        Fixture(name: "Wimm_2026-12-02_10-00-00_B0000001.md", body: "Первая строка\n" + String(repeating: "длинный текст ", count: 30), file: 5123),
        // The file is newer than its sidecar.
        Fixture(name: "Wimm_2026-12-02_10-00-00_B0000002.md", body: "Список дел", sidecar: #"{"fileExtension":"md","noteCard":{"schema":"NoteCard@v1","note_file":"a","title":"Дела","summary":"Список"}}"#, file: 9000, meta: 8000),
        // Its name is on disk with `й` as two characters.
        Fixture(name: "Wimm_2026-12-02_11-00-00_чай.md".decomposedStringWithCanonicalMapping, body: "Заварить чай", file: 20_000),
    ]

    private static func file(_ id: String) -> String { fixtures.first { $0.name.contains(id) }!.name }

    /// Notes in Trash, two of them under another name and two with `й` as two characters. Nothing of
    /// D0000003.
    private static let trash = [
        "Wimm_2026-11-01_10-00-00_D0000001.m4a": "",
        "Wimm_2026-11-01_10-00-00_май.m4a".decomposedStringWithCanonicalMapping: "",
        "Wimm_2026-11-01_10-00-00_D0000004.meta.json":
            #"{"originalPath":"/old/Recordings/Wimm_2026-11-01_10-00-00_край.m4a"}"#.decomposedStringWithCanonicalMapping,
        "Wimm_2026-11-01_10-00-00_D0000002 2.meta.json": #"{"originalPath":"/old/Recordings/Wimm_2026-11-01_10-00-00_D0000002.m4a"}"#,
        "broken.meta.json": "{",
    ]

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: Double(base) / 1000 + seconds) }

    /// Written by the store itself, so the file looks as it does in a library.
    private static func writeMarks(to store: AgentMarkStore, recordings: URL) throws {
        typealias Mark = AgentMarkStore.Mark
        func mark(_ id: String, _ status: Mark.Status, source: String? = nil, comment: String? = nil, at seconds: Double,
                  _ change: (inout Mark) -> Void = { _ in }) -> (String, Mark?) {
            let url = recordings.appendingPathComponent(file(id))
            let now = NoteFingerprint.read(forRecordingURL: url)
            var mark = Mark(status: status, source: source, comment: comment, markedAt: date(seconds), noteId: "ID-\(id)",
                            sidecarSHA256: "00", text: now.text, analysis: now.analysis, wording: now.wording)
            change(&mark)
            return (url.lastPathComponent, mark)
        }
        func gone(_ id: String, source: String? = nil) -> (String, Mark?) {
            ("Wimm_2026-11-01_10-00-00_\(id).m4a",
             Mark(status: .pending, source: source, markedAt: date(-3600), noteId: "GONE-\(id)", text: "t", analysis: "a"))
        }
        try store.update(Dictionary(uniqueKeysWithValues: [
            mark("A0000001", .applied, source: "S1", at: 60),
            mark("A0000002", .applied, source: "S2", comment: "часть 2 · позже", at: 70) { $0.text = "other"; $0.wording = "other" },
            mark("A0000003", .noise, comment: "проба", at: 70) { $0.text = "other" },
            mark("A0000004", .pending, source: "S1", at: 80) { $0.analysis = "other" },
            mark("A0000005", .failed, at: 90) { $0.text = "other"; $0.analysis = "other"; $0.wording = nil },
            mark("A0000006", .applied, source: "S12", at: 100) { $0.text = "other"; $0.analysis = "other" },
            mark("B0000002", .applied, source: "S4", at: 110) { $0.text = "other"; $0.wording = nil },
            mark("чай", .noise, at: 120),
            gone("D0000001", source: "S5"), gone("D0000002"), gone("D0000003", source: "S6"), gone("май"), gone("край"),
        ]))
        try store.setPass(.init(asOf: date(5), cursor: "17.x", comment: "проход 3", setAt: date(200)))
    }

    /// Marks files made from the whole one: how each is read decides whether notes look unmarked.
    private static func variants(of whole: String) throws -> [String: String?] {
        let one = #"{"analysis":"a","markedAt":"2026-12-05T08:01:00Z","noteId":"N","status":"applied","text":"t"}"#
        func file(_ mark: String, pass: String = "") -> String {
            #"{"marks":{"\#(Self.file("A0000001"))":\#(mark)},"schema":"AgentState@v1"\#(pass)}"#
        }
        func edited(_ old: String, _ new: String) -> String { file(one.replacingOccurrences(of: old, with: new)) }
        return [
            "whole": whole,
            "no file": nil as String?,
            "empty file": "",
            "cut short": String(whole.prefix(200)),
            "a list": "[]",
            "no marks": #"{"schema":"AgentState@v1"}"#,
            "no schema": #"{"marks":{}}"#,
            "another schema": #"{"marks":{},"schema":"AgentState@v2"}"#,
            "smallest mark": file(one),
            "nulls": file(one.replacingOccurrences(of: "}", with: #","source":null,"comment":null,"wording":null}"#), pass: #","pass":null"#),
            "unknown fields": file(one.replacingOccurrences(of: "}", with: #","later":[1]}"#), pass: #","later":{}"#),
            "unknown status": edited("applied", "done"),
            "status in capitals": edited("applied", "Applied"),
            "no note id": edited(#""noteId":"N","#, ""),
            "no text": edited(#","text":"t""#, ""),
            "text is a number": edited(#""text":"t""#, #""text":1"#),
            "source is a number": edited(#""text":"t""#, #""text":"t","source":1157"#),
            "date with a zone": edited("08:01:00Z", "09:01:00+01:00"),
            "date with a fraction": edited("08:01:00Z", "08:01:00.500Z"),
            "date with a space": edited("05T08", "05 08"),
            "date in small letters": edited("05T08:01:00Z", "05t08:01:00z"),
            "second 60": edited("08:01:00Z", "08:01:60Z"),
            "sidecar hash is a number": edited(#""text":"t""#, #""text":"t","sidecarSHA256":1"#),
            "cursor is a number": file(one, pass: #","pass":{"asOf":"2026-12-05T08:00:05Z","cursor":17,"setAt":"2026-12-05T09:00:00Z"}"#),
            "date is a number": edited(#""2026-12-05T08:01:00Z""#, "817905600"),
            "pass without a comment": file(one, pass: #","pass":{"asOf":"2026-12-05T08:00:05Z","setAt":"2026-12-05T09:00:00Z"}"#),
            "pass without its date": file(one, pass: #","pass":{"asOf":"2026-12-05T08:00:05Z"}"#),
            "name in one character": file(one).replacingOccurrences(of: Self.file("A0000001"), with: Self.file("чай").precomposedStringWithCanonicalMapping),
        ]
    }

    private static let since = "2026-12-05T08:00:03Z"

    private static var calls: [(String, [String: Any])] {
        let names = fixtures.map(\.name) + [file("чай").precomposedStringWithCanonicalMapping, "Wimm_2026-12-02_11-00-00_чай"]
        let get = names.map { ("get_note", ["id": $0] as [String: Any]) }
        let changed: [[String: Any]] = [
            [:], ["since": since], ["since": "2026-12-05T09:00:04"], ["since": "2027-01-01"], ["since": "вчера"], ["since": " "],
            ["since": "last_pass"], ["since": " Last_Pass "], ["skip_unchanged_marked": true],
            ["skip_unchanged_marked": "yes", "since": since], ["marked_changes": "transcript,edited", "since": since],
            ["marked_changes": " Sync ", "since": "2026-12-05T08:00:15Z"], ["marked_changes": "sync", "since": "2026-12-05T08:00:01Z"],
            ["marked_changes": "analysis"], ["marked_changes": "чушь", "since": since],
            ["marked_changes": "edited", "skip_unchanged_marked": true, "since": since, "order": "newest_first"],
            ["order": "newest_first", "limit": "2"], ["order": "сначала новые", "limit": 2], ["limit": 1000],
            ["cursor": "чушь"], ["cursor": "17."], ["cursor": " "], ["cursor": "\(base + 4000)000.A"], ["cursor": "\(base + 4000)000.-.A"],
            ["cursor": "\(base + 4000)000.\(base + 2000)000.A"], ["cursor": "\(base + 4000)000.\(base + 2000)000.A", "since": since],
            ["cursor": "\(base + 90_000)000.-.A"],
            ["cursor": "\(base + 90_000)000.\(base + 2000)000.A", "since": since], ["cursor": "\(base + 90_000)000.-.A", "order": "newest_first", "limit": 3],
        ]
        let marked: [[String: Any]] = [
            [:], ["status": "applied"], ["status": "Pending"], ["status": "noise"], ["status": "failed"], ["status": "done"],
            ["source": " S1 "], ["source": "S9"], ["source": ""], ["status": "applied", "source": "S1"],
            ["changed_since_mark": true], ["changed_since_mark": "true", "status": "applied"], ["changed_since_mark": false],
            ["limit": 4], ["limit": 4, "offset": 4], ["limit": "4", "offset": "8"], ["offset": 100], ["offset": -1, "limit": 2],
        ]
        return changed.map { ("changed_notes", $0) } + marked.map { ("marked_notes", $0) } + get
    }

    /// Asked of every marks file.
    private static var fewCalls: [(String, [String: Any])] { [
        ("changed_notes", ["limit": 1]), ("changed_notes", ["since": "last_pass", "limit": 1]), ("marked_notes", [:]),
        ("get_note", ["id": file("A0000001")]), ("get_note", ["id": file("чай")]),
    ] }

    /// Asked one after another; the marks file is exported after each.
    private static func writes(_ library: RecallLibrary, everything: Bool) -> [(String, [String: Any])] {
        func mark(_ marks: [String: Any]...) -> (String, [String: Any]) { ("mark_notes", ["marks": marks]) }
        func pass(_ arguments: [String: Any]) -> (String, [String: Any]) { ("set_pass_boundary", arguments) }
        let tea = file("чай"), first = file("A0000001"), lamp = file("A0000005")
        let few = [mark(["id": first, "status": "applied", "source": "S9"]), mark(["id": tea, "status": "pending"]),
                   pass(["as_of": "2026-12-05T08:00:07Z", "comment": "проход 4"])]
        guard everything else { return few }
        let id = NoteRecall.find(library, reference: file("A0000002"))!.id
        return few + [
            mark(["id": id, "status": "applied", "comment": " готово "], ["id": String(id.prefix(9)).lowercased(), "status": "noise"],
                 ["id": file("A0000003").replacingOccurrences(of: ".m4a", with: ".meta.json"), "status": " Failed "],
                 ["id": "/old/" + file("A0000004").dropLast(4), "status": "PENDING", "source": " S1 "], ["id": lamp, "status": "clear"]),
            mark(["id": lamp, "status": "clear"]),
            mark(["id": tea.precomposedStringWithCanonicalMapping, "status": "applied"], ["id": tea, "status": "clear"], ["id": tea, "status": "noise"]),
            mark(["id": file("B0000001"), "status": "applied"], ["id": file("B0000002"), "status": "applied"], ["id": file("A0000007"), "status": "applied"]),
            mark([:], ["id": 7, "status": "applied"], ["id": "nowhere.m4a", "status": "applied"], ["id": first], ["id": first, "status": "Done"], ["id": first, "status": 1]),
            mark(["id": first, "status": "noise", "source": String(repeating: "👩‍👧", count: 70), "comment": String(repeating: "и\u{306}", count: 510)]),
            mark(["id": first, "status": "noise", "source": " \n", "comment": 5]),
            mark(), ("mark_notes", [:]), ("mark_notes", ["marks": "x"]), ("mark_notes", ["marks": [["id": first, "status": "clear"], "x"]]),
            ("mark_notes", ["marks": Array(repeating: ["id": first, "status": "clear"], count: 501)]),
            pass([:]), pass(["as_of": " ", "cursor": " "]), pass(["as_of": "вчера"]), pass(["cursor": "чушь"]),
            pass(["as_of": "2026-12-05T08:00:05.600Z"]), pass(["as_of": "2026-12-05T10:00:05+02:00", "comment": " "]), pass(["as_of": "2026-12-05 09:30"]),
            pass(["as_of": "2026-12-05T08:00:60Z"]), pass(["as_of": "2026-12-05T10:00:07+0200"]),
            pass(["as_of": "2027-07-01"]), pass(["cursor": " \(base + 4600)000.-.A "]), pass(["cursor": "\(base + 4000)000.\(base)000.A", "comment": String(repeating: "я", count: 510)]),
            pass(["as_of": "2026-12-05T08:00:01Z", "cursor": "\(base + 4000)000.A"]),
        ]
    }

    func testExportSwiftMarks() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_MARKS_PARITY_OUTPUT"] else {
            throw XCTSkip("Cross-repository comparison only")
        }
        let old = ["TZ", "WIMM_BASE_DIR"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)")
        defer {
            for (name, value) in old { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
            tzset(); NSTimeZone.resetSystemTimeZone()
            try? FileManager.default.removeItem(at: root)
        }
        setenv("TZ", "Europe/Berlin", 1); setenv("WIMM_BASE_DIR", root.path, 1)
        tzset(); NSTimeZone.resetSystemTimeZone()
        XCTAssertEqual(TimeZone.current.secondsFromGMT(for: Self.date(0)), 3600, "the zone must take effect")
        XCTAssertEqual(FileStore.trashDirectory().deletingLastPathComponent().lastPathComponent, root.lastPathComponent)

        let recordings = FileStore.recordingsDirectory(), state = root.appendingPathComponent("AgentState")
        for dir in [recordings, FileStore.trashDirectory(), state] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var files: [String: Any] = [:]
        for fixture in Self.fixtures {
            let url = recordings.appendingPathComponent(fixture.name)
            try Self.write(fixture.body, to: url, at: Self.base + fixture.file)
            var entry: [String: Any] = ["body": fixture.body, "file_ms": Self.base + fixture.file]
            if let sidecar = fixture.sidecar {
                try Self.write(sidecar, to: FileStore.metadataURL(forRecordingURL: url), at: Self.base + fixture.meta)
                entry["sidecar"] = sidecar
                entry["sidecar_ms"] = Self.base + fixture.meta
            }
            files[fixture.name] = entry
        }
        for (name, text) in Self.trash {
            try Data(text.utf8).write(to: FileStore.trashDirectory().appendingPathComponent(name))
        }

        let library = await LibraryRecallSource().load()
        XCTAssertEqual(library.count, Self.fixtures.count)
        let store = AgentMarkStore(directory: state), marks = state.appendingPathComponent("marks.json")
        let server = MCPRecallServer(now: { Self.date(3600) }, isPrivate: { false }, marks: store,
                                     queue: RetranscriptionQueue(directory: state), library: { library })
        // Later by a part of a second: the marks hold whole ones.
        let writer = MCPRecallServer(now: { Self.date(3600.6) }, isPrivate: { false }, marks: store,
                                     queue: RetranscriptionQueue(directory: state), library: { library })
        try Self.writeMarks(to: store, recordings: recordings)

        var states: [String: Any] = [:]
        for (name, text) in try Self.variants(of: String(contentsOf: marks, encoding: .utf8)) {
            try? FileManager.default.removeItem(at: marks)
            if let text { try Data(text.utf8).write(to: marks) }
            var answers: [[String: Any]] = []
            for (tool, arguments) in name == "whole" ? Self.calls : Self.fewCalls {
                answers.append(try await Self.ask(server, tool, arguments).0)
            }
            if name == "whole" {
                // Each page is asked with the cursor of the one before.
                for first in [["limit": 3], ["limit": 3, "since": Self.since], ["limit": 4, "order": "newest_first", "since": Self.since]] as [[String: Any]] {
                    var arguments: [String: Any]? = first
                    while let now = arguments {
                        let (answer, text) = try await Self.ask(server, "changed_notes", now)
                        answers.append(answer)
                        let next = text.split(separator: "\n").first { $0.hasPrefix("next_cursor: ") }?.dropFirst(13)
                        var more = first
                        more["since"] = nil
                        more["cursor"] = next.map(String.init)
                        arguments = text.contains("\nreturned: 0\n") || next == nil ? nil : more
                    }
                }
            }
            var written: [[String: Any]] = []
            for (tool, arguments) in Self.writes(library, everything: name == "whole") {
                var answer = try await Self.ask(writer, tool, arguments).0
                answer["after"] = try String(contentsOf: marks, encoding: .utf8)
                written.append(answer)
            }
            states[name] = ["marks": text as Any? ?? NSNull(), "calls": answers, "writes": written]
        }
        let data = try JSONSerialization.data(withJSONObject: ["files": files, "trash": Self.trash, "states": states],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    private static func write(_ text: String, to url: URL, at milliseconds: Int) throws {
        try Data(text.utf8).write(to: url)
        let stamp = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        try FileManager.default.setAttributes([.creationDate: stamp, .modificationDate: stamp], ofItemAtPath: url.path)
    }

    private static func ask(_ server: MCPRecallServer, _ tool: String, _ arguments: [String: Any]) async throws -> ([String: Any], String) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments] as [String: Any]]
        let raw = await server.handle(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], tool)
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        let kind = result["isError"] as? Bool == true ? "error" : "text"
        return (["tool": tool, "arguments": arguments, kind: text], text)
    }
}
