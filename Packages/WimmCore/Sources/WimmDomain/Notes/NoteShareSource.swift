import Foundation

/// Where an item shared into Wimm from another app came from, and when the
/// original was made. Stored in the `.meta.json` sidecar under "shareSource":
///
///     {"app": "Voice Memos", "url": "https://…", "fileName": "Kitchen.m4a",
///      "title": "…", "date": "2026-10-12T08:31:00Z", "dateBasis": "embedded",
///      "sharedAt": "2026-10-19T10:02:11Z"}
///
/// Every field is optional. `date` is the original's date, never the import
/// time: `dateBasis` says whether it was read from the file's own metadata
/// ("embedded": audio creation date, EXIF, PDF info) or from its file-system
/// dates ("file"). The note's own timestamp stays the import time — this is
/// shown, it does not reorder the journal.
public struct NoteShareSource: Equatable, Sendable {
    public static let metadataKey = "shareSource"

    /// The share extension drops `<file>.share.json` beside each inbox file, and
    /// Rust makes the source of it (`share_source` in `share_import.rs`).
    public static let inboxSidecarSuffix = ".share.json"

    public enum DateBasis: String, Sendable {
        case embedded
        case file
    }

    public var app: String?
    public var url: URL?
    public var fileName: String?
    public var title: String?
    public var date: Date?
    public var dateBasis: DateBasis?
    public var sharedAt: Date?

    public init(
        app: String? = nil,
        url: URL? = nil,
        fileName: String? = nil,
        title: String? = nil,
        date: Date? = nil,
        dateBasis: DateBasis? = nil,
        sharedAt: Date? = nil
    ) {
        self.app = app
        self.url = url
        self.fileName = fileName
        self.title = title
        self.date = date
        self.dateBasis = dateBasis
        self.sharedAt = sharedAt
    }

    public init?(metadata: [String: Any]) {
        guard let dict = metadata[Self.metadataKey] as? [String: Any] else { return nil }
        self.init(
            app: Self.nonEmpty(dict["app"]),
            url: (dict["url"] as? String).flatMap(URL.init(string:)),
            fileName: Self.nonEmpty(dict["fileName"]),
            title: Self.nonEmpty(dict["title"]),
            date: Self.date(dict["date"]),
            dateBasis: (dict["dateBasis"] as? String).flatMap(DateBasis.init(rawValue:)),
            sharedAt: Self.date(dict["sharedAt"])
        )
    }

    /// One line for "where from": the app, the link's site, or the original
    /// file name, joined when there are several ("Safari · example.com").
    public var displayString: String? {
        var parts: [String] = []
        if let app { parts.append(app) }
        if let host = url?.host {
            parts.append(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        } else if let fileName, app == nil {
            parts.append(fileName)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else { return nil }
        return string
    }

    private static func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        return ISO8601.parseEither(string)
    }
}
