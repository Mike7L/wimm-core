import Foundation
import XCTest
import WimmDomain
import WimmInfrastructure

/// Run via Rust/scripts/check-recall.sh. Only synthetic files are exported.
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
        let unreadable = "Wimm_2026-12-12_08-00-00_F0000008.txt"
        let companion = "Wimm_2026-12-12_10-00-00_F000000A.heic"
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
            ("Wimm_2026-12-14_02-00-00_EEEEEEEE.txt", String(repeating: "река ", count: 10) + "лес", [:]),
            ("Wimm_2026-12-12_01-00-00_F0000001.m4a", "", ["isCanceled": true, "transcription": "отменено"]),
            ("Wimm_2026-12-12_02-00-00_F0000002.m4a", "", ["isCanceled": false, "transcription": "возвращено"]),
            ("Wimm_2026-12-12_03-00-00_F0000003.m4a", "", [
                "transcription": ["speechStatus": "no_speech", "audioDurationSec": 4]
            ]),
            ("Wimm_2026-12-12_04-00-00_F0000004.m4a", "", [
                "isStreamingSkipped": true, "streamingSkipReason": "silence", "streamingSkipDurationSec": 6
            ]),
            ("Wimm_2026-12-12_05-00-00_F0000005.m4a", "", [:]),
            ("Wimm_2026-12-12_06-00-00_F0000006.m4a", "", [
                "duration": "12.5", "transcription": ["transcript": "без статуса", "audioDurationSec": 7]
            ]),
            ("Wimm_2026-12-12_07-00-00_F0000007.txt", "", [
                "noteCard": ["schema": "NoteCard@v1", "note_file": "Wimm_2026-12-12_07-00-00_F0000007.txt",
                             "summary": "Коротко", "title": "Заголовок", "refined_text": "правленый текст"]
            ]),
            (unreadable, "", ["document": ["text": "сохранённая копия"]]),
            ("Wimm_2026-12-12_09-00-00_F0000009.tif", "", [:]),
            ("Wimm_2026-12-12_10-00-00_F000000A.pdf", "", ["document": ["text": "договор", "title": "Скан"]]),
            (companion, "", [:]),
            ("Wimm_2026-12-12_12-00-00_F000000E.heic", "", ["ocr": ["text": "с фото"]]),
            ("Wimm_2026-12-12_11-00-00_F000000B.txt", "та же секунда", [:]),
            ("Wimm_2026-12-12_11-00-00_F000000C.txt", "и ещё одна", [:]),
            ("Wimm_2026-12-12_11-00-00_F000000D.txt", "и третья", [:])
        ]
        // Canceled, of a type that is never listed, and the picture of a scan.
        let absent: Set = ["Wimm_2026-12-12_01-00-00_F0000001.m4a", "Wimm_2026-12-12_09-00-00_F0000009.tif", companion]
        var files: [String: Any] = [:]
        for (name, body, metadata) in fixtures {
            let url = dir.appendingPathComponent(name)
            let bytes = name == unreadable ? Data([0x63, 0x61, 0x66, 0xE9]) : Data(body.utf8)
            try bytes.write(to: url)
            let stamp = name.hasPrefix("recording_") ? 1779388464 : midnight
            let timestamp = Date(timeIntervalSince1970: Double(stamp))
            var file: [String: Any] = ["mtime": stamp, "body": name == unreadable ? bytes.map(Int.init) as Any : body]
            defer { files[name] = file }
            func freeze(_ path: URL) throws {
                try FileManager.default.setAttributes([.creationDate: timestamp, .modificationDate: timestamp],
                                                      ofItemAtPath: path.path)
            }
            try freeze(url)
            // It shares the scan's sidecar and has none of its own.
            if name == companion { continue }
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            try FileStore.mutateSidecar(at: sidecar) {
                $0.merge(metadata) { _, new in new }
                $0["fileExtension"] = url.pathExtension
                return true
            }
            file["metadata"] = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar))
            try freeze(sidecar)
        }
        let library = await LibraryRecallSource().load()
        var notes: [String: Any] = [:]
        for i in 0..<library.count {
            let n = library[i]
            var note: [String: Any] = [
                "id": n.id, "date": Int(n.date.timeIntervalSince1970), "kind": n.kind, "text": n.text
            ]
            note["title"] = n.title
            note["summary"] = n.summary
            note["duration"] = n.duration
            note["speech"] = n.speech
            notes[URL(fileURLWithPath: n.filePath).lastPathComponent] = note
        }
        XCTAssertEqual(Set(notes.keys), Set(fixtures.map(\.0)).subtracting(absent))
        let order = NoteRecall.recentPage(library, limit: library.count).notes.map(\.id)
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
        let data = try JSONSerialization.data(withJSONObject: ["files": files, "notes": notes, "order": order, "search": results],
                                               options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}
