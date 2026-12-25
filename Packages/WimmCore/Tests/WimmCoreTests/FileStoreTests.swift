import XCTest
@testable import WimmDomain

final class FileStoreTests: XCTestCase {
    
    func testRelativePathConversion() {
        let base = FileStore.baseDirectory()
        
        // Case 1: File inside base directory
        let fileInBase = base.appendingPathComponent("folder/test.txt")
        let relative = FileStore.relativePath(for: fileInBase)
        XCTAssertEqual(relative, "folder/test.txt", "Should return relative path for file inside base directory")
        
        // Case 2: File outside base directory
        // We use /tmp usually, ensuring it's not the base directory
        let fileOutside = URL(fileURLWithPath: "/tmp/outside.txt")
        let relativeOutside = FileStore.relativePath(for: fileOutside)
        
        // If the base directory happens to be /tmp (unlikely but possible in some CI), this test might be flaky.
        // But standard base is Application Support or Documents.
        if !fileOutside.path.hasPrefix(base.path) {
            XCTAssertEqual(relativeOutside, fileOutside.path, "Should return absolute path for file outside base directory")
        }
    }
    
    func testResolveRelativePath() {
        let base = FileStore.baseDirectory()
        
        // Case 1: Relative path
        let relativePath = "sub/file.json"
        let resolved = FileStore.resolveRelativePath(relativePath)
        let expected = base.appendingPathComponent(relativePath)
        XCTAssertEqual(resolved.path, expected.path, "Should resolve relative path against base directory")
        
        // Case 2: Absolute path
        let absolutePath = "/var/log/system.log"
        let resolvedAbsolute = FileStore.resolveRelativePath(absolutePath)
        XCTAssertEqual(resolvedAbsolute.path, absolutePath, "Should return absolute path as is")
        
        // Case 3: URL string (starts with file://) - FileStore.resolveRelativePath handles ://
        // "if path.hasPrefix("/") || path.contains("://")"
        let urlString = "file:///etc/hosts"
        let resolvedUrl = FileStore.resolveRelativePath(urlString)
        XCTAssertEqual(resolvedUrl.absoluteString, urlString, "Should handle URL strings as absolute paths")
    }

    func testSupportedDocumentExtensionsCoverRecognizedUploads() {
        for ext in ["pdf", "md", "markdown", "png", "jpg", "jpeg"] {
            XCTAssertTrue(
                FileStore.supportedDocumentExtensions.contains(ext),
                "\(ext) uploads should be indexed as supported documents"
            )
        }
    }

    func testRecordingDateFromFileNameParsesTimestampSuffix() {
        let url = URL(fileURLWithPath: "/tmp/Wimm_2026-05-28_20-04-06_1779991446854.m4a")
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: FileStore.recordingDateFromFileName(url) ?? Date.distantPast
        )

        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 5)
        XCTAssertEqual(components.day, 28)
        XCTAssertEqual(components.hour, 20)
        XCTAssertEqual(components.minute, 4)
        XCTAssertEqual(components.second, 6)
    }
    
    #if os(iOS)
    func testBaseDirectoryIOS() {
        // This test runs only on iOS target.
        // We verify that baseDirectory returns a valid URL and preferably inside an App Group or Documents.
        let base = FileStore.baseDirectory()
        XCTAssertTrue(base.path.count > 0)
        
        // Check if it is a directory (it might not exist yet, but the path should accept it)
        // FileStore.baseDirectory() doesn't create it, just returns the URL.
        
        // We can check if it looks like a valid app path.
        // Either contains "Group Containers" or "Documents" or "tmp"
        let path = base.path
        let validPaths = ["Group Containers", "Documents", "tmp", "Wimm"]
        let isValid = validPaths.contains { path.contains($0) }
        
        XCTAssertTrue(isValid, "Base directory on iOS should be in a standard location")
    }
    #endif

    /// One note = one media: an old-form `{base}_Attach_*` file does not read the note's sidecar.
    func testOldFormAttachFileIsNotPartOfTheNote() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-filestore-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent("Wimm_2026-02-10_23-43-41.meta.json"))

        let attach = dir.appendingPathComponent("Wimm_2026-02-10_23-43-41_Attach_screenshot_AAA.heic")
        XCTAssertEqual(FileStore.metadataURL(forRecordingURL: attach).lastPathComponent,
                       "Wimm_2026-02-10_23-43-41_Attach_screenshot_AAA.meta.json")
    }
}
