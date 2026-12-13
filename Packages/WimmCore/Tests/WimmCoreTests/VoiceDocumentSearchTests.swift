import Foundation
import XCTest
import WimmDomain
@testable import WimmInfrastructure
@testable import WimmSecretary

final class VoiceDocumentSearchTests: XCTestCase {
    private func makeCache(markdown: String, in root: URL) throws -> PersonalDocumentSnapshotCache {
        let data = Data(markdown.utf8)
        let info = PersonalDocumentSnapshotInfo(
            sha256: PersonalDocumentSnapshotInfo.digest(data),
            byteCount: data.count,
            fileName: "doc.md",
            publishedAt: Date(timeIntervalSince1970: 1_765_000_000),
            originDeviceId: "test-mac"
        )
        let cache = PersonalDocumentSnapshotCache(directory: root)
        try cache.store(info, text: data)
        return cache
    }

    func testMissingDocumentAndPrivateMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let missingCache = PersonalDocumentSnapshotCache(directory: root)
        let missing = try VoiceDocumentSearch.outline(.init(), cache: missingCache, isPrivate: { false })
        XCTAssertFalse(missing.available)
        XCTAssertEqual(missing.count, 0)
        XCTAssertTrue(missing.text.contains("не синхронизирован"))

        let doc = "# Тест\n\n## Друзья\n\nИван и Мария.\n\n## Дела\n\nПозвонить Борису **[D12]**.\n"
        let cache = try makeCache(markdown: doc, in: root)

        // Populate cache first, then flip private mode on and verify refusal.
        let ok = try VoiceDocumentSearch.find(.init(queries: ["Иван"]), cache: cache, isPrivate: { false })
        XCTAssertTrue(ok.available)
        XCTAssertEqual(ok.count, 2)

        XCTAssertThrowsError(try VoiceDocumentSearch.outline(.init(), cache: cache, isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
        XCTAssertThrowsError(try VoiceDocumentSearch.section(.init(sections: ["Друзья"]), cache: cache, isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
        XCTAssertThrowsError(try VoiceDocumentSearch.find(.init(queries: ["Иван"]), cache: cache, isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
        XCTAssertThrowsError(try VoiceDocumentSearch.openItems(.init(), cache: cache, isPrivate: { true })) {
            XCTAssertTrue(PrivateMode.isRefusal($0))
        }
    }

    func testOutlineSectionFindOpenItemsAndSizeCeiling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var parts = ["# Личный документ\n\n## Друзья и близкие\n\n### Университет\n\nАртём — переехал в Лиссабон.\n\nКсения — архитектор.\n"]
        parts.append("### Работа\n\nДенис — коллега по проекту.\n\n## Задачи\n\nКупить билеты на поезд **[D12]**.\n\nПочинить велосипед **[D12]**.\n")
        // Expand document to ~1 MB to verify the 24 KB encoded JSON limit.
        let filler = String(repeating: "Длинный синтетический абзац про поездки и книги. ", count: 220)
        parts.append("## Архив\n")
        for i in 1...55 {
            parts.append("### Запись \(i)\n\nКлючевое слово архивное_\(i). \(filler)\n")
        }
        let cache = try makeCache(markdown: parts.joined(separator: "\n"), in: root)

        let outline = try VoiceDocumentSearch.outline(.init(maxDepth: 2), cache: cache, isPrivate: { false })
        XCTAssertTrue(outline.available)
        XCTAssertLessThan(outline.text.utf8.count, 24_000)
        XCTAssertTrue(outline.text.contains("Друзья и близкие"))
        XCTAssertFalse(outline.text.contains("Университет"))

        let section = try VoiceDocumentSearch.section(.init(sections: ["Друзья и близкие", "Архив"], limitBytes: 18_000), cache: cache, isPrivate: { false })
        XCTAssertTrue(section.available)
        XCTAssertLessThan(section.text.utf8.count, 24_000)
        XCTAssertTrue(section.text.contains("Артём"))
        XCTAssertTrue(section.text.contains("Ксения"))

        let find = try VoiceDocumentSearch.find(.init(queries: ["Артём", "архивное_1;архивное_2;архивное_3"], limitBytes: 18_000), cache: cache, isPrivate: { false })
        XCTAssertTrue(find.available)
        XCTAssertLessThan(find.text.utf8.count, 24_000)
        XCTAssertTrue(find.text.contains("Артём"))

        let openItems = try VoiceDocumentSearch.openItems(.init(), cache: cache, isPrivate: { false })
        XCTAssertTrue(openItems.available)
        XCTAssertEqual(openItems.count, 2)
        XCTAssertLessThan(openItems.text.utf8.count, 24_000)
        XCTAssertTrue(openItems.text.contains("Купить билеты"))
        XCTAssertTrue(openItems.text.contains("Починить велосипед"))
    }
}
