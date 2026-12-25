import Foundation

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
