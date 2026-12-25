import Foundation
import WimmDomain

/// Retranscriptions that agents (`request_retranscription`) and Studio asked for, worked off one
/// at a time by `RetranscriptionWorker`. The Rust core keeps them (`retranscription.rs`, in
/// `AgentState/retranscription-queue.json`, local only) with their outcome, including the ones that
/// leave the sidecar untouched: a no-speech verdict never replaces earlier text.
///
/// Every call reads the file, and most wait for the lock that other programs take too: not on the main thread.
/// A queue that cannot be read throws a `CoreRefusal` and is left as it is.
public enum RetranscriptionQueue {
    public struct Entry: Decodable, Sendable, Equatable {
        public enum State: String, Decodable, Sendable { case queued, running, done, failed }

        public let file: String
        /// The note an attachment belonged to, in requests from when notes had attachments.
        public let parent_file: String?
        public let attachment_id: String?
        public let model: String
        public let reason: String?
        public let state: State
        /// Milliseconds. With `file` it names the request: a recording can have been in the queue before.
        public let requested_at: Int64
        /// `speech: 12 → 340 words`, `no_speech` or the failure.
        public let outcome: String?
    }

    private struct Entries: Decodable { let entries: [Entry] }
    private struct Claimed: Decodable { let entry: Entry? }
    private struct Added: Decodable {
        struct One: Decodable { let queued: Bool }
        let results: [One]
    }

    /// Oldest first.
    public static func entries() throws -> [Entry] {
        let answer: Entries = try ask("queue_entries")
        return answer.entries
    }

    /// Asks for these recordings; one that already waits keeps its request. Returns how many are new.
    public static func add(_ files: [URL], model: String, reason: String) throws -> Int {
        let answer: Added = try ask("queue_enqueue", ["now": now, "entries": files.map {
            ["file": $0.path, "note_id": $0.stableUUID.uuidString, "model": model, "reason": reason] as [String: Any]
        }])
        return answer.results.filter(\.queued).count
    }

    /// Takes the oldest waiting request for this process. What a worker that died left running waits again.
    public static func claim() throws -> Entry? {
        let answer: Claimed = try ask("queue_claim", ["pid": getpid(), "now": now])
        return answer.entry
    }

    public static func finish(_ entry: Entry, failed: Bool, outcome: String) throws {
        let _: Empty = try ask("queue_finish", ["file": entry.file, "requested_at": entry.requested_at,
                                                "state": failed ? "failed" : "done", "outcome": outcome, "now": now])
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func ask<Answer: Decodable>(_ op: String, _ request: [String: Any] = [:]) throws -> Answer {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        return try core.ask(op, request)
    }
}
