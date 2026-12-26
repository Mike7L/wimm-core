import Foundation
import XCTest
@testable import WimmInfrastructure

/// Swift and the Rust MCP server change one marks file at the same time (Rust/docs/adr-002-writes.md).
/// Runs via Rust/scripts/check-recall.sh, which builds the Rust program. Invented notes only.
final class RustMarksWriteTests: XCTestCase {
    private typealias Mark = AgentMarkStore.Mark

    private static let program = "WIMM_RUST_MCP"
    /// Set for the copy of this test bundle that a test here starts and kills.
    private static let child = "WIMM_MARKS_WRITE_CHILD"
    private static let gone = "Wimm_2026-11-01_10-00-00_D0000001.m4a"

    private var root: URL!
    private var state: URL { root.appendingPathComponent("AgentState") }
    private var store: AgentMarkStore { AgentMarkStore(directory: state) }
    /// Of a note that no writer here touches, with a field Rust does not use.
    private let bystander = Mark(status: .applied, source: "S1", comment: "часть 2", markedAt: Date(timeIntervalSince1970: 1_796_000_000),
                                 noteId: "GONE", sidecarSHA256: "00ff", text: "t", analysis: "a", wording: "w")

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment[Self.child] == nil else { return }
        guard environment[Self.program] != nil else { throw XCTSkip("Needs the Rust program") }
        signal(SIGPIPE, SIG_IGN) // Writing to a killed program must fail, not end the tests.
        root = FileManager.default.temporaryDirectory.appendingPathComponent("marks-write-\(UUID().uuidString)")
        let recordings = root.appendingPathComponent("Recordings")
        for directory in [recordings, state] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for number in 0..<40 { try Data("Заметка \(number)".utf8).write(to: recordings.appendingPathComponent(Self.note(number))) }
        try store.update([Self.gone: bystander])
        try store.setPass(.init(asOf: Date(timeIntervalSince1970: 1_796_000_000), cursor: "17.x", comment: nil, setAt: Date(timeIntervalSince1970: 1_796_000_000)))
    }

    override func tearDown() { if let root { try? FileManager.default.removeItem(at: root) } }

    private static func note(_ number: Int) -> String { "Wimm_2026-12-01_10-00-\(number + 10)_A0000001.txt" }

    private static func mark(_ comment: String) -> Mark {
        Mark(status: .pending, source: nil, comment: comment, markedAt: Date(timeIntervalSince1970: 1_796_100_000), noteId: "N", text: "t", analysis: "a")
    }

    // MARK: - Both at work

    /// Each program checks after every write that all its own marks are as it left them: a mark
    /// the other one overwrote with an older file shows at once.
    func testNoMarkIsLostBetweenTwoPrograms() async throws {
        let rust = try startRust()
        defer { rust.kill() }
        let store = store, stop = Flag()
        let swift = Task.detached { try Self.writeMarks(to: store, until: stop) }
        let result = Result { try writeMarks(with: rust) }
        // Also after an error: it would make the folder again after `tearDown`.
        stop.set()
        let other = try await swift.value, lost = try result.get()
        XCTAssertGreaterThan(other.writes, 40, "both must have written at the same time")
        XCTAssertEqual(lost, 0, "Rust's marks")
        XCTAssertEqual(other.lost, 0, "Swift's marks")
        let marks = try store.marks()
        XCTAssertEqual(marks.count, 41)
        XCTAssertEqual(marks[Self.gone], bystander)
        XCTAssertEqual(marks[Self.note(3)]?.text, try typedNoteFingerprint(root.appendingPathComponent("Recordings/\(Self.note(3))")).text)
        XCTAssertEqual(try store.pass()?.asOf, Date(timeIntervalSince1970: 1_796_457_619))
    }

    /// Swift's side, a function of its own: as the task's closure Swift 6.3 refuses to compile it.
    private static func writeMarks(to store: AgentMarkStore, until stop: Flag) throws -> (writes: Int, lost: Int) {
        var mine: [String: String] = [:], writes = 0, lost = 0
        while !stop.isSet || writes < 20 {
            let file = note(20 + writes % 20)
            try store.update([file: mark("swift \(writes)")])
            mine[file] = "swift \(writes)"
            writes += 1
            let marks = try store.marks()
            lost += mine.filter { marks[$0.key]?.comment != $0.value }.count
        }
        return (writes, lost)
    }

    /// Returns how often a mark or the boundary was not as Rust had left it.
    private func writeMarks(with rust: Program) throws -> Int {
        var mine: [String: String] = [:], lost = 0
        for write in 0..<100 {
            let file = Self.note(write % 20)
            let answer = try rust.ask("mark_notes", ["marks": [["id": file, "status": "applied", "comment": "rust \(write)"]]])
            XCTAssertTrue(answer.hasPrefix("1 of 1 mark(s) stored"), answer)
            mine[file] = "rust \(write)"
            if write % 10 == 9 {
                let answer = try rust.ask("set_pass_boundary", ["as_of": "2026-12-05T08:00:\(write / 10 + 10)Z", "cursor": "17.\(write)"])
                XCTAssertTrue(answer.hasPrefix("Pass boundary stored"), answer)
                if try store.pass()?.cursor != "17.\(write)" { lost += 1 }
            }
            let marks = try store.marks()
            lost += mine.filter { marks[$0.key]?.comment != $0.value }.count
        }
        return lost
    }

    // MARK: - One is killed

    func testSwiftGoesOnAfterRustWasKilled() throws {
        for round in 0..<12 {
            let rust = try startRust()
            defer { rust.kill() }
            for write in 0..<200 { try rust.send("mark_notes", ["marks": [["id": Self.note(write % 20), "status": "noise", "comment": "\(round)"]]]) }
            _ = try rust.answer()
            usleep(.random(in: 0..<30_000))
            rust.kill()
            try store.update([Self.note(30): Self.mark("\(round)")])
            let marks = try store.marks()
            XCTAssertEqual(marks[Self.gone], bystander)
            XCTAssertEqual(marks[Self.note(30)]?.comment, "\(round)")
            XCTAssertEqual(marks[Self.note(0)]?.comment, "\(round)", "answered before the end")
            XCTAssertEqual(try store.pass()?.cursor, "17.x")
        }
    }

    /// A pipe in place of the marks stops Rust in the middle of a change, with the lock taken.
    func testRustKilledWithTheLockLeavesItFree() throws {
        let marks = state.appendingPathComponent("marks.json"), aside = state.appendingPathComponent("aside")
        let rust = try startRust()
        defer { rust.kill() }
        try FileManager.default.moveItem(at: marks, to: aside)
        XCTAssertEqual(mkfifo(marks.path, 0o600), 0)
        try rust.send("mark_notes", ["marks": [["id": Self.note(0), "status": "noise"]]])
        let wasLocked = waitUntilLocked()
        rust.kill()
        XCTAssertTrue(wasLocked)
        try FileManager.default.removeItem(at: marks)
        try FileManager.default.moveItem(at: aside, to: marks)
        try store.update([Self.note(30): Self.mark("after")])
        XCTAssertEqual(try store.marks().count, 2)
    }

    /// Every write is an atomic rename, so another file number means another write.
    private func marksFile() -> Int? {
        let path = state.appendingPathComponent("marks.json").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? Int
    }

    func testRustGoesOnAfterSwiftWasKilled() throws {
        let rust = try startRust()
        defer { rust.kill() }
        for round in 0..<6 {
            let holds = round == 0
            let before = marksFile()
            let swift = try startSwift(holds ? "hold" : "write")
            if holds {
                XCTAssertTrue(waitUntilLocked())
            } else {
                XCTAssertTrue(wait { self.marksFile() != before }, "the other Swift program did not write")
                usleep(.random(in: 0..<30_000))
            }
            swift.kill()
            let answer = try rust.ask("mark_notes", ["marks": [["id": Self.note(0), "status": "applied", "comment": "\(round)"]]])
            XCTAssertTrue(answer.hasPrefix("1 of 1 mark(s) stored"), answer)
            let marks = try store.marks()
            XCTAssertEqual(marks[Self.gone], bystander)
            XCTAssertEqual(marks[Self.note(0)]?.comment, "\(round)")
            XCTAssertEqual(try store.pass()?.cursor, "17.x")
        }
    }

    /// The Swift program the test above kills.
    func testChild() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raw = environment[Self.child], let mode = raw.split(separator: "|").first, let path = raw.split(separator: "|").last else {
            throw XCTSkip("Started by testRustGoesOnAfterSwiftWasKilled")
        }
        let store = AgentMarkStore(directory: URL(fileURLWithPath: String(path)))
        if mode == "hold" { try AgentStateLock.withLock(in: store.directory, name: "marks") { sleep(60) } }
        let end = Date().addingTimeInterval(60)
        var write = 0
        while Date() < end {
            try store.update([Self.note(20 + write % 20): Self.mark("\(write)")])
            write += 1
        }
    }

    // MARK: - Programs

    private func startRust() throws -> Program {
        var environment = ProcessInfo.processInfo.environment
        let path = try XCTUnwrap(environment[Self.program])
        environment["WIMM_OUTBOX_DIR"] = nil
        environment.merge(["WIMM_BASE_DIR": root.path, "WIMM_PRIVATE_MODE": "0", "WIMM_MCP_TOOLS": "mark_notes,set_pass_boundary"]) { $1 }
        return try Program(URL(fileURLWithPath: path), ["mcp"], environment)
    }

    private func startSwift(_ mode: String) throws -> Program {
        var environment = ProcessInfo.processInfo.environment
        environment[Self.child] = "\(mode)|\(state.path)"
        let bundle = Bundle(for: Self.self).bundlePath
        return try Program(try XCTUnwrap(Bundle.main.executableURL), ["-XCTest", "\(NSStringFromClass(Self.self))/testChild", bundle], environment)
    }

    private func waitUntilLocked() -> Bool {
        let fd = open(state.appendingPathComponent(".marks.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        defer { close(fd) }
        return wait {
            if flock(fd, LOCK_EX | LOCK_NB) != 0 { return errno == EWOULDBLOCK }
            flock(fd, LOCK_UN)
            return false
        }
    }

    private func wait(for condition: () -> Bool) -> Bool {
        for _ in 0..<4000 {
            if condition() { return true }
            usleep(5000)
        }
        return false
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private final class Program {
        private let process = Process(), input = Pipe(), output = Pipe()
        private var read = Data()

        init(_ executable: URL, _ arguments: [String], _ environment: [String: String]) throws {
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        func send(_ tool: String, _ arguments: [String: Any]) throws {
            let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments] as [String: Any]]
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
        }

        func answer() throws -> String {
            while !read.contains(10) {
                var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 30_000) > 0 else { throw CocoaError(.fileReadUnknown) }
                let more = output.fileHandleForReading.availableData
                if more.isEmpty { throw CocoaError(.fileReadUnknown) }
                read += more
            }
            let line = read.prefix { $0 != 10 }
            read = Data(read.dropFirst(line.count + 1))
            let reply = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            let content = (reply?["result"] as? [String: Any])?["content"] as? [[String: Any]]
            return try XCTUnwrap(content?.first?["text"] as? String)
        }

        func ask(_ tool: String, _ arguments: [String: Any]) throws -> String {
            try send(tool, arguments)
            return try answer()
        }

        /// At once, wherever it is. Only this one program.
        func kill() {
            guard process.isRunning else { return }
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}
