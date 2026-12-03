import Foundation

/// Named files packed into one compressed blob: the secretary workspace on its way
/// between the Mac and the phone. The same files always give the same bytes, so the
/// archive's hash tells whether anything changed.
public enum SecretaryArchive {
    private static let magic = Data("WSA1".utf8)
    /// More than any workspace holds; a blob that claims more is not unpacked.
    static let maxBytes = 512_000_000

    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    public static func pack(_ files: [String: Data]) throws -> Data {
        let paths = files.keys.sorted()
        for path in paths { try check(path) }
        let header = try JSONSerialization.data(
            withJSONObject: paths.map { ["path": $0, "size": files[$0]!.count] as [String: Any] }, options: [.sortedKeys])
        var raw = magic
        var length = UInt32(header.count).bigEndian
        withUnsafeBytes(of: &length) { raw.append(contentsOf: $0) }
        raw.append(header)
        for path in paths { raw.append(files[path]!) }
        return try (raw as NSData).compressed(using: .zlib) as Data
    }

    public static func unpack(_ data: Data) throws -> [String: Data] {
        guard let raw = try? (data as NSData).decompressed(using: .zlib) as Data, raw.count <= maxBytes,
              raw.count >= magic.count + 4, raw.prefix(magic.count) == magic else {
            throw Failure("Not a secretary workspace archive.")
        }
        let start = raw.startIndex + magic.count
        let length = raw[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
        let bodies = start + 4 + length
        guard length >= 2, bodies <= raw.endIndex,
              let entries = try? JSONSerialization.jsonObject(with: raw[start + 4..<bodies]) as? [[String: Any]] else {
            throw Failure("Secretary workspace archive has no file list.")
        }
        var files: [String: Data] = [:], offset = bodies
        for entry in entries {
            guard let path = entry["path"] as? String, let size = entry["size"] as? Int, size >= 0,
                  size <= raw.endIndex - offset, files[path] == nil else {
                throw Failure("Secretary workspace archive is damaged.")
            }
            try check(path)
            files[path] = Data(raw[offset..<offset + size])
            offset += size
        }
        guard offset == raw.endIndex else { throw Failure("Secretary workspace archive is damaged.") }
        return files
    }

    /// Plain relative names only: an archive never names a place outside its folder.
    private static func check(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.count <= 300, !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
            throw Failure("Secretary workspace archive names an invalid path.")
        }
    }
}
