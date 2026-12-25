import Foundation
import XCTest
@testable import WimmDomain
@testable import WimmInfrastructure

/// 2026-12-02, first iOS test run on a real iPhone: the library was spelled
/// `/var/mobile/…` (`resolvingSymlinksInPath()` drops `/private`), a listing
/// of it gave `/private/var/mobile/…`, so one note had two unequal URLs and
/// its listed URL had no library-relative path. The Mac's temporary folder
/// (`/var/folders/…`) has the same two spellings, so these run there too.
final class LibraryPathFormTests: XCTestCase {
    private var savedBaseDir: String?
    private var base: URL!

    override func setUpWithError() throws {
        savedBaseDir = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wimm-path-form-\(UUID().uuidString)")
        setenv("WIMM_BASE_DIR", base.path, 1)
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let savedBaseDir { setenv("WIMM_BASE_DIR", savedBaseDir, 1) } else { unsetenv("WIMM_BASE_DIR") }
        try? FileManager.default.removeItem(at: base)
    }

    func testListedNoteHasTheURLBuiltFromTheLibraryFolder() throws {
        let built = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2031-03-04_10-00-00.txt")
        try Data("invented".utf8).write(to: built)

        let listed = try FileManager.default.contentsOfDirectory(at: FileStore.recordingsDirectory(), includingPropertiesForKeys: nil)
        XCTAssertEqual(listed, [built])
        XCTAssertEqual(listed.map(\.path), [built.path])
        XCTAssertEqual(listed.map { StoragePaths.relativePath(for: $0) }, ["Recordings/Wimm_2031-03-04_10-00-00.txt"])
        XCTAssertEqual(listed.first?.stableUUID, built.stableUUID)
    }

    func testLibraryFolderIsSpelledAsItsOwnListingSpellsIt() throws {
        for directory in [StoragePaths.baseDirectory(), StoragePaths.isolatedTestBaseDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let probe = directory.appendingPathComponent("path-form-probe-\(UUID().uuidString)")
            try Data().write(to: probe)
            defer { try? FileManager.default.removeItem(at: probe) }
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertTrue(children.contains(probe), "\(directory.path) lists \(children.first?.path ?? "nothing")")
        }
    }

    func testFolderThatDoesNotExistYetKeepsItsMissingPart() throws {
        let missing = base.appendingPathComponent("not-made/yet", isDirectory: true)
        let form = StoragePaths.listingForm(of: missing)
        XCTAssertEqual(form.path, StoragePaths.listingForm(of: base).path + "/not-made/yet")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        XCTAssertEqual(StoragePaths.listingForm(of: missing).path, form.path)
    }
}
