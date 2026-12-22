import Foundation
import WimmDomain

/// Files that are read, changed and written back whole. Only a missing file counts as
/// empty: one that is there but cannot be read or decoded would otherwise be replaced by
/// that emptiness at the next write.
public enum ExistingFile {
    /// Nil only while there is no such file.
    public static func data(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public static func decode<T: Decodable>(_ type: T.Type, at url: URL, decoder: JSONDecoder = JSONDecoder()) throws -> T? {
        try data(at: url).map { try decoder.decode(type, from: $0) }
    }

    /// Renames an unreadable file, so that a new one can be written without losing it.
    @discardableResult
    public static func setAside(_ url: URL) throws -> URL {
        let kept = url.appendingPathExtension("unreadable-\(UUID().uuidString.prefix(8))")
        try FileManager.default.moveItem(at: url, to: kept)
        log("\(url.lastPathComponent) could not be read; kept as \(kept.lastPathComponent)")
        return kept
    }

    /// Writes `value` as JSON; a file there that is not a `T` is set aside first. When that
    /// fails, nothing is written.
    public static func replace<T: Codable>(at url: URL, with value: T) throws {
        do { _ = try decode(T.self, at: url) } catch { try setAside(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
