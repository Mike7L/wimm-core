import Foundation
import WimmDomain
import WimmInfrastructure

/// A bounded view of the source registry.
public enum SecretaryContext {
    private struct View: RustCoreRequest {
        let op = "secretary_registry"
        let document: String
        let references: [String]
        let query: String?
        let limit: Int
        let offset: Int
    }

    private struct Answer: Decodable {
        let text: String?
        let refused: String?
    }

    /// The rows that `references` or `query` name, at most twenty, as JSON; without either only
    /// the counts. Rust reads the file (`src/registry.rs`), in private mode too: it sends nothing.
    public static func registry(document: URL, references: [String] = [], query: String? = nil,
                                limit: Int = 20, offset: Int = 0, core: RustCore) throws -> Data {
        let answer: Answer = try core.call(View(document: document.path, references: references, query: query, limit: limit, offset: offset))
        if let refused = answer.refused { throw SecretaryCore.Failure.refused(refused) }
        guard let text = answer.text else { throw NoteReadError(code: "bad_reply") }
        return Data(text.utf8)
    }
}
