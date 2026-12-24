#if os(iOS)
import Foundation
import Observation
import WimmDomain
import WimmInfrastructure

/// Owns the notes tab's page, its disk snapshot and publications made while
/// that snapshot is loading. Views that read the list observe it directly.
@MainActor @Observable
final class RecordingListModel {
    enum Scope: Equatable, Sendable {
        case browse(RecordingFilter)
        case search
    }

    static let pageSize = 300
    private(set) var scope = Scope.browse(.all)
    private(set) var recordings: [Recording] = [] {
        didSet { revision &+= 1 }
    }
    private(set) var revision: UInt64 = 0
    private var directory = DirectorySnapshot()
    var allURLs: [URL] { directory.urls }
    private(set) var isLoading = true
    private(set) var hasMore = false
    private(set) var foundOlderChats = false

    private let read: @Sendable (URL) async -> Recording
    @ObservationIgnored private var limit = pageSize
    @ObservationIgnored private var olderLimit = 50
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var published = Set<String>()
    @ObservationIgnored private var pendingReads: [String: UUID] = [:]
    /// Notes on their way to Trash: a load that still saw their files must not show them.
    @ObservationIgnored private var leaving = Set<String>()
    @ObservationIgnored private var cache: [URL: CachedRow] = [:]
    @ObservationIgnored private(set) var listItemBuilds = 0

    init(read: @escaping @Sendable (URL) async -> Recording = { [reader = RecordingReader()] in
        await reader.read($0)
    }) {
        self.read = read
    }

    /// Imports, sync and trash change folder membership. A FileRepository
    /// listing can be a second old even after a successful write.
    func reload() async {
        await load(refreshDirectory: true)
    }

    func showMore() async {
        guard hasMore, !isLoading else { return }
        switch scope {
        case .browse(.all): limit += Self.pageSize
        case .browse: olderLimit += Self.pageSize
        case .search: return
        }
        await load(refreshDirectory: false)
    }

    func setScope(_ newScope: Scope) async {
        guard scope != newScope else { return }
        scope = newScope
        olderLimit = 50
        if loadTask != nil || allURLs.count > limit {
            await load(refreshDirectory: loadTask != nil)
        }
    }

    /// A single saved or reprocessed note must appear immediately, even
    /// during a slow search. Only the current load needs to remember it.
    func publish(at url: URL) async {
        let id = url.lastPathComponent
        let request = UUID()
        pendingReads[id] = request
        let row = await read(url)
        // A second edit may have finished while the first read was suspended.
        guard pendingReads[id] == request, !leaving.contains(id) else { return }
        pendingReads[id] = nil
        if loadTask != nil { published.insert(row.id) }
        cache[url] = nil
        if let index = recordings.firstIndex(where: { $0.id == row.id }) {
            recordings[index] = row.updating(recordings[index])
        } else {
            let at = recordings.firstIndex { Recording.precedes(row, $0) } ?? recordings.endIndex
            recordings.insert(row, at: at)
        }
        directory.includeIfNew(row)
    }

    /// Shows a deleted note's row no more, before its files have moved.
    func withdraw(_ id: String) {
        leaving.insert(id)
        pendingReads[id] = nil
        if recordings.contains(where: { $0.id == id }) { recordings.removeAll { $0.id == id } }
    }

    /// The move ended, well or not: from here the folder says whether the note is there.
    func reloadAfterMoving(_ id: String) async {
        leaving.remove(id)
        await reload()
    }

    private func load(refreshDirectory: Bool) async {
        loadTask?.cancel()
        published.removeAll()
        isLoading = true
        // Directory listing, deduplication, older-match scanning and stat
        // calls for every cached row all run off the main actor.
        let task = Task.detached(priority: .userInitiated) { [self, directory, scope, limit, olderLimit, cache, read] in
            let snapshot = refreshDirectory ? await DirectorySnapshot.load() : directory
            let urls = snapshot.urls
            guard !Task.isCancelled else { return }
            var shown = Array(urls.prefix(limit))
            var more = shown.count < urls.count
            var chats = false
            switch scope {
            case .search:
                shown = urls
                more = false
            case .browse(let filter) where filter != .all && more:
                let page = filter.olderMatches(in: urls.dropFirst(limit), limit: olderLimit)
                shown += page.urls
                more = page.more
                chats = page.chats
            case .browse: break
            }

            var rows: [Recording] = []
            var fresh: [URL: CachedRow] = [:]
            var builds = 0
            var nextBatch = 50
            for url in shown {
                guard !Task.isCancelled else { return }
                let stamp = RowStamp(url)
                let entry: CachedRow
                if let hit = cache[url], hit.stamp == stamp {
                    entry = hit
                } else {
                    entry = CachedRow(stamp: stamp, row: await read(url))
                    builds += 1
                }
                fresh[url] = entry
                rows.append(entry.row)
                // Geometric batches show the first screen quickly without
                // sorting and diffing the whole list every 50 notes.
                if rows.count == nextBatch && rows.count < shown.count {
                    await apply(rows, complete: false, rebuilt: builds > 0)
                    nextBatch *= 2
                }
            }
            guard !Task.isCancelled else { return }
            // Keep previously searched rows still in the folder.
            if shown.count < urls.count {
                for url in urls where fresh[url] == nil { fresh[url] = cache[url] }
            }
            await finish(rows, snapshot: snapshot, cache: fresh, builds: builds, more: more, chats: chats)
        }
        loadTask = task
        await task.value
    }

    private func finish(_ rows: [Recording], snapshot: DirectorySnapshot, cache: [URL: CachedRow],
                        builds: Int, more: Bool, chats: Bool) {
        guard !Task.isCancelled else { return }
        apply(rows, complete: true, rebuilt: builds > 0)
        self.cache = cache
        directory = snapshot
        if !published.isEmpty {
            for row in recordings where published.contains(row.id) {
                self.cache[row.fileURL] = nil
                directory.includeIfNew(row)
            }
        }
        listItemBuilds += builds
        hasMore = more
        if allURLs.count <= limit || scope == .search { foundOlderChats = false }
        else if chats { foundOlderChats = true }
        published.removeAll()
        loadTask = nil
        isLoading = false
    }

    private func apply(_ rows: [Recording], complete: Bool, rebuilt: Bool) {
        guard !Task.isCancelled else { return }
        if !complete && !rebuilt && !recordings.isEmpty { return }
        var byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for id in leaving { byID[id] = nil }
        for current in recordings where published.contains(current.id) || (!complete && byID[current.id] == nil) {
            byID[current.id] = current
        }
        let sorted = byID.values.sorted(by: Recording.precedes)
        // No revision bump or search refold on an unchanged foreground load.
        if !rebuilt, sorted.count == recordings.count,
           zip(sorted, recordings).allSatisfy({ $0.id == $1.id && $0.timestamp == $1.timestamp }) {
            return
        }
        recordings = sorted
    }
}

/// File name is the SwiftUI identity, including for a note also present
/// in the legacy directory. Keep the IDs for O(1) publication checks.
private struct DirectorySnapshot: Sendable {
    private(set) var urls: [URL] = []
    private var ids = Set<String>()

    static func load() async -> Self {
        var result = Self()
        for url in await FileRepository().recordings(order: .descending) {
            if result.ids.insert(url.lastPathComponent).inserted { result.urls.append(url) }
        }
        return result
    }

    mutating func includeIfNew(_ row: Recording) {
        if ids.insert(row.id).inserted { urls.insert(row.fileURL, at: 0) }
    }
}

private struct CachedRow: Sendable {
    let stamp: RowStamp
    let row: Recording
}

/// A replaced file can have the same size and modification time.
private struct RowStamp: Equatable, Sendable {
    private struct FileStamp: Equatable, Sendable {
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int
        let size: Int64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            size = info.st_size
        }
    }

    private let file: FileStamp?
    private let sidecar: FileStamp?

    init(_ url: URL) {
        file = FileStamp(url)
        sidecar = FileStamp(FileStore.metadataURL(forRecordingURL: url))
    }
}
#endif
