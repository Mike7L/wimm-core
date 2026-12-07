import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// `FileRepository` lists the folder by name and makes a `URL` only for each
/// note it returns. Its result must be what the `URL` listing gave: the same
/// notes, in the same order, as equal URLs. Invented files in a temporary folder.
final class FileRepositoryNameListingTests: XCTestCase {
    private var created: URL!

    override func setUpWithError() throws {
        // Spelled `/var/…` on purpose: the listing names the real path.
        created = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileRepositoryNames_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: created)
    }

    private func make(_ name: String, hidden: Bool = false) throws {
        var url = created.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        if hidden {
            var values = URLResourceValues()
            values.isHidden = true
            try url.setResourceValues(values)
        }
    }

    /// The listing as it was made before: `URL`s from `contentsOfDirectory(at:)`,
    /// filtered and grouped by the `URL` rules.
    private func urlListing() throws -> [URL] {
        let all = try FileManager.default.contentsOfDirectory(at: created, includingPropertiesForKeys: [],
                                                              options: [.skipsHiddenFiles])
        return FileRepository.sessionGroups(all.filter(FileRepository.isListed))
            .compactMap { FileRepository.anchor(in: $0.files, base: $0.base) }
    }

    func testNameListingReturnsWhatTheURLListingReturned() async throws {
        let base = "Wimm_2031-03-04_10-00-00"
        for name in [
            "\(base).m4a", "\(base)_mini.m4a", "\(base)_micro.m4a", "\(base).meta.json", "\(base).heic",
            "\(base)_screen1.heic", "\(base)_screen2.heic",
            "Wimm_2031-03-04_11-00-00.pdf", "Wimm_2031-03-04_11-00-00.heic",
            "Wimm_2031-03-04_12-00-00.png",
            "Wimm_2031-03-04_13-00-00_paste_0A1B2C3D-0000-4000-8000-000000000001_Text.txt",
            "Wimm_2031-03-04_13-00-00.png",
            "Придуманная заметка.txt", "Report;draft 2.DOCX", "notes.Md", "a_screenshot_x.jpeg",
            "no-extension", "trailing.", "archive.tar.gz", "Wimm_2031-03-04_14-00-00.M4A",
        ] { try make(name) }
        try make(".hidden-note.txt")
        try make("flagged-hidden.txt", hidden: true)
        try FileManager.default.createDirectory(at: created.appendingPathComponent("folder.pdf"),
                                                withIntermediateDirectories: false)

        let expected = try urlListing()
        XCTAssertFalse(expected.isEmpty)
        XCTAssertFalse(expected.contains { $0.lastPathComponent == "flagged-hidden.txt" })

        let repository = FileRepository(directory: created)
        let listed = await repository.recordings()
        XCTAssertEqual(listed, expected)
        XCTAssertEqual(listed.map(\.absoluteString), expected.map(\.absoluteString))
        XCTAssertEqual(listed.map(\.hasDirectoryPath), expected.map(\.hasDirectoryPath))

        let paths = await repository.recordingPaths()
        XCTAssertEqual(paths, expected.map(\.path))
        let newest = await repository.recordingPaths(order: .descending, limit: 2)
        XCTAssertEqual(newest, Array(expected.map(\.path).reversed().prefix(2)))
        let descending = await repository.recordings(order: .descending, limit: 3)
        XCTAssertEqual(descending, Array(expected.reversed().prefix(3)))
    }

    /// Agreement is promised for names with an extension (every listed file has one).
    func testNamePartsSplitAsTheURLDoes() {
        for name in [
            "Wimm_2031-03-04_10-00-00.m4a", "Wimm_2031-03-04_10-00-00_mini.M4A", "x.meta.json", "archive.tar.gz",
            "Придуманная заметка.txt", "Report;draft 2.DOCX", "no-extension", "a.b.c.heic",
        ] {
            let url = URL(fileURLWithPath: "/tmp/library").appendingPathComponent(name)
            XCTAssertEqual(FileRepository.NameParts(name: name), FileRepository.NameParts(url), name)
        }
    }
}
