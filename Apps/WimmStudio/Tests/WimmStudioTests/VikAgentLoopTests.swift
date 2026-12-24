import XCTest
import os
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary
@testable import WimmStudio

/// Alyona's real prompt, message and read tools through the real Gemini tool
/// loop, with the cloud replaced by a scripted model. Checks the wiring a unit
/// test of either side cannot: a search hit's ID reaches `read_note`, the read
/// evidence reaches the model, and the answer streams out. No network.
final class VikAgentLoopTests: XCTestCase {
    private var saved: [String: String?] = [:]
    private var session: URLSession!
    private var core: RustCore!

    override func setUpWithError() throws {
        core = try builtCore()
        for key in ["GEMINI_API_KEY", "GEMINI_API_KEYS", "WIMM_PRIVATE_MODE"] { saved[key] = ProcessInfo.processInfo.environment[key] }
        setenv("GEMINI_API_KEY", "fixture-key-never-sent-to-network", 1)
        setenv("GEMINI_API_KEYS", "fixture-key-never-sent-to-network", 1)
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedGemini.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session?.invalidateAndCancel(); session = nil
        core = nil
        ScriptedGemini.handler = nil
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        super.tearDown()
    }

    func testSearchThenReadThenAnswerThroughTheRealLoop() async throws {
        let source = StoragePaths.baseDirectory().appendingPathComponent("Wimm_2026-11-06_19-00-00_CURRENT.aac")
        let asked = try XCTUnwrap(FileStore.recordingDateFromFileName(source))
        let library = RecallLibrary([
            RecallNote(id: "old-kiel", date: asked.addingTimeInterval(-40 * 86400), kind: "text", title: nil, summary: nil,
                       text: "Тётя Роза переехала в Киль весной.", filePath: "/fixture/old-kiel.txt"),
        ])
        let tools = VikContextTools(document: "# Документ\n\n## Семья\n\nПусто.", source: source, asOf: asked.addingTimeInterval(5),
                                    isAllowed: { true }, files: { [] }, library: { library })
        let context = try await tools.preloaded()
        let message = VikModelRequest.message(note: "Алёна, куда переехала тётя Роза?", context: context,
                                           query: "куда переехала тётя Роза?", now: asked)
        let step = OSAllocatedUnfairLock(initialState: 0)
        ScriptedGemini.handler = { request in
            let body = try ScriptedGemini.body(request)
            let n = step.withLock { $0 += 1; return $0 }
            let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
            switch n {
            case 1:
                let system = ((body["systemInstruction"] as? [String: Any])?["parts"] as? [[String: String]])?.first?["text"]
                XCTAssertEqual(system, VikModelRequest.prompt)
                let first = try XCTUnwrap((contents[0]["parts"] as? [[String: String]])?.first?["text"])
                XCTAssertTrue(first.contains("<now>") && first.contains("## Семья"), "Clock and preloaded outline go first")
                let declared = ((body["tools"] as? [[String: Any]])?.first?["functionDeclarations"] as? [[String: Any]])?
                    .compactMap { $0["name"] as? String } ?? []
                XCTAssertTrue(declared.contains("search_notes") && declared.contains("secretary_questions"))
                return try ScriptedGemini.sse([["functionCall": ["name": "search_notes", "args": ["query": "Роза Киль"], "id": "s1"]]])
            case 2:
                let result = try ScriptedGemini.lastResult(contents)
                XCTAssertTrue(result.contains("old-kiel"), result)
                return try ScriptedGemini.sse([["functionCall": ["name": "read_note", "args": ["id": "old-kiel"], "id": "r1"]]])
            default:
                let result = try ScriptedGemini.lastResult(contents)
                XCTAssertTrue(result.contains("переехала в Киль"), result)
                return try ScriptedGemini.sse([["text": "В Киль, весной [N:old-kiel]."]])
            }
        }
        let chat = GeminiChatStream(model: "gemini-3.8-flash", operation: .conversation, origin: "VikAgentLoopTests", core: core,
                                    transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
        var answer = ""
        for try await piece in chat.stream(system: VikModelRequest.prompt, messages: [.init(role: .user, text: message)],
                                           thinking: .lowLevel, tools: tools.tools) { answer += piece }
        XCTAssertEqual(answer, "В Киль, весной [N:old-kiel].")
        XCTAssertEqual(VikAssistant.withoutCitations(answer), "В Киль, весной.")
        XCTAssertEqual(step.withLock { $0 }, 3)
        let evidence = await tools.transcript()
        XCTAssertTrue(evidence.contains("### search_notes") && evidence.contains("### read_note"),
                      "The saved exchange keeps what was read")
    }
}

extension VikAgentLoopTests {
    /// Search and function tools in one request; the server-side search parts go back verbatim.
    func testWebSearchSharesTheRequestWithFunctionToolsAndReportsItsQueries() async throws {
        let source = StoragePaths.baseDirectory().appendingPathComponent("Wimm_2026-11-06_19-00-00_CURRENT.aac")
        let tools = VikContextTools(document: "", source: source, isAllowed: { true }, files: { [] })
        let step = OSAllocatedUnfairLock(initialState: 0)
        let searchParts: [[String: Any]] = [
            ["toolCall": ["toolType": "GOOGLE_SEARCH_WEB", "args": ["queries": ["spotify web player vs desktop app battery"]], "id": "t1"],
             "thoughtSignature": "sig-1"],
            ["toolResponse": ["toolType": "GOOGLE_SEARCH_WEB", "response": ["search_suggestions": "x"], "id": "t1"],
             "thoughtSignature": "sig-2"],
        ]
        ScriptedGemini.handler = { request in
            let body = try ScriptedGemini.body(request)
            let declared = try XCTUnwrap(body["tools"] as? [[String: Any]])
            XCTAssertNotNil(declared.first?["googleSearch"])
            XCTAssertNotNil(declared.last?["functionDeclarations"])
            let config = try XCTUnwrap(body["toolConfig"] as? [String: Any])
            XCTAssertEqual(config["includeServerSideToolInvocations"] as? Bool, true)
            XCTAssertEqual((config["functionCallingConfig"] as? [String: String])?["mode"], "VALIDATED")
            if step.withLock({ $0 += 1; return $0 }) == 1 {
                return try ScriptedGemini.sse(searchParts + [["functionCall": ["name": "secretary_questions", "args": [:], "id": "f1"]]])
            }
            let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
            let echoed = try XCTUnwrap(contents[1]["parts"] as? [[String: Any]])
            XCTAssertEqual(echoed.first?["thoughtSignature"] as? String, "sig-1")
            XCTAssertNotNil(echoed[1]["toolResponse"])
            return try ScriptedGemini.sse([["text": "В интернете пишут, что приложение экономичнее."]])
        }
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        let chat = GeminiChatStream(model: "gemini-3.8-flash-search-ok", operation: .conversation, origin: "VikAgentLoopTests", core: core,
                                    transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
        var answer = ""
        for try await piece in chat.stream(system: VikModelRequest.prompt, messages: [.init(role: .user, text: "что экономичнее?")],
                                           thinking: .lowLevel, tools: tools.tools,
                                           webSearch: .init { found in queries.withLock { $0 += found } }) { answer += piece }
        XCTAssertEqual(answer, "В интернете пишут, что приложение экономичнее.")
        XCTAssertEqual(queries.withLock { $0 }, ["spotify web player vs desktop app battery"])
        XCTAssertTrue(VikModelRequest.prompt.contains("Никогда не вставляй в поисковый запрос"))
    }

    /// A model that refuses the preview combination still answers, without search, and is not asked again.
    func testRefusedWebSearchFallsBackToTheSameRequestWithoutIt() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [Bool]())
        ScriptedGemini.handler = { request in
            let body = try ScriptedGemini.body(request)
            let searching = (body["tools"] as? [[String: Any]])?.contains { $0["googleSearch"] != nil } ?? false
            seen.withLock { $0.append(searching) }
            if searching { throw ScriptedGemini.Refusal() }
            XCTAssertNil(body["toolConfig"])
            return try ScriptedGemini.sse([["text": "Отвечаю без поиска."]])
        }
        let chat = GeminiChatStream(model: "gemini-3.8-flash-search-refused", operation: .conversation, origin: "VikAgentLoopTests", core: core,
                                    transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
        for _ in 0..<2 {
            var answer = ""
            for try await piece in chat.stream(system: "s", messages: [.init(role: .user, text: "q")], thinking: .lowLevel,
                                               webSearch: .init()) { answer += piece }
            XCTAssertEqual(answer, "Отвечаю без поиска.")
        }
        XCTAssertEqual(seen.withLock { $0 }, [true, false, false])
    }

    func testWebSearchIsRefusedInPrivateModeBeforeAnyRequest() async {
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        ScriptedGemini.handler = { _ in XCTFail("No request in private mode"); throw ScriptedGemini.Refusal() }
        let chat = GeminiChatStream(model: "gemini-3.8-flash", operation: .conversation, origin: "VikAgentLoopTests", core: core,
                                    transport: LLMTransport(geminiRotator: APIKeyRotator()), session: session)
        do {
            for try await _ in chat.stream(system: "s", messages: [.init(role: .user, text: "q")], webSearch: .init()) {}
            XCTFail("Private mode must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error), "\(error)") }
    }
}

private final class ScriptedGemini: URLProtocol {
    /// Thrown by a handler to answer HTTP 400.
    struct Refusal: Error {}
    private static let state = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> Data)?>(initialState: nil)
    static var handler: (@Sendable (URLRequest) throws -> Data)? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let data = try XCTUnwrap(Self.handler)(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                                        headerFields: ["Content-Type": "text/event-stream"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch is Refusal {
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"error\":{\"message\":\"Tool combination is not supported\"}}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}

    static func sse(_ parts: [[String: Any]]) throws -> Data {
        let object: [String: Any] = ["candidates": [["content": ["role": "model", "parts": parts]]],
                                     "usageMetadata": ["promptTokenCount": 10, "candidatesTokenCount": 5, "totalTokenCount": 15]]
        return Data(("data: " + String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n\n").utf8)
    }

    static func lastResult(_ contents: [[String: Any]]) throws -> String {
        let parts = try XCTUnwrap(contents.last?["parts"] as? [[String: Any]])
        let response = try XCTUnwrap(parts.first?["functionResponse"] as? [String: Any])
        return try XCTUnwrap((response["response"] as? [String: String])?["result"])
    }

    static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let input = request.httpBodyStream {
            input.open(); defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true { let count = input.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(contentsOf: buffer.prefix(count)) }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
