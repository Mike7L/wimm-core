import ArgumentParser
import CryptoKit
import Foundation
import WimmInfrastructure
import WimmSecretary

/// Read-only access to a personal Markdown document for agents outside a secretary run
/// (agents reading through Bash, e.g. `secretary/tools/doc_eval.py`). Same section rules
/// and search as the secretary's addressed reads and the MCP document tools. Prints JSON
/// to stdout, or plain text with `--text`. Read subcommands refuse in private mode: the
/// caller sends the text to a cloud model. `replace-block` performs a local coordinated edit.
///
/// A whole read stays under `--max-chars` (default 20 000 UTF-16 units): Claude Code
/// moves a longer Bash output into a file the agent must open with one more call
/// (measured 2026-11-25 from about 25 000 characters), so the block budget shrinks until
/// the printed output fits, and what was left out is named for the next call.
struct Doc: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doc",
        abstract: "Read (JSON, or --text) or edit a personal document",
        subcommands: [Outline.self, Section.self, Find.self, Blocks.self, ReplaceBlock.self]
    )

    static let defaultMaxChars = 20_000

    struct Common: ParsableArguments {
        @Option(name: .long, help: "Path to the Markdown document")
        var document: String

        @Flag(name: .long, help: "Plain text: headings and paragraphs, one [bN] block ID per block, no JSON")
        var text = false

        @Option(name: .long, help: "Maximum characters (UTF-16 units) of the whole output (default 20000, under Claude Code's Bash limit)")
        var maxChars = Doc.defaultMaxChars

        func validate() throws {
            guard maxChars >= 1_000 else { throw ValidationError("--max-chars must be at least 1000") }
        }

        func load() throws -> (snapshot: SecretaryDocumentReader.Snapshot, version: String) {
            guard !PrivateMode.isEnabled else {
                throw ValidationError("Private mode: document reads for cloud agents are refused.")
            }
            let url = URL(fileURLWithPath: (document as NSString).expandingTildeInPath)
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) else {
                throw ValidationError("The document is not UTF-8 text: \(url.lastPathComponent)")
            }
            let version = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
            return (SecretaryDocumentReader.Snapshot(document: text), version)
        }

        func print(_ output: String) {
            FileHandle.standardOutput.write(Data(output.utf8))
            if !output.hasSuffix("\n") { FileHandle.standardOutput.write(Data("\n".utf8)) }
        }
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        FileHandle.standardOutput.write(Data(try json(value).utf8))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    /// Renders with a shrinking block budget (UTF-8 bytes of block text) until the output
    /// fits `maxChars`. Stops at one block: a block is never split.
    static func fit(maxChars: Int, startBytes: Int, render: (Int) throws -> (output: String, blocks: Int)) rethrows -> String {
        var budget = max(1, startBytes)
        for _ in 0..<8 {
            let (output, blocks) = try render(budget)
            let size = output.utf16.count
            if size <= maxChars || blocks <= 1 || budget == 1 { return output }
            budget = max(1, Int(Double(budget) * Double(maxChars) / Double(size) * 0.95))
        }
        return try render(budget).output
    }

    private struct ErrorPayload: Encodable {
        let code: String
        let error: String
    }

    static func printErrorJSON(code: String, error: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(ErrorPayload(code: code, error: error)) {
            FileHandle.standardError.write(data)
            FileHandle.standardError.write(Data("\n".utf8))
        }
    }

    struct Outline: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "All headings with block IDs and subtree sizes")
        @OptionGroup var common: Common
        func run() throws {
            let (snapshot, version) = try common.load()
            let headings = snapshot.outline()
            common.print(common.text ? DocText.outline(headings, version: version) : try Doc.json(["headings": headings]))
        }
    }

    struct Section: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Up to 8 sections with their subsections in one call, sharing one budget, paged by whole blocks")
        @OptionGroup var common: Common
        @Argument(help: "Heading block IDs (b12) or exact heading titles, 1 to 8")
        var queries: [String]
        @Option(name: .long, help: "First block of the page (from next_offset); only with a single section") var offset = 0
        @Option(name: .long, help: "Maximum UTF-8 bytes of block text (default: as much as fits --max-chars; at least one block is returned)")
        var limitBytes: Int?

        func validate() throws {
            guard (1...8).contains(queries.count) else { throw ValidationError("Give 1 to 8 heading IDs or titles") }
            guard offset == 0 || queries.count == 1 else { throw ValidationError("--offset continues one section: give a single section with it") }
        }

        func run() throws {
            let (snapshot, version) = try common.load()
            let output = try Doc.fit(maxChars: common.maxChars, startBytes: limitBytes ?? common.maxChars * 2) { budget in
                let read = snapshot.sections(queries: queries, offset: offset, byteLimit: budget)
                let blocks = read.sections.reduce(0) { $0 + $1.read.blocks.count }
                if common.text { return (DocText.sections(read, offset: offset, version: version), blocks) }
                if queries.count == 1, let only = read.sections.first { return (try Doc.json(only.read), blocks) }
                return (try Doc.json(read), blocks)
            }
            common.print(output)
        }
    }

    struct Find: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Blocks matching up to 5 phrases or word sets in one call (secretary search, one shared budget)")
        @OptionGroup var common: Common
        @Argument(help: "Literal phrases or words to look for, 1 to 5; a `;` inside one separates alternatives")
        var queries: [String]
        @Option(name: .long, help: "Maximum UTF-8 bytes of returned blocks (default: as much as fits --max-chars)")
        var limitBytes: Int?

        func validate() throws {
            let given = queries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard (1...5).contains(given.count), given.allSatisfy({ !$0.isEmpty && $0.count <= 200 }) else {
                throw ValidationError("Give 1 to 5 non-empty queries of at most 200 characters")
            }
        }

        func run() throws {
            let (snapshot, version) = try common.load()
            let output = try Doc.fit(maxChars: common.maxChars, startBytes: limitBytes ?? common.maxChars * 2) { budget in
                if queries.count == 1 && !common.text {
                    let read = snapshot.find(query: queries[0], byteLimit: budget)
                    return (try Doc.json(read), read.blocks.count)
                }
                let read = snapshot.find(queries: queries, byteLimit: budget)
                return (common.text ? DocText.find(read, version: version) : try Doc.json(read), read.blocks.count)
            }
            common.print(output)
        }
    }

    struct Blocks: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Exact blocks by ID (from an outline, a section or omitted_for_budget), up to 50")
        @OptionGroup var common: Common
        @Argument(help: "Block IDs (b12), 1 to 50")
        var ids: [String]

        func validate() throws {
            guard (1...50).contains(ids.count) else { throw ValidationError("Give 1 to 50 block IDs") }
        }

        private struct Result: Encodable { let blocks: [SecretaryDocumentReader.Block]; let missing: [String]; let leftOut: [String] }

        func run() throws {
            let (snapshot, version) = try common.load()
            let found = snapshot.blocks(ids: ids)
            let present = Set(found.map(\.id))
            let missing = ids.filter { !present.contains($0) }
            // Blocks come in document order; the ones past --max-chars are named, not cut.
            var page = found
            var output = ""
            while true {
                let rest = Array(found.dropFirst(page.count).map(\.id))
                output = common.text ? DocText.blocks(page, missing: missing, leftOut: rest, version: version)
                                     : try Doc.json(Result(blocks: page, missing: missing, leftOut: rest))
                if output.utf16.count <= common.maxChars || page.count <= 1 { break }
                page.removeLast()
            }
            common.print(output)
        }
    }

    struct ReplaceBlock: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "replace-block",
            abstract: "Replace one block inside a coordinated write, verifying the file's SHA-256"
        )

        @Option(name: .long, help: "Path to the Markdown document")
        var document: String

        @Option(name: .long, help: "0-based PersonalDocument block ID to replace")
        var blockId: Int

        @Option(name: .long, help: "Expected SHA-256 hex digest of the current file")
        var expectedSha256: String

        @Option(name: .long, help: "Expected SHA-256 hex digest of the target block's current Markdown")
        var expectedBlockSha256: String

        private struct Result: Encodable {
            let ok: Bool
            let sha256: String
        }

        func run() async throws {
            let expected = expectedSha256.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expected.isEmpty else {
                Doc.printErrorJSON(code: "invalid_input", error: "expected-sha256 must not be empty")
                throw ExitCode(2)
            }
            let expectedBlock = expectedBlockSha256.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expectedBlock.isEmpty else {
                Doc.printErrorJSON(code: "invalid_input", error: "expected-block-sha256 must not be empty")
                throw ExitCode(2)
            }
            let stdinData = FileHandle.standardInput.readDataToEndOfFile()
            guard let markdown = String(data: stdinData, encoding: .utf8) else {
                Doc.printErrorJSON(code: "invalid_input", error: "stdin must be valid UTF-8")
                throw ExitCode(2)
            }
            let url = URL(fileURLWithPath: (document as NSString).expandingTildeInPath).standardizedFileURL
            let store = PersonalDocumentStore(url: url)
            do {
                let newSHA256 = try await store.replaceBlock(
                    id: blockId,
                    with: markdown,
                    expectingSHA256: expected,
                    expectingBlockSHA256: expectedBlock
                )
                try Doc.printJSON(Result(ok: true, sha256: newSHA256))
            } catch PersonalDocumentError.changedOnDisk {
                Doc.printErrorJSON(code: "changed_on_disk", error: PersonalDocumentError.changedOnDisk.localizedDescription)
                throw ExitCode(3)
            } catch PersonalDocumentError.blockNotFound(let id) {
                Doc.printErrorJSON(code: "block_not_found", error: "Block \(id) not found")
                throw ExitCode(4)
            } catch {
                Doc.printErrorJSON(code: "io_error", error: error.localizedDescription)
                throw ExitCode(1)
            }
        }
    }
}
