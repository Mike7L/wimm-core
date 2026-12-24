import XCTest
import os
import WimmInfrastructure
@testable import WimmTranscription

/// The recording goes to OpenRouter in up to three forms, one after another.
/// Private mode switched on between two of them stops the next, and the reason
/// reaches the caller instead of "no text" or "not supported".
final class OpenRouterAudioPrivacyTests: XCTestCase {
    private var savedPrivate: String?
    private var file: URL!

    override func setUpWithError() throws {
        savedPrivate = ProcessInfo.processInfo.environment["WIMM_PRIVATE_MODE"]
        XCTAssertTrue(URLProtocol.registerClass(OpenRouterFixture.self))
        file = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString).m4a")
        try Data([1]).write(to: file)
    }

    override func tearDownWithError() throws {
        URLProtocol.unregisterClass(OpenRouterFixture.self)
        if let savedPrivate { setenv("WIMM_PRIVATE_MODE", savedPrivate, 1) } else { unsetenv("WIMM_PRIVATE_MODE") }
        try FileManager.default.removeItem(at: file)
    }

    func testPrivateModeStopsTheNextFormOfTheRequest() async throws {
        let service = TranscriptionService(rotator: APIKeyRotator(), model: "openai/gpt-4o", transport: LLMTransport())
        // An empty answer, and a refusal of the audio.
        for status in [200, 400] {
            setenv("WIMM_PRIVATE_MODE", "0", 1)
            OpenRouterFixture.state.withLock { $0 = .init(status: status) }
            do {
                _ = try await service.networkCallOpenRouter(
                    model: "openai/gpt-4o", key: "fixture-key-never-sent-to-network", fileURL: file, durationSeconds: 1, progress: nil)
                XCTFail("must refuse")
            } catch {
                XCTAssertTrue(PrivateMode.isRefusal(error), "\(status): \(error)")
            }
            XCTAssertEqual(OpenRouterFixture.state.withLock { $0.paths }, ["/api/v1/responses", "/api/v1/chat/completions"])
        }
    }
}

/// Answers without text, and switches private mode on during the second request.
private final class OpenRouterFixture: URLProtocol {
    struct State { var status = 200; var paths: [String] = [] }
    static let state = OSAllocatedUnfairLock(initialState: State())

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "openrouter.ai" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        let status = Self.state.withLock { $0.paths.append(path); return $0.status }
        if path.hasSuffix("chat/completions") { setenv("WIMM_PRIVATE_MODE", "1", 1) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
