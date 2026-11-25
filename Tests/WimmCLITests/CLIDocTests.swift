import XCTest
import class Foundation.Bundle

/// `wimm-cli doc` as an agent calls it through Bash: several sections or searches in one
/// call, `--text`, and a whole output that stays under `--max-chars`.
final class CLIDocTests: XCTestCase {
    private var wimmURL: URL!
    private var tempDir: URL!
    private var document: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let bundleURL = Bundle(for: CLIDocTests.self).bundleURL
        var candidate = bundleURL.deletingLastPathComponent().appendingPathComponent("WimmCLI")
        if !FileManager.default.fileExists(atPath: candidate.path) {
            candidate = bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("WimmCLI")
        }
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("WimmCLI executable not found at \(candidate.path).")
        }
        wimmURL = candidate
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("WimmCLIDocTest_" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        document = tempDir.appendingPathComponent("doc.md")
        let long = (1...40).map { "**\($0) мая.** Тестовая запись номер \($0) про огород и соседа Варфоломея. " + String(repeating: "Текст ", count: 60) }
        let text = """
            # Тестовый документ

            ## Сейчас

            **Работа.** Ищу место садовника в Нижних Пеньках.

            ## Огород

            \(long.joined(separator: "\n\n"))

            ## Семья

            **3 мая.** Звонила тётя Агриппина, приедет летом.

            """
        try text.write(to: document, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        super.tearDown()
    }

    private func run(_ args: [String]) throws -> (out: String, status: Int32) {
        let task = Process()
        task.executableURL = wimmURL
        task.arguments = ["doc"] + args
        var env = ProcessInfo.processInfo.environment
        env["WIMM_BASE_DIR"] = tempDir.path
        env["WIMM_TEST_MODE"] = "1"
        task.environment = env
        let out = Pipe(), err = Pipe()
        task.standardOutput = out
        task.standardError = err
        try task.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        _ = err.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), task.terminationStatus)
    }

    func testSeveralSectionsInOneTextCall() throws {
        let (out, status) = try run(["section", "--document", document.path, "--text", "Сейчас", "Семья"])
        XCTAssertEqual(status, 0)
        XCTAssertTrue(out.hasPrefix("version "))
        XCTAssertTrue(out.contains("== section \"Сейчас\" → [b1]: complete"), out)
        XCTAssertTrue(out.contains("] **Работа.** Ищу место садовника"), out)
        XCTAssertTrue(out.contains("== section \"Семья\""), out)
        XCTAssertTrue(out.contains("тётя Агриппина"), out)
        XCTAssertFalse(out.contains("{\""), "no JSON in --text output")
    }

    func testWholeOutputStaysUnderMaxCharsAndNamesTheNextCall() throws {
        let (out, status) = try run(["section", "--document", document.path, "--text", "--max-chars", "4000", "Огород", "Семья"])
        XCTAssertEqual(status, 0)
        XCTAssertLessThanOrEqual(out.utf16.count, 4000 + 1)
        XCTAssertTrue(out.contains(": partial, blocks 0–"), out)
        XCTAssertTrue(out.contains("--offset "), out)
        // A small section after it still takes what is left of the shared budget.
        XCTAssertTrue(out.contains("== section \"Семья\" → [b44]: complete"), out)

        let json = try run(["section", "--document", document.path, "--max-chars", "4000", "Огород"]).out
        XCTAssertLessThanOrEqual(json.utf16.count, 4000 + 1)
        let read = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(read["status"] as? String, "partial", "a single section keeps the old JSON shape")
        XCTAssertNotNil(read["next_offset"])
    }

    func testSeveralSectionsInJSONShareOneBudget() throws {
        let out = try run(["section", "--document", document.path, "Сейчас", "Семья"]).out
        let read = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let sections = try XCTUnwrap(read["sections"] as? [[String: Any]])
        XCTAssertEqual(sections.map { $0["query"] as? String }, ["Сейчас", "Семья"])
        XCTAssertEqual(read["not_read"] as? [String], [])
    }

    func testOffsetNeedsASingleSection() throws {
        XCTAssertNotEqual(try run(["section", "--document", document.path, "--offset", "2", "Сейчас", "Семья"]).status, 0)
    }

    func testSeveralSearchesInOneTextCall() throws {
        let (out, status) = try run(["find", "--document", document.path, "--text", "Агриппина", "садовника", "мармелад"])
        XCTAssertEqual(status, 0)
        XCTAssertTrue(out.contains("== find \"Агриппина\": matched"), out)
        XCTAssertTrue(out.contains("== find \"садовника\": matched"), out)
        XCTAssertTrue(out.contains("== find \"мармелад\": not_found"), out)
        XCTAssertTrue(out.contains("-- # Тестовый документ\n\n[b"), "a found heading names the headings above it")
        XCTAssertTrue(out.contains("] ## Семья\n\n[b"), out)
    }

    func testBlocksNameWhatDidNotFit() throws {
        let ids = (4...20).map { "b\($0)" }
        let (out, status) = try run(["blocks", "--document", document.path, "--text", "--max-chars", "2000"] + ids + ["b9999"])
        XCTAssertEqual(status, 0)
        XCTAssertLessThanOrEqual(out.utf16.count, 2000 + 1)
        XCTAssertTrue(out.contains("== not found: b9999"), out)
        XCTAssertTrue(out.contains("== left out, over --max-chars: "), out)
    }
}
