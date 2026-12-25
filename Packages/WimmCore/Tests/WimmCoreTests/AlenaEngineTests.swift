import os
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// An invented core: C functions capture nothing, so its state is here.
enum StubCore {
    struct State { var requests: [[String: Any]] = [], answers: [String: String] = [:] }
    static let state = OSAllocatedUnfairLock(uncheckedState: State())

    static let functions = RustCore.Functions(
        open: { _ in OpaquePointer(bitPattern: 1) },
        call: { _, json in
            let request = (try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8))) as? [String: Any] ?? [:]
            return StubCore.state.withLockUnchecked { state in
                state.requests.append(request)
                return state.answers[request["op"] as? String ?? ""].flatMap { strdup($0) }
            }
        },
        free: { free($0) }, close: { _ in })
}

/// What the Swift side asks of Alyona's core and what it makes of the answers.
final class AlenaEngineTests: XCTestCase {
    override func setUp() {
        for (key, value) in ["WIMM_PRIVATE_MODE": "0", "ANTHROPIC_API_KEY": "fixture-key-never-sent-to-network"] {
            let old = ProcessInfo.processInfo.environment[key]
            addTeardownBlock { if let old { setenv(key, old, 1) } else { unsetenv(key) } }
            setenv(key, value, 1)
        }
        StubCore.state.withLockUnchecked {
            $0 = .init(answers: ["alena_open": #"{"ok":{"reader":7}}"#, "alena_close": #"{"ok":{}}"#,
                                 "alena_read": #"{"ok":{"text":"{}","ms":1,"bytes":2}}"#])
        }
    }

    private func reader() throws -> AlenaReader {
        try AlenaReader(core: RustCore(StubCore.functions, base: URL(fileURLWithPath: "/fixture")), surface: .phone, document: .text(""),
                        note: URL(fileURLWithPath: "/fixture/Recordings/Wimm_2026-01-02_10-00-00_AAAAAAAA.txt"), search: false)
    }

    func testAReaderStatesPrivateModeLeavesOutItsNoteAndIsClosed() throws {
        var reader: AlenaReader? = try reader()
        XCTAssertEqual(try reader?.read("search_notes", arguments: #"{"query":"маяк"}"#).text, "{}")
        reader = nil
        let requests = StubCore.state.withLockUnchecked { $0.requests }
        XCTAssertEqual(requests.compactMap { $0["op"] as? String }, ["alena_open", "alena_read", "alena_close"])
        XCTAssertEqual(requests[0]["exclude"] as? String, "Wimm_2026-01-02_10-00-00_AAAAAAAA.txt")
        XCTAssertNotNil(requests[0]["source_date"])
        XCTAssertEqual(requests[0]["private"] as? Bool, false)
        XCTAssertEqual(requests[1]["private"] as? Bool, false)
        XCTAssertEqual(requests[2]["reader"] as? Int, 7)
    }

    func testFailuresKeepOnlyTheirCode() throws {
        XCTAssertThrowsError(try AlenaReader(core: nil, surface: .phone, document: .text(""), search: false)) {
            XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: "no_core"))
        }
        let reader = try reader()
        let answers: [(String?, String)] = [
            (#"{"error":{"code":"not_open","message":"секрет"}}"#, "not_open"), (#"{"ok":{"text":["секрет"]}}"#, "bad_reply"),
            ("секрет", "bad_reply"), ("{}", "bad_reply"), (nil, "internal"),
        ]
        for (answer, code) in answers {
            StubCore.state.withLockUnchecked { $0.answers["alena_read"] = answer }
            XCTAssertThrowsError(try reader.read("search_notes", arguments: "{}")) {
                XCTAssertEqual($0 as? NoteReadError, NoteReadError(code: code))
                XCTAssertFalse($0.localizedDescription.contains("секрет"))
            }
        }
        StubCore.state.withLockUnchecked { $0.answers["alena_read"] = #"{"error":{"code":"private_mode","message":""}}"# }
        XCTAssertThrowsError(try reader.read("search_notes", arguments: "{}")) { XCTAssertTrue(PrivateMode.isRefusal($0), "\($0)") }
    }

    func testNothingIsAskedOnceTheQuestionIsOver() async throws {
        let reader = try reader()
        let exchange = AlenaExchange(reader: reader, model: "claude-sonnet-5-5", origin: "AlenaEngineTests")
        func ask(_ mayGoOn: Bool) async throws { for try await _ in exchange.stream(.init("где маяк?", input: .live), mayGoOn: { mayGoOn }) {} }
        do { try await ask(false); XCTFail("must end") } catch is CancellationError {}
        setenv("WIMM_PRIVATE_MODE", "1", 1)
        do { try await ask(true); XCTFail("must refuse") } catch { XCTAssertTrue(PrivateMode.isRefusal(error), "\(error)") }
        XCTAssertFalse(StubCore.state.withLockUnchecked { $0.requests.contains { $0["op"] as? String == "alena_ask" } })
    }

    /// The iPhone's talk with the real core: the second question carries the first answer, and
    /// what was heard of it, without the app keeping either.
    func testATalkRemembersWhatWasSaid() async throws {
        _ = try openTestLibrary()
        let core = try XCTUnwrap(RustCore.current)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedModel.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        func event(_ type: String, _ rest: String) -> [String] { ["event: \(type)", #"data: {"type":"\#(type)",\#(rest)}"#, ""] }
        let reply = event("message_start", #""message":{"id":"m","role":"assistant","content":[],"usage":{"input_tokens":1,"output_tokens":1}}"#)
            + event("content_block_start", #""index":0,"content_block":{"type":"text","text":""}"#)
            + event("content_block_delta", #""index":0,"delta":{"type":"text_delta","text":"Маяк стоит на мысе. Ехать час."}"#)
            + event("content_block_stop", #""index":0"#)
            + event("message_delta", #""delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}"#)
            + ["event: message_stop", #"data: {"type":"message_stop"}"#, "", ""]
        ScriptedModel.state.withLock { $0 = .init(replies: [.init(status: 200, body: reply)]) }

        let talk = try AlenaTalk(core: core)
        func ask(_ question: AlenaQuestion) async throws -> [AlenaExchange.Event] {
            let reader = try AlenaReader(core: core, surface: .phone, document: .text(""), search: false)
            var events: [AlenaExchange.Event] = []
            for try await event in AlenaExchange(reader: reader, model: "claude-sonnet-5-5", origin: "AlenaEngineTests", session: session)
                .stream(question, mayGoOn: { true }) { events.append(event) }
            return events
        }
        let events = try await ask(.init("где маяк?", input: .live, talk: talk))
        XCTAssertEqual(events.compactMap { if case .say(let line) = $0 { line } else { nil } }, ["Маяк стоит на мысе.", "Ехать час."])
        XCTAssertEqual(events.last, .done(asks: false, silent: false))
        _ = try await ask(.init("а дальше?", input: .live, talk: talk, interrupted: "Маяк стоит"))
        let sent = ScriptedModel.state.withLock { $0.bodies }.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(sent.count, 2)
        XCTAssertFalse(sent[0].contains("Маяк стоит"))
        XCTAssertTrue(sent[1].contains("где маяк?") && sent[1].contains("Маяк стоит") && sent[1].contains("а дальше?"))
    }
}
