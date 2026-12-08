import XCTest
import AVFoundation
import WimmInfrastructure
@testable import WimmiOSApp

/// The iPhone's originals must stay readable when the process dies mid-note.
final class RecordingCrashSafeFormatTests: XCTestCase {
    func testRecorderWritesADTS() {
        XCTAssertEqual(IOSAudioRecorder.fileExtension, "aac")
        XCTAssertEqual(IOSAudioRecorder.recordingSettings[AVFormatIDKey] as? Int, Int(kAudioFormatMPEG4AAC))
    }

    /// Uses the phone's microphone. A copy taken while the recorder still runs
    /// is what a killed process leaves: no stop, no finalization.
    func testRecordingThatWasNeverStoppedIsReadable() async throws {
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw XCTSkip("no microphone permission")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-safe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = directory.appendingPathComponent("live.\(IOSAudioRecorder.fileExtension)")
        let killed = directory.appendingPathComponent("killed.\(IOSAudioRecorder.fileExtension)")

        try RecordingAudioSession.activate(preference: .builtInOnly, voiceProcessing: false)
        defer { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        let recorder = try AVAudioRecorder(url: live, settings: IOSAudioRecorder.recordingSettings)
        guard recorder.record() else { throw XCTSkip("the microphone refused to start") }
        defer { recorder.stop() }
        try await Task.sleep(nanoseconds: 6_000_000_000)
        try FileManager.default.copyItem(at: live, to: killed)

        let bytes = try Data(contentsOf: killed)
        XCTAssertGreaterThan(bytes.count, 7, "nothing reached the disk in 6 s")
        guard bytes.count > 7 else { return }
        // ADTS sync word: twelve set bits open every frame.
        XCTAssertEqual(bytes[0], 0xFF)
        XCTAssertEqual(bytes[1] & 0xF0, 0xF0)

        let file = try AVAudioFile(forReading: killed)
        XCTAssertGreaterThan(Double(file.length) / file.fileFormat.sampleRate, 2)
        let seconds = await RecordedDuration.fileSeconds(of: killed)
        XCTAssertGreaterThan(seconds ?? 0, 2)
    }
}
