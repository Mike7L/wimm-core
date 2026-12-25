import CryptoKit
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// The document over the real core: what the core answers arrives whole, and no failure writes the file.
final class PersonalDocumentTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        try useBuiltCore()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        file = folder.appendingPathComponent("personal.md")
    }

    private func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func onDisk() throws -> String { try String(contentsOf: file, encoding: .utf8) }

    func testBlocksCarryTheirPlaceSourcesAndHeadings() async throws {
        let text = "# Дом 😀\r\n\r\n<a id=\"work\"></a>\r\n## Работа\r\n\r\nМоя **мысль**. [S01]\r\n\r\n[S01]: ../recordings/note.meta.json\r\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let document = try await PersonalDocument(file: file)
        XCTAssertEqual(document.text, text)
        XCTAssertEqual(document.sha256, sha256(text))
        XCTAssertEqual(document.references["S01"], "../recordings/note.meta.json")
        let block = try XCTUnwrap(document.blocks.first { $0.markdown == "Моя **мысль**. [S01]" })
        XCTAssertEqual(block.sources, [.init(id: "S01", target: "../recordings/note.meta.json")])
        XCTAssertEqual(block.shown, "Моя **мысль**.")
        XCTAssertEqual(document.headings(around: block.id).map(\.title), ["Дом 😀", "Работа"])
        XCTAssertEqual(document.section(of: block)?.id, "work")
        XCTAssertEqual(document.section(of: block)?.heading, "Работа")
        XCTAssertTrue(document.blocks.contains { $0.isHidden && $0.shown.isEmpty })
        XCTAssertEqual(document.replacing(block, with: "Новая мысль. [S01]"), text.replacingOccurrences(of: "Моя **мысль**.", with: "Новая мысль."))
    }

    func testASaveNeverReplacesAnotherEdit() async throws {
        try "Original".write(to: file, atomically: true, encoding: .utf8)
        let first = try await PersonalDocument(file: file)
        try await PersonalDocument.save("First", over: first, to: file)
        try await PersonalDocument.save("Second", over: PersonalDocument(text: "First"), to: file)
        XCTAssertEqual(try onDisk(), "Second")
        do {
            try await PersonalDocument.save("Owner edit", over: first, to: file)
            XCTFail("A stale draft must not overwrite the secretary")
        } catch let refusal as CoreRefusal { XCTAssertTrue(refusal.isChangedOnDisk) }
        XCTAssertEqual(try onDisk(), "Second")
    }

    func testAReplacedBlockNamesTheNewTextAndARefusalItsCode() async throws {
        let text = "# Заголовок\n\nАбзац.\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        func replace(_ block: Int, over old: String) async throws -> String {
            try await PersonalDocument.replaceBlock(block, with: "Правка.", in: file, expectedSHA256: sha256(text), expectedBlockSHA256: sha256(old))
        }
        for (block, old, code) in [(999, "Абзац.", "block_not_found"), (1, "Другой.", "changed_on_disk")] {
            do { _ = try await replace(block, over: old); XCTFail("expected \(code)") } catch let refusal as CoreRefusal {
                XCTAssertEqual(refusal.code, code)
                XCTAssertNotEqual(refusal.reason, code)
            }
            XCTAssertEqual(try onDisk(), text)
        }
        let next = try await replace(1, over: "Абзац.")
        XCTAssertEqual(try onDisk(), "# Заголовок\n\nПравка.\n")
        XCTAssertEqual(next, sha256(try onDisk()))
    }

    func testWithoutTheCoreNothingIsReadOrWritten() async throws {
        try "Original".write(to: file, atomically: true, encoding: .utf8)
        let document = try await PersonalDocument(file: file)
        RustCore.current = nil
        do { try await PersonalDocument.save("Edit", over: document, to: file); XCTFail("expected an error") } catch {
            XCTAssertEqual(error as? NoteReadError, NoteReadError(code: "no_core"))
        }
        do { _ = try await PersonalDocument(file: file); XCTFail("expected an error") } catch {}
        XCTAssertEqual(try onDisk(), "Original")
    }
}
