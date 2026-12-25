import XCTest
import WimmDomain
@testable import WimmInfrastructure

/// Realtime, on-device and cloud transcripts of one note live side by side
/// and none of them destroys another (`TranscriptKind`).
final class TranscriptKindsTests: XCTestCase {
    private var noteFile: URL!

    override func setUpWithError() throws {
        noteFile = try openTestLibrary().appendingPathComponent("Wimm_2026-10-24_10-00-00_KIND.m4a")
        try Data().write(to: noteFile)
    }

    private func run(_ provider: String, _ model: String, _ text: String) throws {
        try recordRunSuccess(file: noteFile, provider: provider, model: model, audioDuration: 4,
                         startedAt: Date(), elapsedSeconds: 1, transcript: text,
                         speechStatus: .speech, rawResponse: nil)
    }

    private func sidecar() throws -> [String: Any] {
        let data = try Data(contentsOf: FileStore.metadataURL(forRecordingURL: noteFile))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testProvidersAndModelsClassify() {
        XCTAssertEqual(TranscriptKind.ofProvider("parakeet"), .local)
        XCTAssertEqual(TranscriptKind.ofProvider("whisperkit"), .local)
        XCTAssertEqual(TranscriptKind.ofProvider("native"), .local)
        XCTAssertEqual(TranscriptKind.ofProvider("gemini"), .cloud)
        XCTAssertEqual(TranscriptKind.ofProvider("openrouter"), .cloud)
        XCTAssertNil(TranscriptKind.ofProvider("test"))
        XCTAssertNil(TranscriptKind.ofProvider(nil))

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
        // ModelRouter files Parakeet under Gemini; the cloud choice must not.
        XCTAssertEqual(TranscriptKind.cloud.retranscriptionModel(configured: ParakeetModel.ultra),
                       ModelSelection.defaultGeminiModel)
        XCTAssertNil(TranscriptKind.realtime.retranscriptionModel())
    }

    func testLatestLocalAndCloudRunsAreBothAddressable() throws {
        FileStore.storeLiveText("live", for: noteFile)
        try run("parakeet", "ultra", "parakeet text")
        try run("gemini", "gemini-3-flash-preview", "cloud text")

        let transcription = try XCTUnwrap(TranscriptRuns.transcription(fromSidecar: try sidecar()))
        XCTAssertEqual(TranscriptRuns.realtime(in: transcription), "live")
        let local = try XCTUnwrap(TranscriptRuns.latest(.local, in: transcription))
        XCTAssertEqual(local.text, "parakeet text")
        XCTAssertFalse(local.isCurrent)
        let cloud = try XCTUnwrap(TranscriptRuns.latest(.cloud, in: transcription))
        XCTAssertEqual(cloud.text, "cloud text")
        XCTAssertTrue(cloud.isCurrent)

        let variants = NoteTranscriptVariant.variants(fromSidecar: try sidecar())
        XCTAssertEqual(variants.map(\.kind), [.realtime, .local, .cloud])
        XCTAssertEqual(variants.map(\.isCurrentRun), [false, false, true])
        XCTAssertEqual(variants[1].provider, "parakeet")

        // get_note prints the run the current one replaced.
        let other = RecallSidecar(try sidecar()).otherRuns
        XCTAssertEqual(other.map(\.text), ["parakeet text"])
    }

    /// An iPhone build wrote `transcription` as a plain string, its live text.
    func testALiveTextStoredAsAStringIsNoSecondHypothesis() async throws {
        try putSidecar(["transcription": "живой текст с айфона"], for: noteFile)
        XCTAssertEqual(NoteTranscriptVariant.variants(fromSidecar: try sidecar()).map(\.kind), [.realtime])
        let live = await TranscriptRepository().localTranscriptText(for: noteFile)
        XCTAssertNil(live)
    }

    func testLocalTranscriptTextIsNilWhenAbsentOrBlank() async throws {
        let repo = TranscriptRepository()
        var live = await repo.localTranscriptText(for: noteFile)
        XCTAssertNil(live, "imports have none")
        try putSidecar(["transcription": ["transcript": "cloud", "provider": "gemini", "localTranscript": "   "]], for: noteFile)
        live = await repo.localTranscriptText(for: noteFile)
        XCTAssertNil(live, "a blank one must not reach the refine prompt")
        try putSidecar(["transcription": ["transcript": "cloud", "provider": "gemini", "localTranscript": "live"]], for: noteFile)
        live = await repo.localTranscriptText(for: noteFile)
        XCTAssertEqual(live, "live")
    }
}
