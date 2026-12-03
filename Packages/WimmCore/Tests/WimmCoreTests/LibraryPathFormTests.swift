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

    func testListedNoteHasTheURLBuiltFromTheLibraryFolder() async throws {
        let built = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2031-03-04_10-00-00.txt")
        try Data("invented".utf8).write(to: built)

        let listed = await FileRepository().recordings()
        XCTAssertEqual(listed, [built])
        XCTAssertEqual(listed.map(\.path), [built.path])
        XCTAssertEqual(listed.map { StoragePaths.relativePath(for: $0) }, ["Recordings/Wimm_2031-03-04_10-00-00.txt"])
        XCTAssertEqual(listed.first?.stableUUID, built.stableUUID)
    }

    /// On the iPhone the bundle named its files `/var/mobile/…`, outside the
    /// library `/private/var/mobile/…`: the "relative" path sent to iCloud
    /// was the whole device path.
    func testSyncBundleNamesItsFilesInsideTheLibrary() throws {
        let note = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2031-03-04_11-00-00.txt")
        try Data("invented".utf8).write(to: note)
        let bundle = try RecordingBundleBuilder(originDeviceId: "path-form-test").build(for: note, assignSyncID: true)
        XCTAssertEqual(bundle.files.first { $0.descriptor.role == .primary }?.url, note)
        XCTAssertEqual(Set(bundle.files.map(\.descriptor.relativePath)),
                       ["Recordings/Wimm_2031-03-04_11-00-00.txt", "Recordings/Wimm_2031-03-04_11-00-00.meta.json"])
    }

    /// A path that no longer exists kept `/private` while its folder lost it.
    func testFileAlreadyGoneStillBelongsToItsFolder() throws {
        try FileManager.default.createDirectory(at: FileStore.trashDirectory(), withIntermediateDirectories: true)
        let goneFromTrash = FileStore.trashDirectory().appendingPathComponent("Wimm_2031-03-04_12-00-00.txt")
        XCTAssertTrue(CloudRecordingSyncService.isInTrash(goneFromTrash))
        XCTAssertTrue(CloudRecordingSyncService.isInTrash(goneFromTrash.standardizedFileURL))

        let library = StoragePaths.baseDirectory()
        let gone = FileStore.recordingsDirectory().appendingPathComponent("Wimm_2031-03-04_12-00-00_Attach_1.png")
        XCTAssertFalse(CloudRecordingSyncService.isInTrash(gone))
        for spelling in [gone, gone.standardizedFileURL] {
            XCTAssertEqual(AttachmentSplitMigration.relativePath(spelling, library: library),
                           "Recordings/Wimm_2031-03-04_12-00-00_Attach_1.png")
            XCTAssertEqual(AttachmentSplitMigration.localize(spelling, library: library)?.path, gone.path)
        }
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
