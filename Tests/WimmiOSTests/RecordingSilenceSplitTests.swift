import XCTest
import WimmInfrastructure
@testable import WimmiOSApp

/// The iPhone reads its meter in dBFS; the split must judge it by Studio's floor.
final class RecordingSilenceSplitTests: XCTestCase {
    func testMeterPowerMapsToStudioQuietFloor() {
        let floor = SilenceSplitPolicy().quietRMS
        XCTAssertLessThan(IOSAudioRecorder.amplitude(powerDb: -60), floor)
        XCTAssertGreaterThanOrEqual(IOSAudioRecorder.amplitude(powerDb: -50), floor)
        XCTAssertEqual(IOSAudioRecorder.amplitude(powerDb: -160), 0, accuracy: 1e-6)
        XCTAssertEqual(IOSAudioRecorder.amplitude(powerDb: 0), 1, accuracy: 1e-6)
        XCTAssertEqual(IOSAudioRecorder.amplitude(powerDb: -.infinity), 0)
    }

    func testTenQuietSecondsAfterSpeechSendAtThePollRate() {
        var splitter = SilenceSplitter(policy: SilenceSplitPolicy())
        let step = IOSAudioRecorder.silencePollInterval
        let loud = IOSAudioRecorder.amplitude(powerDb: -30)
        let quiet = IOSAudioRecorder.amplitude(powerDb: -70)
        // Silence before any speech never sends.
        for _ in 0..<100 { XCTAssertFalse(splitter.feed(rms: quiet, seconds: step)) }
        XCTAssertFalse(splitter.feed(rms: loud, seconds: step))
        let ticks = Int((SilenceSplitPolicy.defaultCloseAfterSeconds / step).rounded())
        for _ in 0..<(ticks - 1) { XCTAssertFalse(splitter.feed(rms: quiet, seconds: step)) }
        XCTAssertTrue(splitter.feed(rms: quiet, seconds: step))
    }
}
