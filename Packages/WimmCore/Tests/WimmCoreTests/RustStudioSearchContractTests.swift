import XCTest
import WimmDomain
import WimmInfrastructure
@testable import WimmSecretary

/// What the Swift side asks of the Rust core and what it makes of the answers,
/// with invented C functions in the core's place.
final class RustStudioSearchContractTests: XCTestCase {
    /// C functions capture nothing, so the invented core keeps its state here.
    private final class Stub: @unchecked Sendable {
        static let shared = Stub()
        private let lock = NSLock()
        private var requests: [[String: Any]] = []
        private var answers: [String: String] = [:]
        private var closed = 0
        private var onCall: (@Sendable () -> Void)?

        func reset() {
            lock.withLock { requests = []; answers = [:]; closed = 0; onCall = nil }
            answer("snapshot", #"{"ok":{"snapshot":7,"notes":3,"failed":0}}"#)
            answer("release", #"{"ok":{}}"#)
            answer("search", #"{"ok":{"items":[],"total":0}}"#)
        }
        func answer(_ op: String, _ json: String?) { lock.withLock { answers[op] = json } }
        func duringCalls(_ action: @escaping @Sendable () -> Void) { lock.withLock { onCall = action } }
        func ops() -> [String] { lock.withLock { requests.compactMap { $0["op"] as? String } } }
        func request(_ op: String) -> [String: Any]? { lock.withLock { requests.first { $0["op"] as? String == op } } }
        func closeCount() -> Int { lock.withLock { closed } }
        func close() { lock.withLock { closed += 1 } }

        func call(_ json: String) -> String? {
            let request = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            let (answer, action): (String?, (@Sendable () -> Void)?) = lock.withLock {
                requests.append(request)
                return (answers[request["op"] as? String ?? ""], onCall)
            }
            if request["op"] as? String == "search" { action?() }
            return answer
        }
    }

    private var savedMode: String?

    override func setUp() {
        savedMode = ProcessInfo.processInfo.environment["WIMM_PRIVATE_MODE"]
        setenv("WIMM_PRIVATE_MODE", "0", 1)
        Stub.shared.reset()
    }

    override func tearDown() {
        if let savedMode { setenv("WIMM_PRIVATE_MODE", savedMode, 1) } else { unsetenv("WIMM_PRIVATE_MODE") }
    }

    private func makeSearch() -> RustStudioSearch {
        RustStudioSearch(functions: .init(
            open: { _ in OpaquePointer(bitPattern: 1) },
            call: { _, request in Stub.shared.call(String(cString: request)).flatMap { strdup($0) } },
            free: { free($0) },
            close: { _ in Stub.shared.close() }))
    }

    private func makeReader(_ search: RustStudioSearch) -> VikContextTools.Reader {
        search.reader(base: URL(fileURLWithPath: "/fixture"), excluding: URL(fileURLWithPath: "/fixture/question.txt"))
    }

    func testRequestsStatePrivateModeAndTheSnapshotIsReleasedOnce() async throws {
        let search = makeSearch()
        var reader: VikContextTools.Reader? = makeReader(search)
        _ = try await reader?.search("маяк", nil, Date(timeIntervalSince1970: 10), 0, 10)
        _ = try await reader?.search("маяк", nil, Date(timeIntervalSince1970: 10), 10, 10)
        XCTAssertEqual(Stub.shared.ops(), ["snapshot", "search", "search"], "one snapshot for all pages")

        let opened = try XCTUnwrap(Stub.shared.request("snapshot"))
        XCTAssertEqual(Set(opened.keys), ["op", "private", "exclude"])
        XCTAssertEqual(opened["exclude"] as? String, "question.txt")
        XCTAssertEqual(opened["private"] as? Bool, false)
        let page = try XCTUnwrap(Stub.shared.request("search"))
        XCTAssertEqual(Set(page.keys), ["op", "private", "snapshot", "query", "until", "offset", "limit"])
        XCTAssertEqual(page["snapshot"] as? Int, 7)
        XCTAssertEqual(page["until"] as? Int, 10_000)
        XCTAssertEqual(page["private"] as? Bool, false)

        await search.evict()
        XCTAssertEqual(Stub.shared.closeCount(), 0, "the exchange still uses the core")
        reader = nil
        XCTAssertEqual(Stub.shared.ops().filter { $0 == "release" }.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(Stub.shared.request("release")).keys), ["op", "snapshot"])
        XCTAssertEqual(Stub.shared.closeCount(), 1)
    }

    func testAnAnswerThatArrivesInPrivateModeIsDropped() async throws {
        let reader = makeReader(makeSearch())
        Stub.shared.duringCalls { setenv("WIMM_PRIVATE_MODE", "1", 1) }
        do {
            _ = try await reader.search("маяк", nil, Date(), 0, 10)
            XCTFail("Private mode must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error), "\(error)") }
        let asked = Stub.shared.ops()
        do {
            _ = try await reader.read(nil, Date())
            XCTFail("Private mode must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error), "\(error)") }
        XCTAssertEqual(Stub.shared.ops(), asked, "and nothing more is asked")
    }

    func testFailuresKeepOnlyTheirCode() async throws {
        let answers: [(String?, String)] = [
            (#"{"error":{"code":"unknown_snapshot","message":"the snapshot is not open"}}"#, "unknown_snapshot"),
            (#"{"ok":{"items":"секрет"}}"#, "bad_reply"), ("секрет", "bad_reply"), ("{}", "bad_reply"), (nil, "internal"),
        ]
        for (answer, code) in answers {
            Stub.shared.answer("search", answer)
            do {
                _ = try await makeReader(makeSearch()).search("секрет", nil, Date(), 0, 10)
                XCTFail("must fail: \(code)")
            } catch {
                XCTAssertEqual(error as? NoteReadError, NoteReadError(code: code))
                XCTAssertFalse(error.localizedDescription.contains("секрет"))
            }
        }
        Stub.shared.answer("search", #"{"error":{"code":"private_mode","message":""}}"#)
        do {
            _ = try await makeReader(makeSearch()).search("маяк", nil, Date(), 0, 10)
            XCTFail("must refuse")
        } catch { XCTAssertTrue(PrivateMode.isRefusal(error), "\(error)") }
    }

    /// No snapshot is remembered from a failed opening: the next read tries again.
    func testAMissingLibraryIsAnErrorAndIsTriedAgain() async throws {
        let reader = makeReader(makeSearch())
        Stub.shared.answer("snapshot", #"{"error":{"code":"library_missing","message":""}}"#)
        do {
            _ = try await reader.search("маяк", nil, Date(), 0, 10)
            XCTFail("must fail")
        } catch { XCTAssertEqual(error as? NoteReadError, NoteReadError(code: "library_missing")) }
        Stub.shared.answer("snapshot", #"{"ok":{"snapshot":8,"notes":0,"failed":0}}"#)
        let page = try await reader.search("маяк", nil, Date(), 0, 10)
        XCTAssertEqual(page.total, 0)
        XCTAssertEqual(Stub.shared.request("search")?["snapshot"] as? Int, 8)
    }
}
