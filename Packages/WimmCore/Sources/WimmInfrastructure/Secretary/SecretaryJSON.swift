import Foundation

/// Records of the secretary that need no other formatting go through here; the others set
/// `.sortedKeys` themselves. A plain `JSONEncoder` puts the keys in another order in every
/// process, so two equal records would differ byte for byte.
public enum SecretaryJSON {
    public static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
