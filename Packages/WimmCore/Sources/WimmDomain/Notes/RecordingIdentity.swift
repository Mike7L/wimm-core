import Foundation

/// Stable identity allocated before a recording starts.
///
/// The filename is a human-readable label. `id` is the durable identity used by
/// metadata and sync; only a short prefix is included in the normal filename.
public struct RecordingIdentity: Codable, Hashable, Sendable {
    public static let metadataKey = "recordingId"
    public static let createdAtMetadataKey = "createdAt"
    public static let fileExtensionMetadataKey = "fileExtension"

    public let id: UUID
    public let createdAt: Date

    public init(id: UUID = UUID(), createdAt: Date = Date()) {
        self.id = id
        self.createdAt = createdAt
    }

    public var compactID: String {
        id.uuidString.replacingOccurrences(of: "-", with: "").uppercased()
    }

    public var shortID: String {
        String(compactID.prefix(8))
    }

    /// The stamp carries seconds on purpose: `FileRepository` orders the
    /// library by filename and treats that order as chronological. Truncated to
    /// the minute, everything captured inside the same minute fell back to
    /// sorting by the random id suffix — a shorter name bought at the price of
    /// putting notes in the wrong order.
    public func fileName(
        extension fileExtension: String = "m4a",
        idLength: Int = 8,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        let length = min(max(idLength, 8), compactID.count)
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let base = "Wimm_\(formatter.string(from: createdAt))_\(compactID.prefix(length))"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// Legacy iPhone files used a UTC timestamp with colons. Limit the mapping
    /// to that recorder's exact prefix and timestamp, leaving suffixes intact.
    public static func portableLegacyFileName(_ name: String) -> String {
        remapLegacyTimestamp(in: name, pattern: legacyTimestamp) {
            $0.replacingOccurrences(of: ":", with: "-")
        }
    }

    /// The path-based note ID predates the rename and is used by existing citations.
    static func canonicalLegacyNotePath(_ path: String) -> String {
        guard let name = recordingFileName(in: path) else { return path }
        let legacy = remapLegacyTimestamp(in: name, pattern: portableTimestamp) { stamp in
            let time = stamp.dropFirst(11).dropLast()
            return stamp.prefix(11) + time.replacingOccurrences(of: "-", with: ":") + "Z"
        }
        return "Recordings/" + legacy
    }

    static func recordingFileName(in path: String) -> String? {
        guard path.hasPrefix("Recordings/recording_") else { return nil }
        let name = path.dropFirst("Recordings/".count)
        return name.contains("/") ? nil : String(name)
    }

    private static let legacyTimestamp = try! NSRegularExpression(
        pattern: #"^recording_\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z(?=[._]|$)"#
    )
    private static let portableTimestamp = try! NSRegularExpression(
        pattern: #"^recording_\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}Z(?=[._]|$)"#
    )

    private static func remapLegacyTimestamp(
        in name: String,
        pattern: NSRegularExpression,
        replace: (String) -> String
    ) -> String {
        guard name.hasPrefix("recording_"),
              let match = pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let range = Range(match.range, in: name) else { return name }
        let prefix = "recording_"
        let stamp = String(name[range].dropFirst(prefix.count))
        return prefix + replace(stamp) + name[range.upperBound...]
    }

    /// Seeds the adjacent sidecar before capture begins. Later metadata writes
    /// merge with this payload, so the full identity survives recording,
    /// transcription, and CloudKit enqueueing.
    public func persist(for recordingURL: URL) {
        FileStore.upsertMetadata(
            for: recordingURL,
            updates: [
                Self.metadataKey: id.uuidString,
                Self.createdAtMetadataKey: ISO8601.string(from: createdAt),
            ]
        )
    }
}
