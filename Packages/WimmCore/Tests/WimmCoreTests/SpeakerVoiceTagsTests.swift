import Foundation
import XCTest
@testable import WimmInfrastructure

final class SpeakerVoiceTagsTests: XCTestCase {
    private func split(voices: [SpeakerTurnsRecord.VoiceTag]) -> SpeakerTurnsRecord {
        SpeakerTurnsRecord(speakers: 2, engine: "test", createdAt: Date(timeIntervalSince1970: 1_790_000_000), turns: [
            .init(speaker: 1, start: 0, end: 2, text: "Мам, давай конкретно."),
            .init(speaker: 2, start: 2, end: 5, text: "Пора собираться."),
            .init(speaker: 1, start: 5, end: 6, text: "Хорошо."),
        ], voices: voices)
    }

    func testVoiceTagsRoundTripThroughTheSidecarValue() throws {
        let record = split(voices: [
            .init(voice: 1, card: "P000", score: 0.574, windows: 15),
            .init(voice: 2, card: nil, score: 0.29, windows: 7),
        ])
        let read = try XCTUnwrap(SpeakerTurnsRecord(sidecarValue: record.sidecarValue))
        XCTAssertEqual(read.voices, [
            .init(voice: 1, card: "P000", score: 0.57, windows: 15),
            .init(voice: 2, card: nil, score: 0.29, windows: 7),
        ])
        XCTAssertEqual(read.turns, record.turns)
        // An older record has no tags, and a value that is not a card id is not a card.
        var raw = record.sidecarValue
        raw["voices"] = [["voice": 1, "card": "мама", "windows": 4]]
        XCTAssertNil(SpeakerTurnsRecord(sidecarValue: raw)?.voices.first?.card)
        raw.removeValue(forKey: "voices")
        XCTAssertEqual(SpeakerTurnsRecord(sidecarValue: raw)?.voices, [])
    }
}
