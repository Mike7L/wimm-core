import XCTest
@testable import WimmInfrastructure

final class SpeakerTurnsTests: XCTestCase {
    func testRecordRoundTripsThroughSidecarValue() throws {
        let record = SpeakerTurnsRecord(
            speakers: 2, engine: "fluidaudio-offline", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            turns: [.init(speaker: 1, start: 0, end: 1.234, text: "Привет"),
                    .init(speaker: 2, start: 1.5, end: 2, text: "Здравствуй")])
        let json = try JSONSerialization.data(withJSONObject: record.sidecarValue)
        let decoded = try XCTUnwrap(SpeakerTurnsRecord(sidecarValue: try JSONSerialization.jsonObject(with: json)))
        XCTAssertEqual(decoded.speakers, 2)
        XCTAssertEqual(decoded.createdAt, record.createdAt)
        XCTAssertEqual(decoded.turns.map(\.text), ["Привет", "Здравствуй"])
        XCTAssertEqual(decoded.turns[0].end, 1.23)
        XCTAssertTrue(decoded.isMultiSpeaker)
    }

    /// The core gives the turns, the app the names of the voices.
    func testTheReadingBySpeakersIsRenderedWithNames() throws {
        let file = try openTestLibrary().appendingPathComponent("Wimm_2026-10-24_10-00-00_AAAA.m4a")
        try Data([0]).write(to: file)
        func readings(_ record: SpeakerTurnsRecord) throws -> LibraryNote.More {
            try putSidecar(["transcription": ["transcript": "Привет Здравствуй Как дела", SpeakerTurnsRecord.sidecarKey: record.sidecarValue]], for: file)
            return try XCTUnwrap(LibraryNote.read(file, more: true)?.more)
        }
        let two = try readings(SpeakerTurnsRecord(speakers: 2, engine: "fluidaudio-offline", turns: [
            .init(speaker: 1, start: 0, end: 1, text: "Привет"),
            .init(speaker: 2, start: 1, end: 2, text: "Здравствуй"),
            .init(speaker: 1, start: 2, end: 3, text: "Как дела")]))
        let bySpeakers = try XCTUnwrap(two.variants.first { $0.kind == .speakers })
        XCTAssertEqual(two.text(of: bySpeakers) { "Голос \($0)" }, "Голос 1: Привет\n\nГолос 2: Здравствуй\n\nГолос 1: Как дела")
        let one = try readings(SpeakerTurnsRecord(speakers: 1, engine: "fluidaudio-offline", turns: []))
        XCTAssertFalse(one.variants.contains { $0.kind == .speakers })
    }
}

final class LiveTranscriptSegmenterTests: XCTestCase {
    private let rate = 16_000

    /// Speech-like noise at `level`, or silence.
    private func audio(_ parts: [(seconds: Double, level: Float)]) -> [Float] {
        var generator = SystemRandomNumberGenerator()
        return parts.flatMap { part in
            (0..<Int(part.seconds * Double(rate))).map { _ in
                part.level == 0 ? 0 : Float.random(in: -part.level...part.level, using: &generator)
            }
        }
    }

    func testKeepsShortWindowLive() {
        XCTAssertNil(LiveTranscriptSegmenter().cutPoint(audio([(4, 0.2), (0.5, 0), (0.5, 0.2)])))
    }

    func testCutsInsideTheLatestPause() throws {
        let samples = audio([(6.5, 0.2), (0.5, 0), (2, 0.2), (0.6, 0), (1.5, 0.2)])
        let cut = try XCTUnwrap(LiveTranscriptSegmenter().cutPoint(samples))
        let seconds = Double(cut) / Double(rate)
        XCTAssertGreaterThan(seconds, 9.0)
        XCTAssertLessThan(seconds, 9.6)
    }

    func testIgnoresPauseInsideTailGuard() {
        // The only pause is in the last 0.8 s: maybe a breath, so nothing freezes yet.
        XCTAssertNil(LiveTranscriptSegmenter().cutPoint(audio([(7.5, 0.2), (0.5, 0)])))
    }

    func testForcesACutInLongUnbrokenSpeech() throws {
        let cut = try XCTUnwrap(LiveTranscriptSegmenter().cutPoint(audio([(14, 0.2)])))
        let seconds = Double(cut) / Double(rate)
        XCTAssertGreaterThanOrEqual(seconds, 6)
        XCTAssertLessThan(seconds, 13.3)
    }

    /// A far-away voice: its pauses are quiet relative to it, not to an absolute level.
    func testFindsPauseInQuietRecording() throws {
        let samples = audio([(7, 0.02), (0.5, 0.001), (2, 0.02)])
        let cut = try XCTUnwrap(LiveTranscriptSegmenter().cutPoint(samples))
        XCTAssertEqual(Double(cut) / Double(rate), 7.25, accuracy: 0.3)
    }

    func testSilenceDetection() {
        let segmenter = LiveTranscriptSegmenter()
        XCTAssertTrue(segmenter.isSilent(audio([(2, 0.0005)])))
        XCTAssertFalse(segmenter.isSilent(audio([(1.5, 0.0005), (0.5, 0.05)])))
    }
}
