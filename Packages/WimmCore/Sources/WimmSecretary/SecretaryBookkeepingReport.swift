import Foundation
import WimmDomain
import WimmInfrastructure

/// Wimm's own audit of bookkeeping; independent of result.checks from the model.
public struct SecretaryBookkeepingReport: Codable, Sendable, Equatable {
    public var requested = 0
    public var stored = 0
    public var storedSources: [String]? = nil
    public var registryUpdated: Int?
    public var referencesAdded: Int?
    public var registryBackup: String?
    public var removedSources: [String]?
    public var remappedSources: [String]?
    public var findings: [String] = []
}

extension SecretaryBookkeepingReport {
    private struct Reconcile: RustCoreRequest {
        let op = "secretary_reconcile", `private` = PrivateMode.isEnabled
        let document: String, apply: Bool, relink: [String], utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, document, apply, relink, utcOffset = "utc_offset" }
    }

    private struct Reconciled: Decodable { let bookkeeping: SecretaryBookkeepingReport?, refused: String? }

    /// Repairs that need no model: notes proven deleted, renamed media files, missing links (`src/reconcile.rs` in the Rust core).
    /// `relink` names hidden sources to bind to the visible note that owns their sidecar. Dry run unless `apply`.
    public static func reconcile(document: URL, apply: Bool = false, relink: [String] = [], core: RustCore) throws -> SecretaryBookkeepingReport {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let answer: Reconciled = try core.call(Reconcile(document: document.path, apply: apply, relink: relink))
        guard let report = answer.bookkeeping else { throw SecretaryCore.Failure.refused(answer.refused ?? "The core gave no report.") }
        return report
    }
}
