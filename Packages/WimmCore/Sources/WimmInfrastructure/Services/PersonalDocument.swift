import Foundation
import WimmDomain

/// An ordinary Markdown file as the Rust core cuts it (`Rust/crates/wimm-core/src/document_blocks.rs`). Source ranges
/// keep edits local: no Markdown round trip, rewritten reference definitions, or sidecar writes.
public struct PersonalDocument: Sendable {
    public struct Source: Identifiable, Sendable, Equatable {
        public let id: String
        public let target: String
    }

    public struct Block: Identifiable, Sendable {
        public enum Kind: Sendable { case heading(Int), body, hidden }
        /// Its place among the blocks of this version of the text.
        public let id: Int
        public let kind: Kind
        public let markdown: String
        public let range: NSRange
        public let anchor: String?
        /// The nearest heading above it.
        public let under: Int?
        /// The Markdown without the sources that it cites; empty for a hidden block.
        public let shown: String
        public let sources: [Source]

        public var isHidden: Bool { if case .hidden = kind { true } else { false } }
        public var isHeading: Bool { if case .heading = kind { true } else { false } }
        public var title: String {
            markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                .drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        }
    }

    public let text: String
    /// Of `text`. A write names it, so that nobody else's edit is replaced.
    public let sha256: String
    public let blocks: [Block]
    public let references: [String: String]

    private struct Answer: Decodable {
        struct Block: Decodable {
            let id: Int, kind: String, start: Int, length: Int
            let level: Int?, anchor: String?, under: Int?, shown: String?, sources: [[String]]?
        }
        let text: String, sha256: String, blocks: [Block], references: [String: String]
    }

    // Asynchronous, so that no window waits while the whole text is cut.
    public init(text: String) async throws { try self.init(["text": text]) }
    public init(file: URL) async throws { try self.init(["file": file.path]) }

    private init(_ source: [String: String]) throws {
        let answer: Answer = try RustCore.document("document_blocks", ["document": source])
        let whole = answer.text as NSString
        text = answer.text
        sha256 = answer.sha256
        references = answer.references
        blocks = answer.blocks.map { block in
            let range = NSRange(location: block.start, length: block.length)
            return Block(id: block.id, kind: block.kind == "hidden" ? .hidden : block.level.map(Block.Kind.heading) ?? .body,
                         markdown: whole.substring(with: range), range: range, anchor: block.anchor, under: block.under,
                         shown: block.shown ?? "", sources: (block.sources ?? []).map { Source(id: $0[0], target: $0[1]) })
        }
    }

    /// The headings that enclose a block, outermost first. A heading encloses itself.
    public func headings(around id: Int) -> [Block] {
        var path: [Block] = [], next: Int? = id
        while let id = next, blocks.indices.contains(id) {
            if blocks[id].isHeading { path.append(blocks[id]) }
            next = blocks[id].under
        }
        return path.reversed()
    }

    /// The section a block belongs to: its nearest heading, by its stable anchor when it has one, else by its title.
    public func section(of block: Block) -> (id: String, heading: String)? {
        headings(around: block.id).last.map { ($0.anchor ?? $0.title, $0.title) }
    }

    // MARK: - Writing

    public func replacing(_ block: Block, with markdown: String) -> String {
        (text as NSString).replacingCharacters(in: block.range, with: markdown)
    }

    private struct Written: Decodable { let sha256: String }

    /// Writes the whole text, made from `previous`. What another program wrote meanwhile stays: that is a refusal
    /// (`CoreRefusal.isChangedOnDisk`).
    public static func save(_ text: String, over previous: PersonalDocument, to file: URL) async throws {
        let _: Written = try FileAccess.replace.run(file) {
            try RustCore.document("document_save", ["file": $0.path, "text": text, "expected_sha256": previous.sha256])
        }
    }

    /// Replaces one block and no other byte. Returns the SHA-256 of the new text.
    public static func replaceBlock(_ id: Int, with markdown: String, in file: URL,
                                    expectedSHA256: String, expectedBlockSHA256: String) async throws -> String {
        let written: Written = try FileAccess.replace.run(file) {
            try RustCore.document("document_replace_block", [
                "file": $0.path, "block": id, "text": markdown,
                "expected_sha256": expectedSHA256, "expected_block_sha256": expectedBlockSHA256,
            ])
        }
        return written.sha256
    }
}

extension CoreRefusal {
    /// Another program wrote the document since it was read; nothing was written over it.
    public var isChangedOnDisk: Bool { code == "changed_on_disk" }
}

extension RustCore {
    /// An operation on the document, its comments or the secretary's files (`Rust/crates/wimm-core/src/document_ops.rs`).
    /// They are for the user's own windows and run in private mode too: whoever sends the text to a model asks first.
    /// Reads whole files, so not for the main thread.
    public static func document<Answer: Decodable>(_ op: String, _ request: [String: Any]) throws -> Answer {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        return try core.ask(op, request)
    }
}

/// iCloud, editors and agents use the same files. The core cannot ask them to wait, so its whole call runs inside a
/// coordinated access, on the path that the coordinator hands over.
enum FileAccess {
    case read, append, replace

    func run<T>(_ file: URL, _ call: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?, failure: NSError?
        let coordinator = NSFileCoordinator()
        let body = { (target: URL) in result = Result { try call(target) } }
        switch self {
        case .read: coordinator.coordinate(readingItemAt: file, options: [], error: &failure, byAccessor: body)
        case .append: coordinator.coordinate(writingItemAt: file, options: [], error: &failure, byAccessor: body)
        case .replace: coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &failure, byAccessor: body)
        }
        if let result { return try result.get() }
        guard let failure else { throw CocoaError(.fileWriteUnknown) }
        // An agent in a sandbox (Codex's workspace-write) cannot reach the coordination service. Its comment is one
        // whole line added at the end, which harms nobody. The document is never written like that.
        guard self != .replace else { throw failure }
        return try call(file)
    }
}
