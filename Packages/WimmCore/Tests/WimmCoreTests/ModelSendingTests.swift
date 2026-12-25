import XCTest
import os
@testable import WimmInfrastructure

final class ModelSendingTests: XCTestCase {
    private var savedPrivate: String?
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        savedPrivate = ProcessInfo.processInfo.environment["WIMM_PRIVATE_MODE"]
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SilentProtocol.self]
        session = URLSession(configuration: configuration)
        SilentProtocol.events.withLock { $0 = [] }
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        if let savedPrivate { setenv("WIMM_PRIVATE_MODE", savedPrivate, 1) } else { unsetenv("WIMM_PRIVATE_MODE") }
        super.tearDown()
    }

    private let request = URLRequest(url: URL(string: "https://model.test/v1")!)

    /// The request was built before the switch: it is still not sent.
    func testPrivateModeRefusesBeforeAConnection() async throws {
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        do { _ = try await LLMTransport.send(request, provider: "gemini", session: session); XCTFail("must refuse") }
        catch { XCTAssertTrue(PrivateMode.isRefusal(error)) }
        do { _ = try await LLMTransport.stream(request, provider: "gemini", session: session); XCTFail("must refuse") }
        catch { XCTAssertTrue(PrivateMode.isRefusal(error)) }
        XCTAssertEqual(SilentProtocol.events.withLock { $0 }, [])
    }

    func testACancelledTaskCancelsItsRequest() async throws {
        for isStream in [false, true] {
            SilentProtocol.events.withLock { $0 = [] }
            let task = Task { [request, session] in
                if isStream { _ = try await LLMTransport.stream(request, provider: "gemini", session: session!) }
                else { _ = try await LLMTransport.send(request, provider: "gemini", session: session!) }
            }
            try await wait(for: ["start"])
            task.cancel()
            do { try await task.value; XCTFail("must stop") } catch {}
            try await wait(for: ["start", "stop"])
        }
    }

    private func wait(for events: [String]) async throws {
        for _ in 0..<400 {
            if SilentProtocol.events.withLock({ $0 }) == events { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(SilentProtocol.events.withLock { $0 }, events)
    }

    private func lines(_ text: String) async throws -> [String] {
        let bytes = AsyncStream<UInt8> { continuation in
            text.utf8.forEach { continuation.yield($0) }
            continuation.finish()
        }
        var lines: [String] = []
        for try await line in ByteLines(bytes) { lines.append(line) }
        return lines
    }

    func testLinesEndOnlyWhereTheProtocolEndsThem() async throws {
        var result = try await lines("data: один\n\ndata: два\r\n\r\nпоследняя")
        XCTAssertEqual(result, ["data: один", "data: два", "последняя"])
        // Foundation's `lines` cuts at each of these, and the JSON of the event breaks.
        let event = "data: {\"text\":\"а\u{2028}б\u{2029}в\u{85}г\"}"
        result = try await lines(event + "\r\n")
        XCTAssertEqual(result, [event])
        result = try await lines("\n\r\n")
        XCTAssertEqual(result, [])
    }
}

/// Takes a request and never answers it.
private final class SilentProtocol: URLProtocol {
    static let events = OSAllocatedUnfairLock(initialState: [String]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.events.withLock { $0.append("start") } }
    override func stopLoading() { Self.events.withLock { $0.append("stop") } }
}
