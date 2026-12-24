import XCTest
@testable import WimmInfrastructure

@MainActor
final class LLMTransportTests: XCTestCase {
    private var transport: LLMTransport?

    override func setUp() async throws {
        try await super.setUp()
        transport = LLMTransport(geminiRotator: APIKeyRotator(), openRouterRotator: OpenRouterKeyRotator())
    }

    override func tearDown() async throws {
        transport = nil
        try await super.tearDown()
    }

    func testMakeGeminiRequestUsesExplicitKey() async throws {
        let transport = try XCTUnwrap(transport)
        let request = try await transport.makeGeminiRequest(model: "gemini-test", timeout: 12.5, apiKey: "  test-key  ")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 12.5)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:generateContent")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
    }

    func testMakeGeminiRequestNeverPutsKeyInURL() async throws {
        let transport = try XCTUnwrap(transport)
        let key = "AIzaTestOnlyNotARealKey000000000"
        let request = try await transport.makeGeminiRequest(
            model: "gemini-test", timeout: 5, apiKey: key, endpoint: "streamGenerateContent")

        let url = try XCTUnwrap(request.url?.absoluteString)
        XCTAssertFalse(url.contains(key))
        XCTAssertFalse(url.contains("key="))
        XCTAssertNil(URLComponents(string: url)?.queryItems)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), key)
    }

    func testMakeGeminiRequestFallsBackToTheConfiguredKey() async throws {
        let transport = try XCTUnwrap(transport)
        let names = ["TEST_GEMINI_API_KEYS", "TEST_GEMINI_API_KEY", "GEMINI_API_KEYS", "GEMINI_API_KEY"]
        let saved = names.map { ProcessInfo.processInfo.environment[$0] }
        defer { for (name, value) in zip(names, saved) { if let value { setenv(name, value, 1) } else { unsetenv(name) } } }
        names.forEach { unsetenv($0) }
        setenv("GEMINI_API_KEYS", "fixture-key-never-sent-to-network", 1)
        let request = try await transport.makeGeminiRequest(model: "gemini-test", timeout: 1, apiKey: "   ")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "fixture-key-never-sent-to-network")
    }

    /// With no key the loader answers a placeholder: note text must not travel under it.
    func testAPlaceholderIsNoKey() async throws {
        let transport = try XCTUnwrap(transport)
        do { _ = try await transport.makeGeminiRequest(model: "m", timeout: 1, apiKey: "REPLACE_WITH_YOUR_KEY"); XCTFail("must refuse") }
        catch { XCTAssertEqual((error as NSError).code, 401) }
        do { _ = try await transport.makeOpenRouterRequest(path: "responses", timeout: 1, apiKey: "REPLACE_WITH_OPENROUTER_KEY"); XCTFail("must refuse") }
        catch { XCTAssertEqual((error as NSError).code, 401) }
    }

    func testMakeOpenRouterRequestStripsQuotesAndSetsHeaders() async throws {
        let transport = try XCTUnwrap(transport)
        let request = try await transport.makeOpenRouterRequest(
            path: "chat/completions",
            timeout: 30,
            contentType: "application/json",
            apiKey: "  \"abc123\"  "
        )

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer abc123")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 30)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testMakeOpenRouterRequestInvokesTracer() async throws {
        let transport = try XCTUnwrap(transport)
        let exp = expectation(description: "tracer")

        let tracer: @Sendable (String) -> Void = { message in
            if message.contains("current_prefix=abc123") {
                exp.fulfill()
            }
        }

        _ = try await transport.makeOpenRouterRequest(
            path: "responses",
            timeout: 5,
            tracer: tracer,
            apiKey: "abc123"
        )

        await fulfillment(of: [exp], timeout: 1.0)
    }

    func testOpenRouterAttributionHeadersReadEnvironment() async throws {
        let transport = try XCTUnwrap(transport)
        let referer = "https://example.com"
        let title = "Wimm Tests"
        setenv("OPENROUTER_HTTP_REFERER", referer, 1)
        setenv("OPENROUTER_X_TITLE", title, 1)
        defer {
            unsetenv("OPENROUTER_HTTP_REFERER")
            unsetenv("OPENROUTER_X_TITLE")
        }

        let headers = transport.openRouterAttributionHeaders()
        XCTAssertEqual(headers["HTTP-Referer"], referer)
        XCTAssertEqual(headers["X-Title"], title)
    }
}
