import WimmDomain
import XCTest

final class NoteCodableTests: XCTestCase {
    func testSuspectedNoSpeechRoundTrips() throws {
        let note = makeNote(suspectedNoSpeech: true)
        let decoded = try JSONDecoder().decode(Note.self, from: JSONEncoder().encode(note))
        XCTAssertTrue(decoded.suspectedNoSpeech)
        // Legacy notes (key absent) default to false.
        XCTAssertFalse(makeNote().suspectedNoSpeech)
    }

    private func makeNote(suspectedNoSpeech: Bool = false) -> Note {
        let id = UUID()
        return Note(id: id, index: 0, fileURL: URL(fileURLWithPath: "/tmp/\(id.uuidString).txt"), fileCreated: Date(),
                    start: 0, end: 60, text: "x", isFailed: false, screenshotURL: nil, hasRaw: false,
                    suspectedNoSpeech: suspectedNoSpeech)
    }
}
