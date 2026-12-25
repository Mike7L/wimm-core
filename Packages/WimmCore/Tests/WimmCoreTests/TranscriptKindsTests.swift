import XCTest
import WimmDomain
import WimmInfrastructure

final class TranscriptKindsTests: XCTestCase {
    func testModelsClassify() {
        XCTAssertEqual(TranscriptKind.ofModel(ParakeetModel.ultra), .local)
        XCTAssertEqual(TranscriptKind.ofModel("whisper:large-v3"), .local)
        XCTAssertEqual(TranscriptKind.ofModel("gemini-3-flash-preview"), .cloud)
        XCTAssertEqual(TranscriptKind.ofModel("openai/gpt-4o-mini-transcribe"), .cloud)
    }

    func testRetranscriptionModelNeverPicksParakeetForTheCloud() {
        XCTAssertEqual(TranscriptKind.local.retranscriptionModel(configured: "gemini-3-flash-preview"),
                       ParakeetModel.ultra)
        XCTAssertEqual(TranscriptKind.cloud.retranscriptionModel(configured: "gemini-3-flash-preview"),
                       "gemini-3-flash-preview")
        XCTAssertEqual(TranscriptKind.cloud.retranscriptionModel(configured: ParakeetModel.ultra),
                       ModelSelection.defaultGeminiModel)
        XCTAssertNil(TranscriptKind.realtime.retranscriptionModel())
    }

    func testPromotedLiveTextIsNoRun() {
        XCTAssertNil(TranscriptRuns.current(in: [:]))
        XCTAssertNil(TranscriptRuns.current(in: ["transcript": "  "]))
        XCTAssertNil(TranscriptRuns.current(in: ["transcript": "Привет", "localTranscript": "Привет", "speechStatus": "speech"]))
        XCTAssertEqual(TranscriptRuns.current(in: ["transcript": "Привет", "localTranscript": "Привет", "provider": "parakeet"]), "Привет")
        XCTAssertEqual(TranscriptRuns.current(in: ["transcript": " Привет из файла "]), "Привет из файла")
    }
}
