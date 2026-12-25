import Foundation
import os

/// The note files this process is recording into right now. Sync never sends
/// a growing file (it went up cut off, or failed as "Asset File Modified" and
/// stopped the whole upload pass), and launch recovery never closes it.
///
/// In memory only: a crash empties it, which is what recovery needs. Keyed by
/// file name (names are unique in `Recordings/`), so `/private/var` and
/// `/var` forms of one path agree. Insert and remove are one lock each, with
/// no disk access: safe at a capture start.
public enum CaptureInProgress {
    private static let names = OSAllocatedUnfairLock(initialState: Set<String>())

    public static func insert(_ url: URL) {
        let name = url.lastPathComponent
        names.withLock { _ = $0.insert(name) }
    }

    public static func remove(_ url: URL) {
        let name = url.lastPathComponent
        names.withLock { _ = $0.remove(name) }
    }

    public static func contains(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return names.withLock { $0.contains(name) }
    }

    public static func all() -> [String] {
        names.withLock { $0.sorted() }
    }

    public static var isEmpty: Bool {
        names.withLock { $0.isEmpty }
    }
}
