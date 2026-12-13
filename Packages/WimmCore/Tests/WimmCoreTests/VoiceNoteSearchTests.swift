import Foundation
import XCTest
import WimmDomain
@testable import WimmInfrastructure

final class VoiceNoteSearchTests: XCTestCase {
    func testRefusesBeforeLibraryLoad() {
        XCTAssertThrowsError(try VoiceNoteSearch.search(.init(query: "корзина"), in: URL(fileURLWithPath: "/missing"),
                                                       isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
        XCTAssertThrowsError(try VoiceNoteSearch.recent(.init(days: 7), in: URL(fileURLWithPath: "/missing"),
                                                       isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
        XCTAssertThrowsError(try VoiceNoteSearch.note(.init(id: "abc"), in: URL(fileURLWithPath: "/missing"),
                                                     isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
    }

    func testFirstPublicationReportsFailureAndRetriesEmptyLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        defer {
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent("blocked")
        try Data().write(to: dir)
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: dir)
        do {
            try await source.publishForVoiceSearch()
            XCTFail("Could not write the snapshot")
        } catch { }
        try FileManager.default.removeItem(at: dir)
        try await source.publishForVoiceSearch()
        let hits = try VoiceNoteSearch.search(.init(query: "калитка"), in: dir, isPrivate: { false })
        XCTAssertEqual(hits, [])
    }

    func testMappedSearchRecentAndGetNote() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let old = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        setenv("WIMM_BASE_DIR", root.path, 1)
        defer {
            if let old { setenv("WIMM_BASE_DIR", old, 1) } else { unsetenv("WIMM_BASE_DIR") }
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for i in 1...7 {
            let url = folder.appendingPathComponent("Wimm_2026-10-2\(i)_12-00-0\(i).txt")
            let text: String
            switch i {
            case 3:
                text = "Заметка 3: Я оставил корзину у реки 3."
            case 7:
                text = "Заметка 7: Я оставил корзину у реки 7. " + String(repeating: "Привет мир! ", count: 1200)
            default:
                text = "Заметка \(i): Секрет " + String(repeating: "я", count: 10000) + " Я оставил корзину у реки \(i)."
            }
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: url)) {
                $0["recordingId"] = UUID().uuidString
                if i == 1 {
                    $0["document"] = ["title": "Заголовок про берег"]
                }
                return true
            }
        }
        // Empty note should be skipped by recent_notes.
        let emptyURL = folder.appendingPathComponent("Wimm_2026-10-29_12-00-09.txt")
        try "".write(to: emptyURL, atomically: true, encoding: .utf8)
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: emptyURL)) {
            $0["recordingId"] = UUID().uuidString
            return true
        }

        let dir = VoiceNoteSearch.directory
        let source = LibraryRecallSource(includeFingerprints: true, cacheDirectory: dir)
        try await source.publishForVoiceSearch()

        // Default limit is now 5, max is 8.
        let defaultHits = try VoiceNoteSearch.search(.init(query: "Корзина"), in: dir, isPrivate: { false })
        XCTAssertEqual(defaultHits.count, 5)
        XCTAssertTrue(defaultHits.first?.text.contains("корзину у реки 7") == true)
        XCTAssertFalse(defaultHits.contains { $0.text.contains("Секрет") })

        let eightRequested = try VoiceNoteSearch.search(.init(query: "Корзина", limit: 20), in: dir, isPrivate: { false })
        XCTAssertEqual(eightRequested.count, 7)

        // recent_notes skips empty notes and orders newest-first.
        let recentAll = try VoiceNoteSearch.recent(.init(limit: 10), in: dir, isPrivate: { false })
        XCTAssertEqual(recentAll.count, 7)
        for (offset, expectedNum) in (1...7).reversed().enumerated() {
            XCTAssertTrue(recentAll[offset].text.contains("Заметка \(expectedNum):"))
            if offset > 0 {
                XCTAssertLessThan(recentAll[offset].date, recentAll[offset - 1].date)
            }
        }
        let idsNewestFirst = recentAll.map(\.id)
        let recentFour = try VoiceNoteSearch.recent(.init(limit: 4), in: dir, isPrivate: { false })
        XCTAssertEqual(recentFour.map(\.id), Array(idsNewestFirst.prefix(4)))

        // Title-only match works via foldedTitle.
        let titleHits = try VoiceNoteSearch.search(.init(query: "берег"), in: dir, isPrivate: { false })
        XCTAssertEqual(titleHits.count, 1)
        XCTAssertEqual(titleHits.first?.id, idsNewestFirst.last)

        let referenceNow = recentAll[0].date.addingTimeInterval(3600)
        let lastTwoDays = try VoiceNoteSearch.recent(.init(days: 2, limit: 10), in: dir, isPrivate: { false }, now: { referenceNow })
        XCTAssertEqual(lastTwoDays.map(\.id), Array(idsNewestFirst.prefix(2)))

        // get_note supports exact and unique-prefix match, and truncates notes > 12 KB cleanly.
        let longDetail = try XCTUnwrap(try VoiceNoteSearch.note(.init(id: idsNewestFirst[0].lowercased()), in: dir, isPrivate: { false }))
        XCTAssertEqual(longDetail.id, idsNewestFirst[0])
        XCTAssertTrue(longDetail.truncated)
        XCTAssertLessThanOrEqual(longDetail.text.utf8.count, 12_000)

        let target3ID = idsNewestFirst[4]
        let prefix = String(target3ID.prefix(8))
        let prefixDetail = try XCTUnwrap(try VoiceNoteSearch.note(.init(id: prefix), in: dir, isPrivate: { false }))
        XCTAssertEqual(prefixDetail.id, target3ID)
        XCTAssertFalse(prefixDetail.truncated)
        XCTAssertTrue(prefixDetail.text.contains("реки 3"))

        // Empty-prefix/missing ID returns nil; ambiguous single-hex-char prefix when >=2 share it returns nil.
        let shared = idsNewestFirst.enumerated().compactMap { idx, a in
            idsNewestFirst.dropFirst(idx + 1).first(where: { $0.first == a.first }).map { _ in String(a.prefix(1)) }
        }.first
        if let shared {
            XCTAssertNil(try VoiceNoteSearch.note(.init(id: shared), in: dir, isPrivate: { false }))
        }
        XCTAssertNil(try VoiceNoteSearch.note(.init(id: "missing-id"), in: dir, isPrivate: { false }))

        // Deleted note is ignored via fingerprint stamp check.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Wimm_2026-10-27_12-00-07.txt"))
        let afterDelete = try VoiceNoteSearch.search(.init(query: "Корзина", limit: 1), in: dir, isPrivate: { false })
        XCTAssertEqual(afterDelete.count, 1)
        XCTAssertTrue(afterDelete.first?.text.contains("реки 6") == true)

        let untilResult = try VoiceNoteSearch.search(.init(query: "Корзина", until: "2026-10-20"), in: dir, isPrivate: { false })
        XCTAssertTrue(untilResult.isEmpty)
        XCTAssertThrowsError(try VoiceNoteSearch.search(.init(query: "?!"), in: dir, isPrivate: { false }))

        let file = dir.appendingPathComponent(LibraryRecallSource.cacheFileName)
        try Data(contentsOf: file).dropLast().write(to: file)
        XCTAssertThrowsError(try VoiceNoteSearch.search(.init(query: "реки"), in: dir, isPrivate: { false }))
    }
}
