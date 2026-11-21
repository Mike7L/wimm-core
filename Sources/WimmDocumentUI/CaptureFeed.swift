import Foundation

/// A photo or scan added on the recording screen: its own note, placed in the
/// screen's feed only by the time it was added.
public struct CaptureFeedMedia: Identifiable, Hashable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let addedAt: Date

    public init(url: URL, addedAt: Date) {
        self.url = url
        self.addedAt = addedAt
    }

    public var isDocument: Bool { url.pathExtension.lowercased() == "pdf" }
}

/// Photos and scans with no other entry between them: one row. Only display;
/// each item stays its own note.
public struct CaptureFeedGroup: Identifiable, Hashable, Sendable {
    /// A row shows at most this many tiles; a longer run shows one less and "+N".
    public static let rowCapacity = 4

    public let items: [CaptureFeedMedia]
    public var id: URL { items[0].url }

    /// `items` is never empty.
    public init(items: [CaptureFeedMedia]) {
        precondition(!items.isEmpty)
        self.items = items
    }
    public var time: Date { items[0].addedAt }

    public var shown: [CaptureFeedMedia] {
        items.count <= Self.rowCapacity ? items : Array(items.prefix(Self.rowCapacity - 1))
    }

    /// The number on the "+N" tile, 0 when everything fits.
    public var hiddenCount: Int { items.count - shown.count }
}

/// One live-text segment that is already a saved note.
public struct CaptureFeedSegment: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let time: Date
    public let text: String

    public init(id: UUID, time: Date, text: String) {
        self.id = id
        self.time = time
        self.text = text
    }
}

public enum CaptureFeedEntry: Identifiable, Hashable, Sendable {
    case text(CaptureFeedSegment)
    case media(CaptureFeedGroup)

    public var id: String {
        switch self {
        case .text(let segment): "t-\(segment.id.uuidString)"
        case .media(let group): "m-\(group.id.absoluteString)"
        }
    }
}

/// The recording screen's feed: saved segments and added media by time.
/// The running segment is not part of it; the screen always shows it last.
public enum CaptureFeed {
    public static func entries(segments: [CaptureFeedSegment], media: [CaptureFeedMedia]) -> [CaptureFeedEntry] {
        enum Item { case text(CaptureFeedSegment), media(CaptureFeedMedia) }
        // A segment's time is its start; media added during it come after it.
        let items: [(Date, Int, Item)] =
            segments.enumerated().map { ($1.time, $0, .text($1)) }
            + media.enumerated().map { ($1.addedAt, segments.count + $0, .media($1)) }
        let ordered = items.sorted { ($0.0, $0.1) < ($1.0, $1.1) }

        var entries: [CaptureFeedEntry] = []
        var run: [CaptureFeedMedia] = []
        func closeRun() {
            if !run.isEmpty { entries.append(.media(CaptureFeedGroup(items: run))) }
            run = []
        }
        for (_, _, item) in ordered {
            switch item {
            case .text(let segment):
                closeRun()
                entries.append(.text(segment))
            case .media(let media):
                run.append(media)
            }
        }
        closeRun()
        return entries
    }
}
