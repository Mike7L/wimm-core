import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmStudio

/// The sweep after launch lists names and looks only at the last days' files, and still
/// finds exactly the image notes the library's own listing would give it.
final class StudioImageTextSweepTests: XCTestCase {
    private let now = Date()

    private func makeFolder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("image-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A file named the way capture names it, made `age` seconds ago.
    @discardableResult
    private func add(_ ext: String, age: TimeInterval, in directory: URL, sidecar: [String: Any]? = nil,
                     identity: RecordingIdentity? = nil) throws -> URL {
        let identity = identity ?? RecordingIdentity(createdAt: now.addingTimeInterval(-age))
        let file = directory.appendingPathComponent(identity.fileName(extension: ext))
        try Data([0]).write(to: file)
        if let sidecar {
            try JSONSerialization.data(withJSONObject: sidecar).write(to: FileStore.metadataURL(forRecordingURL: file))
        }
        return file
    }

    private var window: TimeInterval { Double(StudioImageTextCatchUp.sweepDays) * 86_400 }

    func testFindsUnreadRecentImageNotesNewestFirst() throws {
        let directory = try makeFolder()
        let older = try add("heic", age: 3 * 86_400, in: directory)
        let newer = try add("png", age: 3600, in: directory, sidecar: ["title": "Screenshot"])
        try add("heic", age: 7200, in: directory, sidecar: ["ocr": ["text": "Меню"]])
        try add("m4a", age: 5400, in: directory)
        try add("txt", age: 4000, in: directory)
        try Data([0]).write(to: directory.appendingPathComponent("photo.png"))

        let found = StudioImageTextCatchUp.unreadRecentImages(in: [directory], now: now)
        XCTAssertEqual(found.map(\.lastPathComponent), [newer, older].map(\.lastPathComponent))
    }

    /// A recording's screenshot shares its base name and is not a note of its own.
    func testRecordingScreenshotIsNotANote() throws {
        let directory = try makeFolder()
        let identity = RecordingIdentity(createdAt: now.addingTimeInterval(-3600))
        try add("m4a", age: 0, in: directory, identity: identity)
        try add("heic", age: 0, in: directory, identity: identity)
        XCTAssertEqual(StudioImageTextCatchUp.unreadRecentImages(in: [directory], now: now), [])
    }

    func testWindowEdgeIsDecidedByTheDateInTheName() throws {
        let directory = try makeFolder()
        // Hours, not minutes, from the edge: a clock change inside the window moves it by one.
        let inside = try add("heic", age: window - 6 * 3600, in: directory)
        try add("heic", age: window + 6 * 3600, in: directory)
        try add("heic", age: window + 40 * 86_400, in: directory)
        let found = StudioImageTextCatchUp.unreadRecentImages(in: [directory], now: now)
        XCTAssertEqual(found.map(\.lastPathComponent), [inside.lastPathComponent])
    }

    func testSameNameInTheLegacyFolderCountsOnce() throws {
        let library = try makeFolder(), legacy = try makeFolder()
        let identity = RecordingIdentity(createdAt: now.addingTimeInterval(-3600))
        let kept = try add("heic", age: 0, in: library, identity: identity)
        try add("heic", age: 0, in: legacy, identity: identity)
        let onlyLegacy = try add("jpg", age: 7200, in: legacy)
        let found = StudioImageTextCatchUp.unreadRecentImages(in: [library, legacy], now: now)
        XCTAssertEqual(found.map(\.path), [kept, onlyLegacy].map(\.path))
    }

    func testMatchesTheLibraryListing() async throws {
        let directory = try makeFolder()
        let files: [(String, TimeInterval)] = [
            ("heic", 600), ("png", 86_400), ("jpg", window - 6 * 3600), ("heic", window + 6 * 3600),
            ("m4a", 900), ("pdf", 1200), ("txt", 1500),
        ]
        for (ext, age) in files { try add(ext, age: age, in: directory) }
        let recording = RecordingIdentity(createdAt: now.addingTimeInterval(-1800))
        try add("m4a", age: 0, in: directory, identity: recording)
        try add("heic", age: 0, in: directory, identity: recording)

        let cutoff = now.addingTimeInterval(-window)
        let listed = await FileRepository(directory: directory).recordings(order: .descending).filter { file in
            guard let date = FileStore.recordingDateFromFileName(file), date >= cutoff else { return false }
            return StudioImageTextCatchUp.needsText(file)
        }
        let found = StudioImageTextCatchUp.unreadRecentImages(in: [directory], now: now)
        XCTAssertEqual(found.map(\.lastPathComponent), listed.map(\.lastPathComponent))
        XCTAssertEqual(found.count, 3)
    }

    /// The sweep waits for live text by a flag with a deadline: a preload that never ends
    /// cannot hold it back past the deadline.
    @MainActor
    func testWaitEndsAtTheDeadlineWhileStillBusy() async {
        let started = ContinuousClock.now
        await StudioImageTextCatchUp.wait(while: { true }, until: started + .milliseconds(300),
                                          poll: .milliseconds(20))
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(300))
        XCTAssertLessThan(waited, .seconds(5))
    }

    @MainActor
    func testWaitEndsWhenNoLongerBusy() async {
        var checks = 0
        let started = ContinuousClock.now
        await StudioImageTextCatchUp.wait(while: { checks += 1; return checks < 3 },
                                          until: started + .seconds(60), poll: .milliseconds(10))
        XCTAssertEqual(checks, 3)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    @MainActor
    func testWaitDoesNotWaitWhenNothingIsBusy() async {
        var checks = 0
        await StudioImageTextCatchUp.wait(while: { checks += 1; return false },
                                          until: ContinuousClock.now + .seconds(60))
        XCTAssertEqual(checks, 1)
    }
}
