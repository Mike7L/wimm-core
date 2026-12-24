import Foundation
import WimmInfrastructure

/// Reads inside a session, made by the Rust core (`src/session_read.rs`): a page of the document, and one more
/// note in full or a known one again. The session says what it has and what still fits, and keeps what it gets.
extension SecretaryPacketFiles.State {
    private struct Session: Encodable {
        let document: String, documentSHA: String, registrySHA: String, sources: [String]
        enum CodingKeys: String, CodingKey {
            case document, documentSHA = "document_sha256", registrySHA = "registry_sha256", sources
        }
    }

    private struct DocumentQuestion: RustCoreRequest {
        let op = "secretary_read"
        let `private` = PrivateMode.isEnabled
        let session: Session, operation: String, query: String, offset: Int, tail: Bool
        let supplied: [String], limit: Int, budget: Int
    }

    private struct DocumentAnswer: Decodable {
        struct Read: Decodable {
            let reply: String, added: [[String: String]], addedBytes: Int
            enum CodingKeys: String, CodingKey { case reply, added, addedBytes = "added_bytes" }
        }
        let read: Read?, refused: String?
    }

    private struct SourceQuestion: RustCoreRequest {
        struct Known: Encodable { let file: String, sidecar: String }
        let op = "secretary_source"
        let `private` = PrivateMode.isEnabled
        let session: Session, source: String, room: Int, again: Known?
    }

    private struct SourceAnswer: Decodable {
        struct Source: Decodable {
            struct Read: Decodable { let text: String, receipt: SecretaryReadReceipt }
            let read: Read?, not: String?
        }
        let source: Source?, refused: String?
    }

    /// The answer for the reader. Blocks the session did not have are added to it.
    mutating func readDocument(_ operation: String, query: String, offset: Int, tail: Bool, limit: Int, core: RustCore) throws -> String {
        var input = try SecretaryPacketFiles.object(input)
        guard let blocks = input["document_blocks"] as? [[String: String]] else { throw SecretaryPacket.Failure("Packet input has no document blocks.") }
        let answer: DocumentAnswer = try core.call(DocumentQuestion(
            session: session(try Self.sources(input)), operation: operation, query: query, offset: offset, tail: tail,
            supplied: blocks.compactMap { $0["id"] }, limit: limit, budget: max(0, (documentReadBudget ?? 96_000) - documentReadBytes)))
        guard let read = answer.read else { throw SecretaryPacket.Failure(answer.refused ?? "The core did not read the document.") }
        if !read.added.isEmpty {
            input["document_blocks"] = blocks + read.added
            self.input = try Self.encoded(input)
            documentReadBytes += read.addedBytes
        }
        return read.reply
    }

    /// Puts the note as it is now into the session, and its receipt. Otherwise says why not, for the reader.
    mutating func readSource(_ id: String, core: RustCore) throws -> String? {
        var input = try SecretaryPacketFiles.object(input)
        var sources = try Self.sources(input)
        let known = sources.firstIndex { $0["source"] as? String == id }
        let others = sources.indices.filter { $0 != known }.reduce(0) { $0 + ((sources[$1]["full_text"] as? String)?.utf8.count ?? 0) }
        let answer: SourceAnswer = try core.call(SourceQuestion(
            session: session(sources), source: id, room: sourceLimit - others,
            again: known.map { .init(file: receipts[$0].file, sidecar: receipts[$0].sidecar) }))
        guard let source = answer.source else { throw SecretaryPacket.Failure(answer.refused ?? "The core did not read the source.") }
        guard let read = source.read else { return source.not }
        if let known {
            sources[known]["full_text"] = read.text; receipts[known] = read.receipt
        } else {
            sources.append(["source": id, "full_text": read.text]); receipts.append(read.receipt)
        }
        input["sources"] = sources; input["selected_count"] = sources.count
        self.input = try Self.encoded(input)
        return nil
    }

    private func session(_ sources: [[String: Any]]) -> Session {
        Session(document: document.path, documentSHA: SecretaryBookkeeping.digest(documentData),
                registrySHA: SecretaryBookkeeping.digest(registryData), sources: sources.compactMap { $0["source"] as? String })
    }

    private static func sources(_ input: [String: Any]) throws -> [[String: Any]] {
        guard let sources = input["sources"] as? [[String: Any]] else { throw SecretaryPacket.Failure("Packet input has no sources.") }
        return sources
    }

    private static func encoded(_ input: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
