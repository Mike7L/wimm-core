import Foundation
import WimmInfrastructure

/// A bounded view of the source registry, and the document's headings that a run of the secretary with
/// tools reads first. Rebuilt for each run; nothing here is a second index.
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

    /// Generated once per managed run. Headings carry line numbers, never hidden body excerpts.
    static func write(task: SecretaryTask, directory: URL) throws {
        var context: [String: Any] = ["document": task.workspace.doc]
        let text = try String(contentsOf: task.workspace.document, encoding: .utf8)
        var headings: [String] = [], total = 0
        var fence: String?
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let marker = String(line.prefix(3))
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
                continue
            }
            guard fence == nil else { continue }
            let level = line.prefix(while: { $0 == "#" }).count
            guard (1...6).contains(level), line.dropFirst(level).hasPrefix(" ") else { continue }
            total += 1
            if headings.count < 200 {
                headings.append("\(index + 1) \(String(line.prefix(200)))")
            }
        }
        let outlineName = "document-outline.txt"
        let outline = "headings: total=\(total), shown=\(headings.count), truncated=\(total > headings.count)\n" + headings.joined(separator: "\n") + "\n"
        try Data(outline.utf8).write(to: directory.appendingPathComponent(outlineName), options: .atomic)
        context["document_outline"] = "\(task.runDirectory)/\(outlineName)"
        let data = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: directory.appendingPathComponent("context.json"), options: .atomic)
    }
}
