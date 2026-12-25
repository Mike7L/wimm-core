import Foundation
import WimmInfrastructure

/// Writes a checked reply into the workspace: `src/apply.rs` in the Rust core, the one writer for a pass of the
/// dispatcher, of a file session and of the iPhone.
extension SecretaryPacket {
    struct Applied: Decodable {
        /// The reply is checked again right before it is written, so this may differ from the first check.
        let report: EditsReport
        /// nil: the reply settles nothing, and only its report was written.
        let result: SecretaryResult?
        /// The document as it was, from the workspace's folder on.
        let backup: String?
        let bookkeeping: SecretaryBookkeepingReport
        /// All of them, those of `bookkeeping` too. The boundary moves only without any.
        let findings: [String]
        /// Notes that still wait for a pass; nil when they were not counted.
        let remaining: Int?
        /// The disk refused a write after others were made: what happened.
        let stopped: String?
        private let boundaryBefore: Double?, boundaryAfter: Double?
        var boundaries: (before: Date?, after: Date?) {
            let date = { (milliseconds: Double) in Date(timeIntervalSince1970: milliseconds / 1000) }
            return (boundaryBefore.map(date), boundaryAfter.map(date))
        }

        enum CodingKeys: String, CodingKey {
            case report, result, backup, bookkeeping, findings, remaining, stopped
            case boundaryBefore = "boundary_before", boundaryAfter = "boundary_after"
        }
    }

    private struct ApplyQuestion: RustCoreRequest {
        struct Apply: Encodable {
            let reply: Asked, run: String, receipts: [String: SecretaryReadReceipt], findings: [String], comment: String
        }
        let op = "secretary_apply"
        let `private` = PrivateMode.isEnabled
        let apply: Apply
        let utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, apply, utcOffset = "utc_offset" }
    }

    private struct ApplyAnswer: Decodable { let applied: Applied?, refused: String? }

    /// Applies what `check` was asked about. The caller holds the run's lock. A `Failure` is a refusal: nothing
    /// in the library or the workspace was changed.
    /// - Parameters:
    ///   - findings: what others changed in the workspace during the pass. The reply is written, the boundary stays.
    ///   - comment: why the boundary moves, for whoever reads the marks.
    func apply(_ check: ReplyCheck, findings: [String] = [], comment: String, core: RustCore) throws -> Applied {
        let given = Dictionary(uniqueKeysWithValues: zip(selected, receipts)).merging(previewReceipts) { read, _ in read }
        let answer: ApplyAnswer = try core.call(ApplyQuestion(apply: .init(
            reply: check.asked, run: task.id, receipts: given, findings: findings, comment: comment)))
        guard let applied = answer.applied else { throw Failure(answer.refused ?? "The core did not apply the reply.") }
        return applied
    }
}
