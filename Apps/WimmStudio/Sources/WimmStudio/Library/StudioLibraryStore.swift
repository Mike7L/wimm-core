import Foundation
import Darwin
import WimmDomain
import WimmInfrastructure

/// The timeline needs no transcript, attachment text or searchable sidecar JSON.
struct StudioLibraryNote: Identifiable, Equatable, Sendable {
    let id: UUID
    let fileURL: URL
    let metadataURL: URL?
    let absoluteDate: Date
    /// `StudioNoteLabel.title`, the same label the HUD shows.
    let studioTitle: String
    let kind: StudioTimeline.Kind
    let contentKind: NoteContent.Kind
    let minutes: Double

    init(_ note: Note) {
        id = note.id; fileURL = note.fileURL; metadataURL = note.metadataURL
        absoluteDate = note.absoluteDate
        studioTitle = String(note.studioTitle.prefix(200))
        kind = StudioTimeline.Kind.classify(note)
        contentKind = note.contentKind
        minutes = StudioTimeline.minutes(of: note, kind: kind)
    }
}

/// How many of the newest notes the HUD keeps in full: every note made today,
/// and at least `minimum` (the last 30, plus what scrolling asked for).
enum HUDNoteWindow {
    static let page = 30

    /// `ordered`: oldest first. `today` nil counts no day at all.
    static func count(_ ordered: [StudioLibraryNote], minimum: Int, today: Date?,
                      calendar: Calendar = .current) -> Int {
        var todays = 0
        if let today {
            let start = calendar.startOfDay(for: today)
            for note in ordered.reversed() {
                guard note.absoluteDate >= start else { break }
                todays += 1
            }
        }
        return min(ordered.count, max(minimum, todays))
    }
}

/// One serialized owner, called by RecentNotes' coalescing drain. Unchanged files
/// retain their small projections; only the newest HUD slice retains full Notes.
actor StudioLibraryStore {
    struct Snapshot: Sendable {
        let entries: [StudioLibraryNote]
        let entriesChanged: Bool
        let notesByURLPath: [String: StudioLibraryNote]
        let notesByMetadataName: [String: StudioLibraryNote]
        let recent: [Note]
        let decoded: Int
        let revision: UInt64
    }
    private struct Stamp: Equatable, Sendable {
        let seconds: Int, nanos: Int, size: Int64, inode: UInt64
        init(_ info: stat) {
            seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
            size = info.st_size; inode = UInt64(info.st_ino)
        }
        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            self.init(info)
        }
    }
    /// Compact paths/stamps acquired once, without thousands of Foundation URL resource caches.
    private struct DirectorySnapshot {
        var stamps: [String: Stamp] = [:]
        var names: [URL: [String]] = [:]
        init(_ directories: Set<URL>) {
            for directory in directories {
                guard let stream = opendir(directory.path) else { continue }
                defer { closedir(stream) }
                let fd = dirfd(stream), prefix = directory.path + "/"
                var listing: [String] = []
                while let entry = readdir(stream) {
                    let name = withUnsafePointer(to: entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                    }
                    guard !name.hasPrefix(".") else { continue }
                    listing.append(name)
                    var info = stat()
                    if fstatat(fd, name, &info, 0) == 0 { stamps[prefix + name] = Stamp(info) }
                }
                names[directory] = listing
            }
        }
        func metadata(_ file: URL) -> URL {
            let base = file.deletingPathExtension().lastPathComponent
            let primary = file.deletingLastPathComponent().appendingPathComponent(base + ".meta.json")
            let legacy = file.deletingLastPathComponent().appendingPathComponent(base + ".metadata.json")
            return stamps[primary.path] != nil || stamps[legacy.path] == nil ? primary : legacy
        }
    }
    private struct Version: Equatable, Sendable {
        let primary: Stamp?, sidecar: Stamp?, legacy: Stamp?
        init(_ url: URL, snapshot: DirectorySnapshot? = nil) {
            if let snapshot {
                primary = snapshot.stamps[url.path]
                sidecar = snapshot.stamps[snapshot.metadata(url).path]
                legacy = snapshot.stamps[snapshot.metadata(FileStore.miniURL(forRecordingURL: url)).path]
            } else {
                primary = Stamp(url)
                sidecar = Stamp(FileStore.metadataURL(forRecordingURL: url))
                legacy = Stamp(FileStore.metadataURL(forRecordingURL: FileStore.miniURL(forRecordingURL: url)))
            }
        }
    }
    private struct Item: Sendable {
        let version: Version
        let entry: StudioLibraryNote?
    }
    private let repository: any FileRepositoryProtocol
    private let metadata: any MetadataRepositoryProtocol
    private let transcripts: any TranscriptRepositoryProtocol
    private var items: [URL: Item] = [:]
    private var hud: [URL: Note] = [:]
    private var lastEntries: [StudioLibraryNote] = []
    private var lastNotesByURLPath: [String: StudioLibraryNote] = [:]
    private var lastNotesByMetadataName: [String: StudioLibraryNote] = [:]
    private var revision: UInt64 = 0
    private var limit: Int
    private let today: @Sendable () -> Date?

    /// `today`: the day whose notes all stay in the HUD slice; nil for none.
    init(limit: Int, repository: any FileRepositoryProtocol = FileRepository(),
         metadata: any MetadataRepositoryProtocol = MetadataRepository(),
         transcripts: any TranscriptRepositoryProtocol = TranscriptRepository(),
         today: @escaping @Sendable () -> Date? = { Date() }) {
        self.limit = max(0, limit); self.repository = repository
        self.metadata = metadata; self.transcripts = transcripts; self.today = today
    }

    /// nil reconciles discovery and versions (including outside edits/deletes).
    /// Known local changes skip library discovery and decoding of unchanged notes.
    /// `limit` replaces the HUD slice's minimum size (scrolling back grows it).
    func update(changedFiles: Set<URL>? = nil, limit newLimit: Int? = nil,
                preview: (@Sendable (Snapshot) async -> Void)? = nil) async -> Snapshot {
        if let newLimit { limit = max(0, newLimit) }
        let firstLoad = items.isEmpty
        let previousCount = items.count
        var candidates: [URL]
        let snapshot: DirectorySnapshot?
        let index: RecordingsDirectoryIndex
        if let changedFiles {
            candidates = Array(changedFiles)
            snapshot = nil
            let directories = Array(Set(candidates.map { $0.deletingLastPathComponent() }))
            index = RecordingsDirectoryIndex(directories: directories)
        } else {
            await repository.invalidateCache()
            candidates = await repository.recordings(order: .descending, limit: nil)
            let directories = Set(candidates.map { $0.deletingLastPathComponent() })
            let snap = DirectorySnapshot(directories)
            snapshot = snap
            index = RecordingsDirectoryIndex(directoryFilenames: snap.names)
            let existing = Set(candidates)
            items = items.filter { existing.contains($0.key) }
            hud = hud.filter { existing.contains($0.key) }
        }
        let versions = Dictionary(uniqueKeysWithValues: candidates.map { ($0, Version($0, snapshot: snapshot)) })
        let changed = candidates.filter { items[$0]?.version != versions[$0] }
        var decoded = 0
        let metaRepo = metadata
        let transcriptRepo = transcripts
        let dirIndex = index
        func isOlder(_ lhs: StudioLibraryNote, _ rhs: StudioLibraryNote) -> Bool {
            lhs.absoluteDate == rhs.absoluteDate ? lhs.fileURL.path < rhs.fileURL.path : lhs.absoluteDate < rhs.absoluteDate
        }
        var newestChanged: [StudioLibraryNote] = []
        await withTaskGroup(of: (URL, Note).self) { group in
            var iterator = changed.makeIterator()
            func enqueue() {
                guard let file = iterator.next() else { return }
                group.addTask {
                    let note = await NoteBuilder.build(file: file, index: 0, metaRepo: metaRepo,
                                                       transcriptRepo: transcriptRepo, directoryIndex: dirIndex,
                                                       includeSearchMetadata: false)
                    return (file, note)
                }
            }
            for _ in 0..<min(16, changed.count) { enqueue() }
            while let (file, note) = await group.next() {
                decoded += 1
                let entry = note.isCanceled ? nil : StudioLibraryNote(note)
                if let ver = versions[file] {
                    items[file] = Item(version: ver, entry: entry)
                }
                hud.removeValue(forKey: file)
                // Keep the newest changed notes by the same order as the final HUD.
                if let entry, limit > 0,
                   newestChanged.count < limit || isOlder(newestChanged[0], entry) {
                    let index = newestChanged.firstIndex { isOlder(entry, $0) } ?? newestChanged.endIndex
                    newestChanged.insert(entry, at: index)
                    hud[file] = note
                    if newestChanged.count > limit {
                        hud.removeValue(forKey: newestChanged.removeFirst().fileURL)
                    }
                }
                if firstLoad, decoded == limit, let preview {
                    let entries = items.values.compactMap(\.entry).sorted { $0.absoluteDate < $1.absoluteDate }
                    await preview(Snapshot(
                        entries: entries,
                        entriesChanged: true,
                        notesByURLPath: StudioNoteLink.index(entries),
                        notesByMetadataName: StudioNoteLink.indexByMetadataName(entries),
                        recent: entries.compactMap { hud[$0.fileURL] },
                        decoded: decoded,
                        revision: revision
                    ))
                }
                enqueue()
            }
        }
        for file in candidates where !FileManager.default.fileExists(atPath: file.path) {
            items.removeValue(forKey: file)
            hud.removeValue(forKey: file)
        }
        let ordered = items.values.compactMap(\.entry).sorted(by: isOlder)
        let hudCount = HUDNoteWindow.count(ordered, minimum: limit, today: today())
        let wanted = Set(ordered.suffix(hudCount).map(\.fileURL))
        hud = hud.filter { wanted.contains($0.key) }
        // A deletion/cancellation, a busy day or a larger limit can promote a
        // previously non-HUD entry.
        let missing = wanted.filter { hud[$0] == nil }
        await withTaskGroup(of: (URL, Note).self) { group in
            var iterator = missing.makeIterator()
            func enqueue() {
                guard let file = iterator.next() else { return }
                group.addTask {
                    let note = await NoteBuilder.build(file: file, index: 0, metaRepo: metaRepo,
                                                       transcriptRepo: transcriptRepo, directoryIndex: dirIndex,
                                                       includeSearchMetadata: false)
                    return (file, note)
                }
            }
            for _ in 0..<min(16, missing.count) { enqueue() }
            while let (file, note) = await group.next() {
                decoded += 1
                if !note.isCanceled { hud[file] = note }
                enqueue()
            }
        }
        if decoded > 0 || items.count != previousCount { revision &+= 1 }
        let entriesChanged = ordered != lastEntries
        if entriesChanged {
            lastEntries = ordered
            lastNotesByURLPath = StudioNoteLink.index(ordered)
            lastNotesByMetadataName = StudioNoteLink.indexByMetadataName(ordered)
        }
        return Snapshot(
            entries: ordered,
            entriesChanged: entriesChanged,
            notesByURLPath: lastNotesByURLPath,
            notesByMetadataName: lastNotesByMetadataName,
            recent: ordered.suffix(hudCount).compactMap { hud[$0.fileURL] },
            decoded: decoded,
            revision: revision
        )
    }
}
