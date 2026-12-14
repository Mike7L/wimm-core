import Foundation
import XCTest
import WimmDomain
import WimmInfrastructure

/// Run via wimm_rust/scripts/check-recall.sh. Only synthetic files are exported.
final class RustRecallParityTests: XCTestCase {
    struct Query: Codable {
        let name: String
        let query: String
        var since: Int?
        var until: Int?
    }

    func testExportSwiftReference() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_PARITY_OUTPUT"] else {
            throw XCTSkip("Cross-repository comparison only")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        let dir = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        defer {
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(TimeZone.current.secondsFromGMT(), 0)
        let midnight = 1797206400 // 2026-12-14 UTC
        let fixtures: [(String, String, [String: Any])] = [
            ("Wimm_2026-12-13_23-59-59_AAAAAAAA.md", "Ёлка маяк маяк маршрут подписку", [:]),
            ("Wimm_2026-12-14_00-00-00_BBBBBBBB.aac", "", [
                "transcription": ["transcript": "Маршрут елка подлодка", "speechStatus": "speech"],
                "noteCard": ["schema": "NoteCard@v1", "note_file": "Wimm_2026-12-14_00-00-00_BBBBBBBB.aac",
                             "summary": "маяк", "title": "План"]
            ]),
            ("recording_2026-05-21T18-34-24Z.m4a", "", [
                "transcription": ["transcript": "План маршрут", "speechStatus": "speech"]
            ]),
            ("Wimm_2026-12-14_01-00-00_CCCCCCCC.txt", String(repeating: "река ", count: 15) + "берег", [:]),
            ("Wimm_2026-12-14_01-00-00_DDDDDDDD.txt", String(repeating: "река ", count: 10) + "берег", [:]),
            ("Wimm_2026-12-14_02-00-00_EEEEEEEE.txt", String(repeating: "река ", count: 10) + "лес", [:])
        ]
        var files: [String: Any] = [:]
        for (name, body, metadata) in fixtures {
            let url = dir.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            try FileStore.mutateSidecar(at: sidecar) {
                $0.merge(metadata) { _, new in new }
                $0["fileExtension"] = url.pathExtension
                return true
            }
            let stamp = name.hasPrefix("recording_") ? 1779388464 : midnight
            files[name] = ["mtime": stamp, "body": body, "metadata": try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar))]
            let timestamp = Date(timeIntervalSince1970: Double(stamp))
            for path in [url, sidecar] {
                try FileManager.default.setAttributes([.creationDate: timestamp, .modificationDate: timestamp],
                                                      ofItemAtPath: path.path)
            }
        }
        let library = await LibraryRecallSource().load()
        XCTAssertEqual(library.count, fixtures.count)
        var notes: [String: Any] = [:]
        for i in 0..<library.count {
            let n = library[i]
            notes[URL(fileURLWithPath: n.filePath).lastPathComponent] = [
                "id": n.id, "date": Int(n.date.timeIntervalSince1970), "kind": n.kind, "text": n.text
            ]
        }
        let legacy = try XCTUnwrap((0..<library.count).map { library[$0] }.first { $0.filePath.hasSuffix(fixtures[2].0) })
        let cases: [Query] = [
            .init(name: "summary", query: "маяк"), .init(name: "title", query: "план"),
            .init(name: "body-cap", query: "река"), .init(name: "tie", query: "берег"),
            .init(name: "substring", query: "лодка"), .init(name: "ending", query: "подписка"),
            .init(name: "all", query: "маршрут маяк"), .init(name: "empty", query: "  "),
            .init(name: "since", query: "маршрут", since: midnight),
            .init(name: "until", query: "маршрут", until: midnight),
            .init(name: "id", query: String(legacy.id.prefix(8))),
            .init(name: "yo", query: "ёлка"), .init(name: "ye", query: "елка")
        ]
        func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(seconds)) }
        let results = try cases.map { q -> [String: Any] in
            let hits = NoteRecall.search(library, query: q.query, since: q.since.map(date), until: q.until.map(date))
            return ["case": try JSONSerialization.jsonObject(with: JSONEncoder().encode(q)), "ids": hits.map(\.note.id)]
        }
        let data = try JSONSerialization.data(withJSONObject: ["files": files, "notes": notes, "search": results],
                                               options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}
