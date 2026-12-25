import Foundation
import WimmDomain

/// One saved state of a note's body text.
public struct NoteVersion: Decodable, Identifiable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable {
        /// The text as it stood before an edit replaced it — the model's
        /// refined text, the transcript, or a change made elsewhere.
        case baseline
        /// Typed in the Reader.
        case manual
        /// An earlier version or a transcript put back as the body.
        case restored
    }

    public let id: UUID
    public let text: String
    public let savedAt: Date
    public let source: Source

    private enum CodingKeys: CodingKey { case id, text, savedAt, source }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        text = try values.decode(String.self, forKey: .text)
        source = try values.decode(Source.self, forKey: .source)
        // Spelled as in the file of the history, unlike the other dates of the core.
        guard let date = ISO8601.date(from: try values.decode(String.self, forKey: .savedAt)) else {
            throw DecodingError.dataCorruptedError(forKey: .savedAt, in: values, debugDescription: "not a date")
        }
        savedAt = date
    }
}

/// Earlier texts of note bodies, which the Rust core (`history.rs`) keeps on this device in `NoteHistory/`. An actor,
/// so that the calls for one note come one after another and off the main thread.
public actor NoteVersionStore {
    private struct Versions: Decodable { let versions: [NoteVersion] }

    private let core: RustCore?

    public init(core: RustCore? = .current) {
        self.core = core
    }

    private nonisolated func call<Answer: Decodable>(_ op: String, _ request: [String: Any]) throws -> Answer {
        guard let core else { throw NoteEdit.Failure.notSaved(code: "no_core") }
        do { return try core.call(op, object: request) } catch let error as NoteReadError {
            throw NoteEdit.Failure.notSaved(code: error.code)
        }
    }

    /// Versions oldest first, for showing: an unreadable history looks like none.
    public func versions(for noteFile: URL) -> [NoteVersion] {
        let answer: Versions? = try? call("history_versions", ["file": noteFile.lastPathComponent])
        return answer?.versions ?? []
    }

    /// Keeps a text that is about to be replaced.
    /// Throws when it could not be kept; the caller then replaces nothing.
    public nonisolated func keep(_ text: String, for noteFile: URL) throws {
        let _: Empty = try call("history_keep", ["file": noteFile.lastPathComponent, "text": text])
    }

    /// Records that the body changed from `previous` to `new`, and answers all versions.
    @discardableResult
    public func record(previous: String, new: String, source: NoteVersion.Source, for noteFile: URL) throws -> [NoteVersion] {
        let answer: Versions = try call("history_record", [
            "file": noteFile.lastPathComponent, "previous": previous, "new": new, "source": source.rawValue,
        ])
        return answer.versions
    }
}
