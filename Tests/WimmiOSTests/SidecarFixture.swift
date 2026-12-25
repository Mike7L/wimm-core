import WimmDomain
import XCTest
@testable import WimmiOSApp

extension XCTestCase {
    /// An empty library for this test, which `StoragePaths` names, and the linked core on it. The app's own core is
    /// bound to the folder of its first use.
    func openTestLibrary() throws -> RustCore {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let before = RustCore.current
        setenv("WIMM_BASE_DIR", base.path, 1)
        addTeardownBlock {
            RustCore.current = before
            unsetenv("WIMM_BASE_DIR")
            try? FileManager.default.removeItem(at: base)
        }
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        let core = try XCTUnwrap(RustCore(.linked, base: StoragePaths.baseDirectory()))
        RustCore.current = core
        return core
    }
}

/// Test data: sets these keys in the sidecar of `file`, beside what it says already.
func putSidecar(_ values: [String: Any], for file: URL) throws {
    let url = FileStore.metadataURL(forRecordingURL: file)
    var sidecar: [String: Any] = [:]
    if let data = try? Data(contentsOf: url) {
        sidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    sidecar.merge(values) { $1 }
    try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
}

/// What the recorder leaves of a finished recording (`RecordingMetadata`).
func putFinishedRecording(_ file: URL, duration: Double, liveText: String = "") throws {
    let now = ISO8601.string(from: Date())
    try putSidecar(["recordingURL": FileStore.relativePath(for: file), "duration": duration, "timestamp": now, "lastSaved": now,
                    "isComplete": true, "transcription": ["transcript": liveText, "localTranscript": liveText]], for: file)
}
