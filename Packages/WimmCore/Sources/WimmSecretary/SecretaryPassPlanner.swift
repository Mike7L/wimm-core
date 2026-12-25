import Foundation
import WimmDomain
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

public enum SecretaryPassPlanner {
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
