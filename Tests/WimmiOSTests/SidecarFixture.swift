import WimmDomain
import XCTest

/// Test data: sets these keys in the sidecar of `file`, beside what it says already. The simulator has no core to do it.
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
