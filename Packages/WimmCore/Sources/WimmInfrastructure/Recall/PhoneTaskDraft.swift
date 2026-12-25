import Foundation
import WimmDomain

/// A task an outside assistant saved through the phone relay
/// (`create_task_draft`): one ordinary `.md` note whose sidecar `origin`
/// marks it. Nothing else is stored; whether it still waits is derived from
/// the note (`phone_create.rs`). A draft starts nothing: only Studio's
/// «Запустить» does.
public enum PhoneTaskDraft {
    /// From the note's `createdAt`; after that the draft is no longer offered.
    public static let lifetime: TimeInterval = 86_400

    public struct Item: Sendable, Equatable, Identifiable {
        /// The note's `recordingId`: the run id a start uses.
        public let id: UUID
        public let file: URL
        public let text: String
        public let created: Date
        /// `claude` or `chatgpt`, by the OAuth callback the request came through.
        public let client: String?
    }

    private struct Answer: Decodable {
        struct Draft: Decodable {
            let client: String?, created_at: Date, file: String, recording: UUID, text: String
        }
        let drafts: [Draft]
    }

    /// The drafts among `files`, or every one in the library, that still wait, oldest first.
    /// Throws when they could not be read: that does not mean that none waits.
    public static func waiting(among files: [URL]? = nil, now: Date = Date(), core: RustCore? = .current) throws -> [Item] {
        guard let core else { throw NoteReadError(code: "no_core") }
        var request: [String: Any] = ["now": now.syncMillis]
        if let files { request["files"] = files.map(\.lastPathComponent) }
        let answer: Answer = try core.ask("phone_drafts", request)
        return answer.drafts.map {
            Item(id: $0.recording, file: FileStore.recordingsDirectory().appendingPathComponent($0.file), text: $0.text,
                 created: $0.created_at, client: $0.client)
        }
    }
}
