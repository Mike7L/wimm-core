import XCTest
@testable import WimmInfrastructure

final class RecordedSoundTests: XCTestCase {
    /// Half a minute of near silence, then half a minute of speech, in windows of 0.2 s.
    func testSecondsAndSpeechComeFromTheWindows() throws {
        let windows = Array(repeating: Float(0.0001), count: 150) + Array(repeating: 0.05, count: 150)
        let sound = RecordedSound.value(windowRMS: windows, windowSeconds: 0.2)
        XCTAssertEqual(try XCTUnwrap(sound["seconds"] as? Double), 60, accuracy: 0.001)
        let loudness = try XCTUnwrap(sound["loudness"] as? [Float])
        XCTAssertEqual(loudness.count, 60)
        XCTAssertEqual(loudness[45], 0.05, accuracy: 0.0001)
        let speech = try XCTUnwrap(sound["speech"] as? [[Double]])
        XCTAssertEqual(speech.count, 1)
        XCTAssertEqual(speech[0][0], 30, accuracy: 0.5)
        XCTAssertEqual(speech[0][1], 60, accuracy: 0.001)
    }

    /// The last second may be shorter than a second.
    func testNothingIsLeftOut() throws {
        let sound = RecordedSound.value(windowRMS: Array(repeating: 0.05, count: 7), windowSeconds: 0.2)
        XCTAssertEqual((sound["loudness"] as? [Float])?.count, 2)
        XCTAssertNil(RecordedSound.measure(URL(fileURLWithPath: "/tmp/no-such-\(UUID().uuidString).m4a")))
    }

    func testTheCoreTakesTheSound() throws {
        struct Answer: Decodable { struct Quality: Decodable { let issues: [String] }; let quality: Quality }
        let sound = RecordedSound.value(windowRMS: Array(repeating: 0.001, count: 150), windowSeconds: 0.2)
        let answer: Answer = try builtCore().call("transcript_health", object: ["text": "раз два три четыре", "sound": sound])
        XCTAssertTrue(answer.quality.issues.contains("silence:silent"), "\(answer.quality.issues)")
    }
}
