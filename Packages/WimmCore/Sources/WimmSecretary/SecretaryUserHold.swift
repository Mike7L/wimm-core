import Foundation
import WimmDomain
import WimmInfrastructure

/// An explicit user hold on exact sources (`user_exclusion`), set by Wimm so
/// no agent script edits the registry. Preparation reports a held source in
/// `held_sources` and never reads or acknowledges it (`SecretaryPacket`).
///
/// Only existing registry rows are held: the row whose `path` is the note's
/// sidecar. Its `note_file` becomes the named file (with `media_file_history`),
/// because a hold matches by the exact media file. Status, reading evidence
/// and other flags (`wimm_unindexed`) are not touched; releasing the hold is a
/// separate, explicit user decision. Dry run unless `apply`.
public enum SecretaryUserHold {
    /// `src/holds.rs` in the Rust core says what each one does to the registry.
    public enum Action: String, Encodable, Sendable {
        case hold, release
        /// Corrects the closing reason of a settled row.
        case reason
        /// Takes back the hold run `run`.
        case undo
        /// Only names the files that `run` held, as the registry names them now.
        case held
    }

    public struct Report: Decodable, Sendable {
        public let run: String
        public let applied: Bool
        /// source id → file
        public let held: [String: String]
        /// There is nothing to change.
        public let already: [String]
        public let missing: [String]
        public let ambiguous: [String]
        /// The rows as they were, from the workspace's folder on.
        public let backup: String?
    }

    private struct Question: RustCoreRequest {
        let op = "secretary_hold", `private` = PrivateMode.isEnabled
        let document: String, action: Action, files: [String], reason: String, run: String?, apply: Bool, utcOffset: Int
        enum CodingKeys: String, CodingKey { case op, `private`, document, action, files, reason, run, apply, utcOffset = "utc_offset" }
    }

    private struct Answer: Decodable { let report: Report?, refused: String? }

    /// Dry run unless `apply`. A release also moves the pass boundary in the core's library back to the released notes.
    public static func perform(_ action: Action, document: URL, files: [String] = [], reason: String = "", run: String? = nil,
                               apply: Bool = false, core: RustCore) throws -> Report {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let answer: Answer = try core.call(Question(document: document.path, action: action, files: files, reason: reason, run: run,
                                                    apply: apply, utcOffset: TimeZone.current.secondsFromGMT()))
        guard let report = answer.report else { throw SecretaryCore.Failure.refused(answer.refused ?? "The core gave no report.") }
        return report
    }
}
