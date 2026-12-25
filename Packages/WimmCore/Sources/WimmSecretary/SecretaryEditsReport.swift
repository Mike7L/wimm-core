import Foundation

/// Visible counts of the sources a pass kept out of the model input (proposal 2026-10-31):
/// no text yet, an image with almost no readable text, unfinished work waiting for a change,
/// or skipped after two passes unmentioned. Counted among the notes scanned before the packet
/// filled, not the whole library.
public struct SecretaryHostQueues: Codable, Sendable, Equatable {
    public var waitingForText: Int
    public var waitingForViewing: Int
    public var skipped: Int
    public var unfinished: Int = 0
    enum CodingKeys: String, CodingKey {
        case waitingForText = "waiting_for_text", waitingForViewing = "waiting_for_viewing", skipped, unfinished
    }
}

/// What a pass made of the model's answer (`packet-edit-report.json`), as far as the window shows it.
/// The Rust core writes it (`src/reply_check.rs`).
struct SecretaryEditsReport: Decodable {
    static let fileName = "packet-edit-report.json"
    /// The review queue as it was before the pass wrote its questions.
    static let queueBeforeName = "packet-queue-before.md"

    struct Edit: Decodable {
        let sources: [String]
        /// Text this edit removed from the document, verbatim, for review.
        let deleted: String?
    }

    struct Source: Decodable {
        let id: String
        let file: String
        /// used | reviewed | unfinished | unmentioned | rejected (the whole reply was refused, or the
        /// source is in an edit group that was)
        let outcome: String
        let reason: String?
    }

    struct StatusUpdate: Decodable { let accepted: Bool }

    let accepted: Bool
    let rejection: String?
    let edits: [Edit]
    let sources: [Source]
    /// Of partial views: not_a_note (marked noise) or left_blocked.
    let previews: [Source]?
    let lazyReply: Bool
    /// Absent in reports written before 2026-11-10.
    let statusUpdates: [StatusUpdate]?
}
