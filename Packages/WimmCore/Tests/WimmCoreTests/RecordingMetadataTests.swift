import XCTest
@testable import WimmDomain

final class RecordingMetadataTests: XCTestCase {
    var tempDir: URL!
    
    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        setenv("WIMM_BASE_DIR", tempDir.path, 1)
    }
    
    override func tearDown() {
        unsetenv("WIMM_BASE_DIR")
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }
    
    /// An old note has only a `.metadata.json`, and reading it writes nothing.
    func testAnOldSidecarIsReadAndLeftAlone() throws {
        let recording = tempDir.appendingPathComponent("recording.m4a")
        let old = tempDir.appendingPathComponent("recording.metadata.json")
        try JSONSerialization.data(withJSONObject: recorderState(of: recording, transcription: "Old text", isComplete: true)).write(to: old)

        let loaded = try RecordingMetadata.load(for: recording)
        XCTAssertEqual(loaded.transcription, "Old text")
        XCTAssertEqual(loaded.duration, 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path), [old.lastPathComponent])
    }

    func testTheTextOfAFileRunIsRead() throws {
        let recording = tempDir.appendingPathComponent("recording.m4a")
        try putSidecar(recorderState(of: recording, transcription: ["localTranscript": "live"], isComplete: false), for: recording)
        XCTAssertEqual(try RecordingMetadata.load(for: recording).transcription, "live")
        try putSidecar(["transcription": ["transcript": "run", "localTranscript": "live"]], for: recording)
        XCTAssertEqual(try RecordingMetadata.load(for: recording).transcription, "run")
    }
}
