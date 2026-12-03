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
    /// `full`: the whole-library projection (timeline, note list, links) plus the
    /// HUD slice. `hudOnly` (light Studio): only the HUD slice is ever built; the
    /// library is kept as a sorted (date, file) list read without decoding, and
    /// `entries` and both indexes stay empty.
    enum Projection: Sendable { case full, hudOnly }

    struct Snapshot: Sendable {
        let entries: [StudioLibraryNote]
        let entriesChanged: Bool
        let notesByURLPath: [String: StudioLibraryNote]
        let notesByMetadataName: [String: StudioLibraryNote]
        let recent: [Note]
        let decoded: Int
        let revision: UInt64
        /// A note older than `recent` exists (canceled notes do not count).
        let hasOlder: Bool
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
    nonisolated let projection: Projection
    /// `hudOnly`: every listed note, oldest first by `isOlder` (date, then path).
    private var anchors: [Anchor] = []
    /// `hudOnly`: the notes the last HUD walk resolved (its window and the probe
    /// behind it); nil `note` = canceled.
    private var built: [URL: Built] = [:]

    /// `today`: the day whose notes all stay in the HUD slice; nil for none.
    init(limit: Int, projection: Projection = .full, repository: any FileRepositoryProtocol = FileRepository(),
         metadata: any MetadataRepositoryProtocol = MetadataRepository(),
         transcripts: any TranscriptRepositoryProtocol = TranscriptRepository(),
         today: @escaping @Sendable () -> Date? = { Date() }) {
        self.limit = max(0, limit); self.projection = projection; self.repository = repository
        self.metadata = metadata; self.transcripts = transcripts; self.today = today
    }

    /// nil reconciles discovery and versions (including outside edits/deletes).
    /// Known local changes skip library discovery and decoding of unchanged notes.
    /// `limit` replaces the HUD slice's minimum size (scrolling back grows it).
    func update(changedFiles: Set<URL>? = nil, limit newLimit: Int? = nil,
                preview: (@Sendable (Snapshot) async -> Void)? = nil) async -> Snapshot {
        if let newLimit { limit = max(0, newLimit) }
        if projection == .hudOnly { return await updateHUDOnly(changedFiles: changedFiles) }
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
                        revision: revision,
                        hasOlder: hud.count < entries.count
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
            revision: revision,
            hasOlder: hudCount < ordered.count
        )
    }

    // MARK: - HUD only

    /// A listed note and its `Note.absoluteDate`, known without decoding it.
    /// The path is kept as a string: ~14k listed `URL`s each carried a Foundation
    /// resource cache (~750 B a note); a `URL` is made only for the notes walked.
    private struct Anchor: Sendable {
        let date: Date
        let path: String
        init(date: Date, url: URL) { self.date = date; path = url.path }
        var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    }
    private struct Built: Sendable {
        let version: Version
        let note: Note?
    }

    /// The full projection's order: date, then path.
    private static func isOlder(_ lhs: Anchor, _ rhs: Anchor) -> Bool {
        lhs.date == rhs.date ? lhs.path < rhs.path : lhs.date < rhs.date
    }

    /// `NoteBuilder.build`'s `absoluteDate` (start 0): the date in the file name,
    /// else the file's creation (birth) time, read with one `lstat` the way
    /// `FileManager.attributesOfItem` reads it. nil: the file is gone.
    /// `checkExists` false (a fresh listing) skips the `lstat` for a named file.
    static func noteDate(of file: URL, checkExists: Bool) -> Date? {
        let named = FileStore.recordingDateFromFileName(file)
        if let named, !checkExists { return named }
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return nil }
        if let named { return named }
        let birth = info.st_birthtimespec
        return Date(timeIntervalSinceReferenceDate: TimeInterval(birth.tv_sec)
                    - Date.timeIntervalBetween1970AndReferenceDate
                    + TimeInterval(birth.tv_nsec) / 1_000_000_000.0)
    }

    private func insertionIndex(of anchor: Anchor) -> Int {
        var low = 0, high = anchors.count
        while low < high {
            let mid = (low + high) / 2
            if Self.isOlder(anchors[mid], anchor) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Light Studio: no whole-library arrays or indexes. A reconcile re-lists the
    /// library and dates each file from its name or `stat`; a targeted reload only
    /// moves the changed files in the sorted list. Then only the newest
    /// `HUDNoteWindow` notes are built (unchanged ones are kept), walking further
    /// back past canceled notes, plus one probe for an older note.
    private func updateHUDOnly(changedFiles rawChanged: Set<URL>?) async -> Snapshot {
        let previousCount = anchors.count
        // The listing names files by their real path (`/private/var`, not `/var`);
        // a caller's URL in another form must still find its anchor.
        let changedFiles = rawChanged.map { Set($0.map { StoragePaths.listingForm(of: $0) }) }
        if let changedFiles {
            for file in changedFiles {
                let path = file.path
                if let index = anchors.lastIndex(where: { $0.path == path }) { anchors.remove(at: index) }
                guard let date = Self.noteDate(of: file, checkExists: true) else {
                    built.removeValue(forKey: file)
                    continue
                }
                let anchor = Anchor(date: date, url: file)
                anchors.insert(anchor, at: insertionIndex(of: anchor))
            }
        } else {
            await repository.invalidateCache()
            let files = await repository.recordings(order: .descending, limit: nil)
            // Its one-second cache would keep every listed URL until the next listing.
            await repository.invalidateCache()
            var fresh: [Anchor] = []
            fresh.reserveCapacity(files.count)
            for file in files {
                guard let date = Self.noteDate(of: file, checkExists: false) else { continue }
                fresh.append(Anchor(date: date, url: file))
            }
            fresh.sort(by: Self.isOlder)
            anchors = fresh
        }

        let checkAll = changedFiles == nil
        let changed = changedFiles ?? []
        let start = today().map { Calendar.current.startOfDay(for: $0) }
        func isToday(_ date: Date) -> Bool { start.map { date >= $0 } ?? false }
        var decoded = 0
        var kept: [URL: Built] = [:]
        var gone: Set<URL> = []
        var window: [Note] = []
        // The walk reads its own copy: indexes stay valid across the builds' awaits.
        let list = anchors
        var cursor = list.count // list[cursor...] are resolved
        // A batch assumes no note in it is canceled, so it never reaches past
        // where the one-by-one walk (`HUDNoteWindow.count`) would stop.
        while true {
            var batch: [Anchor] = []
            var assumed = window.count
            var index = cursor - 1
            while index >= 0, assumed < limit || isToday(list[index].date) {
                batch.append(list[index]); assumed += 1; index -= 1
            }
            guard !batch.isEmpty else { break }
            cursor = index + 1
            let results = await resolve(batch, checkAll: checkAll, changed: changed, decoded: &decoded)
            for (anchor, result) in zip(batch, results) {
                guard let result else { gone.insert(anchor.url); continue }
                kept[anchor.url] = result
                if let note = result.note { window.append(note) }
            }
        }
        // The probe: is there an older note (not canceled) behind the window?
        var hasOlder = false
        var index = cursor - 1
        while index >= 0, !hasOlder {
            let anchor = list[index]
            index -= 1
            guard let result = await resolve([anchor], checkAll: checkAll, changed: changed,
                                              decoded: &decoded)[0] else {
                gone.insert(anchor.url); continue
            }
            kept[anchor.url] = result
            hasOlder = result.note != nil
        }
        if !gone.isEmpty {
            let gonePaths = Set(gone.map(\.path))
            anchors.removeAll { gonePaths.contains($0.path) }
        }
        built = kept
        if decoded > 0 || anchors.count != previousCount { revision &+= 1 }
        let recent = window.sorted {
            $0.absoluteDate == $1.absoluteDate ? $0.fileURL.path < $1.fileURL.path : $0.absoluteDate < $1.absoluteDate
        }
        return Snapshot(entries: [], entriesChanged: false, notesByURLPath: [:], notesByMetadataName: [:],
                        recent: recent, decoded: decoded, revision: revision, hasOlder: hasOlder)
    }

    /// One result per anchor, in order; nil: the file is gone. A kept note is
    /// reused without a `stat` unless this is a reconcile or the file changed.
    private func resolve(_ batch: [Anchor], checkAll: Bool, changed: Set<URL>,
                         decoded: inout Int) async -> [Built?] {
        var results = [Built?](repeating: nil, count: batch.count)
        var versions = [Version?](repeating: nil, count: batch.count)
        var pending: [Int] = []
        for (slot, anchor) in batch.enumerated() {
            let file = anchor.url
            if let cached = built[file], !checkAll, !changed.contains(file) {
                results[slot] = cached
                continue
            }
            let version = Version(file)
            guard version.primary != nil else { continue }
            if let cached = built[file], cached.version == version {
                results[slot] = cached
            } else {
                versions[slot] = version
                pending.append(slot)
            }
        }
        guard !pending.isEmpty else { return results }
        let metaRepo = metadata
        let transcriptRepo = transcripts
        var count = 0
        await withTaskGroup(of: (Int, Note).self) { group in
            var iterator = pending.makeIterator()
            func enqueue() {
                guard let slot = iterator.next() else { return }
                let file = batch[slot].url
                group.addTask {
                    // No directory index: listing a 40k-name folder to look up one
                    // screenshot per note costs more than asking the disk.
                    let note = await NoteBuilder.build(file: file, index: 0, metaRepo: metaRepo,
                                                       transcriptRepo: transcriptRepo, directoryIndex: nil,
                                                       includeSearchMetadata: false)
                    return (slot, note)
                }
            }
            for _ in 0..<min(16, pending.count) { enqueue() }
            while let (slot, note) = await group.next() {
                count += 1
                if let version = versions[slot] {
                    results[slot] = Built(version: version, note: note.isCanceled ? nil : note)
                }
                enqueue()
            }
        }
        decoded += count
        return results
    }
}
