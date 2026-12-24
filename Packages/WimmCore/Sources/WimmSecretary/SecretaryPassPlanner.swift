import Foundation
import WimmInfrastructure

/// Whether a full pass has anything to decide, answered from Wimm's own data
/// (the agent's marks, the pass boundary, file times) without a model call.
/// A note is pending when it changed at or after the stored boundary and is
/// either unmarked, or marked but with content that differs from the mark's
/// fingerprint *and* a new transcript or a human edit since the boundary. That
/// is exactly what the pass prompt asks `changed_notes` for
/// (`skip_unchanged_marked` plus `marked_changes: "transcript,edited"`), so a
/// re-analysis, a sync or a late OCR pass does not wake the agent. It counts
/// only what preparation would offer: a settled note whose re-run only moved
/// punctuation and a note under an explicit user hold are not pending, or they
/// would pin the boundary for good (2026-11: it stayed at 10-25 for weeks).
public struct SecretaryPassScan: Sendable, Equatable {
    public var boundary: Date
    public var pending: Int
    /// Of `pending`: never marked.
    public var unmarked = 0
    /// Oldest change among the pending notes; the boundary may advance no further.
    public var oldestPending: Date?
    /// UTF-8 bytes of the pending notes' body text (live text when there is no run yet):
    /// an estimate of the packet source budget they would fill, not the packet itself.
    public var pendingBytes = 0
}

/// One note of the queue as `prepare` saw it: saved with the file session so `apply`
/// can tell what is left without listing the library again.
public struct SecretaryWaitingNote: Codable, Sendable, Equatable {
    public var file: String
    /// The note's last change when the queue was built.
    public var changed: Date
    /// Fingerprints of the mark it had then; nil when it was unmarked.
    public var markText: String?
    public var markAnalysis: String?
}

public enum SecretaryPassPlanner {
    /// What is left of the queue `prepare` saved, read from the marks alone: a note is
    /// settled once it has a mark it did not have then. A note that appeared or changed
    /// after `prepare` changed after the pass started, and the boundary never moves past
    /// the start, so the next `prepare` still finds it.
    static func remaining(of waiting: [SecretaryWaitingNote], marks: AgentMarkStore) throws -> SecretaryPassScan {
        let known = try marks.marks()
        var scan = SecretaryPassScan(boundary: try marks.pass()?.asOf ?? .distantPast, pending: 0)
        for note in waiting {
            let mark = known[note.file]
            if let mark, note.markText == nil || mark.text != note.markText || mark.analysis != note.markAnalysis { continue }
            scan.pending += 1
            if mark == nil { scan.unmarked += 1 }
            scan.oldestPending = min(scan.oldestPending ?? note.changed, note.changed)
        }
        return scan
    }

    /// What the packet header promises: the saved queue without the notes of this portion.
    /// It is what `remaining(of:marks:)` answers after an apply that settles every one of them.
    static func remaining(of waiting: [SecretaryWaitingNote], afterPortion files: Set<String>) -> Int {
        waiting.count { !files.contains($0.file) }
    }

    private struct Question: RustCoreRequest {
        let op = "secretary_waiting"
        let document: String
        let fromStart: Bool
        enum CodingKeys: String, CodingKey { case op, document, fromStart = "from_start" }
    }

    private struct Answer: Decodable {
        struct Scan: Decodable {
            let boundary: Double?, pending: Int, unmarked: Int, oldest: Double?, bytes: Int
        }
        let scan: Scan?
        let refused: String?
    }

    /// What waits for a pass over `document` (`src/waiting.rs` in the Rust core); notes its registry
    /// keeps on hold are left out. nil when no pass has ended yet, so nothing says what is new;
    /// `fromStart` then counts every note. Throws when the marks or the library cannot be read:
    /// that is never "nothing waits". It reads files, so not on the main thread.
    public static func scan(document: URL, fromStart: Bool = false, core: RustCore) throws -> SecretaryPassScan? {
        let answer: Answer = try core.call(Question(document: document.path, fromStart: fromStart))
        if let refused = answer.refused { throw SecretaryCore.Failure.refused(refused) }
        func date(_ milliseconds: Double) -> Date { Date(timeIntervalSince1970: milliseconds / 1000) }
        return answer.scan.map {
            SecretaryPassScan(boundary: $0.boundary.map(date) ?? .distantPast, pending: $0.pending, unmarked: $0.unmarked,
                              oldestPending: $0.oldest.map(date), pendingBytes: $0.bytes)
        }
    }

    /// Where the boundary can move after a clean pass that started at `started`:
    /// up to the start when nothing is left pending, else only to the oldest
    /// note still waiting. Never backwards.
    public static func advancedBoundary(after scan: SecretaryPassScan, started: Date) -> Date? {
        let target = min(started, scan.oldestPending ?? started)
        return target > scan.boundary ? target : nil
    }
}
