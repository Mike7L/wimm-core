import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// Which files `FileRepository` folds into one note. Only derived files join
/// a session; a legacy clipboard file `{base}_paste_{id}_Text.txt` is a note
/// of its own (one note = one media). Invented files in the per-process test
/// library.
final class FileRepositoryGroupingTests: XCTestCase {
    private var made: [URL] = []

    override func tearDownWithError() throws {
        for url in made { try? FileManager.default.removeItem(at: url) }
        made = []
    }

    private func make(_ name: String, _ text: String = "x") throws {
        let directory = FileStore.recordingsDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        made.append(url)
    }

    private func listed(_ base: String) async -> [String] {
        let repository = FileRepository()
        await repository.invalidateCache()
        return await repository.recordings().map(\.lastPathComponent).filter { $0.hasPrefix(base) }
    }

    private func base() -> String {
        "Wimm_2031-03-04_10-00-00_" + String(UUID().uuidString.prefix(8))
    }

    func testPasteBesidePhotoListsBoth() async throws {
        // A photo named like the session itself looks like a derived preview;
        // grouped together, the clipboard text used to hide the photo.
        let b = base()
        let paste = "\(b)_paste_0A1B2C3D-0000-4000-8000-000000000001_Text.txt"
        try make("\(b).heic")
        try make("\(b).meta.json", "{}")
        try make(paste, "Список покупок: хлеб, молоко")
        try make(paste.replacingOccurrences(of: ".txt", with: ".meta.json"), "{}")
        let notes = await listed(b)
        XCTAssertEqual(notes, ["\(b).heic", paste])
    }

    func testPasteBesideRecordingListsBoth() async throws {
        // A sync-installed copy carries a short id after `_Text`.
        let b = base()
        let paste = "\(b)_paste_0A1B2C3D-0000-4000-8000-000000000002_Text_9F8E7D6C.txt"
        try make("\(b).m4a")
        try make("\(b)_micro.m4a")
        try make(paste, "Адрес мастерской на Садовой")
        let notes = await listed(b)
        XCTAssertEqual(notes, ["\(b).m4a", paste])
    }

    func testDerivedFilesStillJoinTheirSession() {
        let directory = FileStore.recordingsDirectory()
        for name in ["S.m4a", "S_micro.m4a", "S_mini.m4a", "S_screen2.heic"] {
            XCTAssertEqual(FileRepository.canonicalSessionID(for: directory.appendingPathComponent(name)), "S", name)
        }
        let paste = directory.appendingPathComponent("S_paste_ABC_Text.txt")
        XCTAssertEqual(FileRepository.canonicalSessionID(for: paste), "S_paste_ABC_Text")
    }
}
