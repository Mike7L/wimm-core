import XCTest
import class Foundation.Bundle

final class CLIMetadataToolsTests: XCTestCase {
    var wimmURL: URL!
    var tempDir: URL!
    var recordingsDir: URL!

    override func setUp() {
        super.setUp()

        let bundleURL = Bundle(for: CLIMetadataToolsTests.self).bundleURL
        var candidate = bundleURL.deletingLastPathComponent().appendingPathComponent("WimmCLI")
        if !FileManager.default.fileExists(atPath: candidate.path) {
            candidate = bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("WimmCLI")
        }
        wimmURL = candidate

        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("WimmCLIMetaTools_" + UUID().uuidString)
        recordingsDir = tempDir.appendingPathComponent("Recordings")
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func runWimm(_ args: [String]) throws -> (String, String, Int32) {
        guard FileManager.default.fileExists(atPath: wimmURL.path) else {
            throw XCTSkip("WimmCLI executable not found at \(wimmURL.path)")
        }

        let task = Process()
        task.executableURL = wimmURL
        task.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["WIMM_BASE_DIR"] = tempDir.path
        env["WIMM_DISABLE_KEYCHAIN"] = "1"
        task.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        task.standardOutput = stdout
        task.standardError = stderr

        try task.run()
        task.waitUntilExit()

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        return (
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? "",
            task.terminationStatus
        )
    }

    func testCleanDerivedMiniKeepsOrphansAndListsThem() throws {
        let withOriginal = recordingsDir.appendingPathComponent("rec_a_mini.m4a")
        try Data(repeating: 1, count: 100).write(to: recordingsDir.appendingPathComponent("rec_a.m4a"))
        try Data(repeating: 2, count: 10).write(to: withOriginal)
        // An orphan: only a sidecar, a .txt and a _micro survive next to it.
        let orphan = recordingsDir.appendingPathComponent("rec_b_mini.m4a")
        try Data(repeating: 3, count: 10).write(to: orphan)
        try "{}".write(to: recordingsDir.appendingPathComponent("rec_b.meta.json"), atomically: true, encoding: .utf8)
        try "text".write(to: recordingsDir.appendingPathComponent("rec_b.txt"), atomically: true, encoding: .utf8)
        try Data(repeating: 4, count: 10).write(to: recordingsDir.appendingPathComponent("rec_b_micro.m4a"))
        for index in 0..<25 {
            try Data(repeating: 5, count: 10).write(to: recordingsDir.appendingPathComponent("lone_\(index)_mini.m4a"))
        }

        let (dryRun, _, dryStatus) = try runWimm(["clean", "derived", "--mini"])
        XCTAssertEqual(dryStatus, 0)
        XCTAssertTrue(dryRun.contains("Orphan, kept"), dryRun)
        XCTAssertTrue(dryRun.contains("and 6 more (use --list to see all)"), dryRun)

        let (listed, _, _) = try runWimm(["clean", "derived", "--mini", "--list"])
        XCTAssertTrue(listed.contains("rec_b_mini.m4a"), listed)
        XCTAssertTrue(listed.contains("lone_24_mini.m4a"), listed)
        XCTAssertFalse(listed.contains("more (use --list"), listed)

        let (out, _, status) = try runWimm(["clean", "derived", "--mini", "--force"])
        XCTAssertEqual(status, 0)
        XCTAssertTrue(out.contains("Deleted 1 derived audio file(s); kept 26 orphan(s)."), out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: withOriginal.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordingsDir.appendingPathComponent("lone_0_mini.m4a").path))
    }

}
