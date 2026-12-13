import Foundation
import Darwin
import WimmDomain
import WimmInfrastructure

/// How many of the newest notes the HUD keeps in full: every note made today,
/// and at least `minimum` (the last 30, plus what scrolling asked for).
struct HUDNoteWindow {
    static let page = 30
    private let minimum: Int
    private let start: Date?

    init(minimum: Int, today: Date?, calendar: Calendar = .current) {
        self.minimum = minimum
        start = today.map { calendar.startOfDay(for: $0) }
    }

    /// The light projection counts only notes that survived cancellation.
    func needs(_ date: Date, after newer: Int) -> Bool {
        newer < minimum || (start.map { date >= $0 } ?? false)
    }

    /// Oldest first, with canceled notes already removed.
    func count<Element>(_ ordered: [Element], date: (Element) -> Date) -> Int {
        var count = 0
        for item in ordered.reversed() {
            guard needs(date(item), after: count) else { break }
            count += 1
        }
        return count
    }
}

/// One owner whose updates run one at a time, in the order asked (`turn`).
/// Unchanged files retain their small projections; only the newest HUD slice
/// retains full Notes.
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
        /// Changed notes a reconcile left for `buildMore`; 0: the projection is whole.
        let unbuilt: Int
    }
    private struct Stamp: Sendable {
        let seconds: Int, nanos: Int, size: Int64, inode: UInt64, born: Int
        init(_ info: stat) {
            seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
            size = info.st_size; inode = UInt64(info.st_ino); born = info.st_birthtimespec.tv_sec
        }
        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.init(info)
        }
    }
    /// A note's stamps and how much a build of it reads (file plus sidecar).
    private struct Reading {
        let stamps: StudioNoteStamps
        let bytes: Int64
        init(primary: Stamp, sidecar: Stamp?, legacy: Stamp?) {
            var low: UInt64 = 0xcbf2_9ce4_8422_2325, high: UInt64 = 0x9e37_79b9_7f4a_7c15
            // Each step is one-to-one in `word`: a single changed field always shows.
            func mix(_ word: UInt64) {
                low = (low ^ word) &* 0x0000_0100_0000_01b3
                high = (high &+ word) &* 0xff51_afd7_ed55_8ccd
                high ^= high >> 33
            }
            for stamp in [primary, sidecar, legacy] {
                guard let stamp else { mix(0); continue }
                mix(1)
                mix(UInt64(bitPattern: Int64(stamp.seconds))); mix(UInt64(bitPattern: Int64(stamp.nanos)))
                mix(UInt64(bitPattern: stamp.size)); mix(stamp.inode)
                mix(UInt64(bitPattern: Int64(stamp.born)))
            }
            stamps = StudioNoteStamps(low: low, high: high)
            bytes = primary.size + (sidecar?.size ?? 0)
        }
        /// Asked of the disk; nil: the file is gone.
        init?(path: String) {
            guard let primary = Stamp(path: path) else { return nil }
            let base = StudioNotePath.withoutExtension(path)
            self.init(primary: primary,
                      sidecar: Stamp(path: base + ".meta.json") ?? Stamp(path: base + ".metadata.json"),
                      legacy: Stamp(path: base + "_mini.meta.json") ?? Stamp(path: base + "_mini.metadata.json"))
        }
    }
    /// Names and stamps of whole folders, read once with `readdir`/`fstatat`:
    /// no `URL`, and no `stat` of its own for each of a note's three files.
    private struct DirectorySnapshot {
        private var folders: [String: [String: Stamp]] = [:]
        init(_ directories: Set<String>) {
            for directory in directories {
                guard let stream = opendir(directory) else { continue }
                defer { closedir(stream) }
                let fd = dirfd(stream)
                var stamps: [String: Stamp] = [:]
                while let entry = readdir(stream) {
                    let name = withUnsafePointer(to: entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                    }
                    guard !name.hasPrefix(".") else { continue }
                    var info = stat()
                    if fstatat(fd, name, &info, 0) == 0 { stamps[name] = Stamp(info) }
                }
                folders[directory] = stamps
            }
        }
        /// nil: the file is not there.
        func reading(of path: String) -> Reading? {
            let name = StudioNotePath.name(of: path)
            guard let folder = folders[StudioNotePath.directory(of: path)], let primary = folder[name] else { return nil }
            let base = StudioNotePath.withoutExtension(name)
            return Reading(primary: primary,
                           sidecar: folder[base + ".meta.json"] ?? folder[base + ".metadata.json"],
                           legacy: folder[base + "_mini.meta.json"] ?? folder[base + "_mini.metadata.json"])
        }
        var index: RecordingsDirectoryIndex {
            var names: [URL: [String]] = [:]
            for (directory, stamps) in folders {
                names[URL(fileURLWithPath: directory, isDirectory: true)] = Array(stamps.keys)
            }
            return RecordingsDirectoryIndex(directoryFilenames: names)
        }
    }
    /// The library folders as one `stat` each sees them: a file made, removed,
    /// renamed or replaced by an atomic write moves the folder's modification
    /// time or its entry count. A file rewritten in place moves neither.
    private struct FolderStamp: Equatable, Sendable {
        let seconds: Int, nanos: Int, entries: UInt64, size: Int64, inode: UInt64
        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
            entries = UInt64(info.st_nlink); size = info.st_size; inode = UInt64(info.st_ino)
        }
    }
    private struct Item: Sendable {
        let stamps: StudioNoteStamps
        /// nil: canceled.
        let entry: StudioLibraryNote?
    }
    private struct Before {
        let entry: StudioLibraryNote?
    }
    /// What the running update has done so far (`turn`: one at a time).
    private struct Pass {
        /// The stamps read for each file being built.
        var readings: [String: StudioNoteStamps] = [:]
        /// Each touched file's entry as it was before this update (nil: none).
        var before: [String: Before] = [:]
        /// `lastEntries` no longer holds what `items` does, beyond `before`.
        var resort = false
        /// The newest changed notes, by the same order as the final HUD.
        var newest: [StudioLibraryNote] = []
        /// Files whose built note stays in the HUD slice whatever `newest` says.
        var keep: Set<String> = []
        /// A built note may join the HUD slice (false: the slice was chosen before).
        var holdsNewest = true
        var decoded = 0
        var entriesChanged = false
    }
    /// More changed notes than this re-sort the list instead of moving each.
    private static let patchLimit = 128
    /// Steps hand the whole list and indexes over after this many builds (and
    /// at the last step); between, only the HUD slice.
    private static let handOverBuilds = 2048
    /// A build that reads this much runs alone: one large sidecar parsed costs
    /// tens of MB while it is in memory.
    private static let largeBuildBytes: Int64 = 1_000_000
    /// How long `libraryMoved` may answer "no" after a reconcile. A file
    /// rewritten in place by another process is seen by then at the latest.
    static let gateMaxAge: TimeInterval = 30 * 60
    /// The cache is rewritten after this many changed notes (and after the
    /// first reconcile): a launch then builds at most these again. While a
    /// backlog is built, only after `backlogCacheWriteThreshold`.
    private static let cacheWriteThreshold = 64
    private static let backlogCacheWriteThreshold = 1024

    private let repository: any FileRepositoryProtocol
    private let metadata: any MetadataRepositoryProtocol
    private let transcripts: any TranscriptRepositoryProtocol
    private let cache: StudioLibraryCache?
    private let watching: [URL]?
    private let bulkPriority: TaskPriority?
    /// By file path.
    private var items: [String: Item] = [:]
    private var hud: [String: Note] = [:]
    /// Every listed note, oldest first by `isOlder` (date, then path).
    private var lastEntries: [StudioLibraryNote] = []
    private var lastNotesByURLPath: [String: StudioLibraryNote] = [:]
    private var lastNotesByMetadataName: [String: StudioLibraryNote] = [:]
    /// The indexes were left behind `lastEntries` (a preview does not wait for them).
    private var indexesStale = false
    private var pass = Pass()
    private var backlog: StudioBuildQueue?
    private var builtSinceHandOver = 0
    /// A step changed the projection without handing it over (nor its revision).
    private var heldBack = false
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var hasReconciled = false
    private var gate: [FolderStamp?]?
    private var reconciledAt: Date?
    private var unsavedChanges = 0
    private var cacheWrite: Task<Void, Never>?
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
    /// `cache`: where the full projection is kept between launches; nil builds
    /// every note at the first reconcile. `watching`: the folders `libraryMoved`
    /// looks at; nil for the library's own. `bulkPriority`: a reconcile leaves
    /// the builds nobody waits for (everything but the HUD slice) to
    /// `buildMore` steps at this priority; nil builds them inside the reconcile,
    /// at the caller's.
    init(limit: Int, projection: Projection = .full, repository: any FileRepositoryProtocol = FileRepository(),
         metadata: any MetadataRepositoryProtocol = MetadataRepository(),
         transcripts: any TranscriptRepositoryProtocol = TranscriptRepository(),
         today: @escaping @Sendable () -> Date? = { Date() },
         cache: StudioLibraryCache? = nil, watching: [URL]? = nil, bulkPriority: TaskPriority? = nil) {
        self.limit = max(0, limit); self.projection = projection; self.repository = repository
        self.metadata = metadata; self.transcripts = transcripts; self.today = today
        self.cache = cache; self.watching = watching; self.bulkPriority = bulkPriority
    }

    /// nil reconciles discovery and versions (including outside edits/deletes).
    /// Known local changes skip library discovery and decoding of unchanged notes.
    /// `limit` replaces the HUD slice's minimum size (scrolling back grows it).
    /// `preview`: the first reconcile hands over the HUD slice as soon as it is
    /// built, before the rest of the library.
    func update(changedFiles: Set<URL>? = nil, limit newLimit: Int? = nil,
                preview: (@Sendable (Snapshot) async -> Void)? = nil) async -> Snapshot {
        await turn()
        defer { endTurn() }
        if let newLimit { limit = max(0, newLimit) }
        // Read before the listing: a change that lands during the pass moves it again.
        let seen = changedFiles == nil ? folderStamps() : nil
        let snapshot = projection == .hudOnly
            ? await updateHUDOnly(changedFiles: changedFiles)
            : await updateFull(changedFiles: changedFiles, preview: preview)
        if let seen {
            gate = seen
            reconciledAt = Date()
        }
        return snapshot
    }

    /// The next step of what a reconcile left unbuilt (`Snapshot.unbuilt`).
    func buildMore() async -> Snapshot {
        await turn()
        defer { endTurn() }
        guard projection == .full else { return await updateHUDOnly(changedFiles: []) }
        pass = Pass()
        pass.holdsNewest = false
        let previousCount = items.count
        let index = backlog?.index
        if let step = backlog?.next() {
            if backlog?.count == 0 { backlog = nil }
            pass.readings = step.readings
            await build(step.paths, width: step.width, priority: bulkPriority, index: index)
            builtSinceHandOver += step.paths.count
        }
        return await finish(previousCount: previousCount, firstReconcile: false,
                            handOver: backlog == nil || builtSinceHandOver >= Self.handOverBuilds, index: index)
    }

    /// Each update works on the store's state across many awaits, so the next
    /// one starts only when it is done; a caller that stops waiting (a
    /// cancelled view task) does not stop its update.
    private func turn() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func endTurn() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    /// Whether a reconcile could find something: false while no library folder's
    /// modification time or entry count has moved since the last one. One `stat`
    /// a folder. A file rewritten in place moves neither, so the answer is "yes"
    /// again `gateMaxAge` after the last reconcile.
    func libraryMoved(now: Date = Date()) -> Bool {
        guard let gate, let reconciledAt, now.timeIntervalSince(reconciledAt) < Self.gateMaxAge else { return true }
        return folderStamps() != gate
    }

    private func folderStamps() -> [FolderStamp?] {
        let folders = watching ?? [FileStore.recordingsDirectory(), FileStore.legacyRecordingsDirectory()]
        return folders.map { FolderStamp(path: $0.path) }
    }

    /// The cache file holds what the last finished write was given (tests).
    func waitForCacheWrite() async {
        await cacheWrite?.value
    }

    /// The listed notes as paths, read fresh.
    private func listedPaths() async -> [String] {
        if let names = repository as? FileRepository { return await names.recordingPaths() }
        await repository.invalidateCache()
        let files = await repository.recordings(order: .ascending, limit: nil)
        // Its one-second cache would keep every listed URL until the next listing.
        await repository.invalidateCache()
        return files.map(\.path)
    }

    // MARK: - Full projection

    private static func isOlder(_ lhs: StudioLibraryNote, _ rhs: StudioLibraryNote) -> Bool {
        lhs.absoluteDate == rhs.absoluteDate ? lhs.path < rhs.path : lhs.absoluteDate < rhs.absoluteDate
    }

    private func updateFull(changedFiles: Set<URL>?, preview: (@Sendable (Snapshot) async -> Void)?) async -> Snapshot {
        pass = Pass()
        let previousCount = items.count
        let firstReconcile = changedFiles == nil && !hasReconciled
        let candidates: [String]
        let snapshot: DirectorySnapshot?
        if let changedFiles {
            // The listing names files by their real path (`/private/var`, not `/var`);
            // a caller's URL in another form must still find its entry.
            candidates = Array(Set(changedFiles.map { StoragePaths.listingForm(of: $0).path }))
            snapshot = nil
            // Built now, at the caller's priority: not again in a later step.
            backlog?.discard(candidates)
            if backlog?.count == 0 { backlog = nil }
        } else {
            candidates = await listedPaths()
            snapshot = DirectorySnapshot(Set(candidates.map(StudioNotePath.directory(of:))))
            let listed = Set(candidates)
            for path in items.keys.filter({ !listed.contains($0) }) { set(path, nil) }
            hud = hud.filter { listed.contains($0.key) }
            hasReconciled = true
            // What the last reconcile left unbuilt still differs from its stamps: found again below.
            backlog = nil
        }
        // A launch: what the last run kept is reused for every file that has not changed since.
        let kept = firstReconcile ? cache?.load() : nil
        if kept != nil { pass.resort = true }
        var small: [String] = [], large: [String] = []
        for path in candidates {
            let read: Reading?
            if let snapshot { read = snapshot.reading(of: path) } else { read = Reading(path: path) }
            guard let reading = read else {
                // Gone since it was listed or named.
                set(path, nil)
                hud.removeValue(forKey: path)
                continue
            }
            if items[path] == nil, let record = kept?[path], record.stamps == reading.stamps {
                items[path] = Item(stamps: record.stamps, entry: record.entry)
                continue
            }
            guard items[path]?.stamps != reading.stamps else { continue }
            pass.readings[path] = reading.stamps
            if reading.bytes >= Self.largeBuildBytes { large.append(path) } else { small.append(path) }
        }
        // A handful of builds asks the disk for a screenshot; a folder index pays
        // for itself only when most of the library is built.
        let index = small.count + large.count > Self.patchLimit ? snapshot?.index : nil
        let defers = changedFiles == nil && bulkPriority != nil

        if firstReconcile || defers && !(small.isEmpty && large.isEmpty) {
            // The HUD slice first, as the light Studio builds it: its notes are
            // on screen while the rest of the library is still read.
            let first = newestListed(candidates)
            pass.keep = Set(first)
            let largeSet = Set(large)
            let changed = first.filter { pass.readings[$0] != nil }
            await build(changed.filter { !largeSet.contains($0) }, width: 4, priority: nil, index: index)
            await build(changed.filter { largeSet.contains($0) }, width: 1, priority: nil, index: index)
            await build(first.filter { pass.readings[$0] == nil && hud[$0] == nil }, width: 4, priority: nil,
                        index: index, forHUDOnly: true)
            for path in changed { pass.readings.removeValue(forKey: path) }
            small.removeAll { pass.keep.contains($0) }
            large.removeAll { pass.keep.contains($0) }
            if firstReconcile, let preview, !first.isEmpty {
                settleEntries(updatingIndexes: false)
                let shown = lastEntries.suffix(first.count).filter { hud[$0.path] != nil }
                await preview(Snapshot(
                    entries: lastEntries,
                    entriesChanged: true,
                    notesByURLPath: StudioNoteLink.index(shown),
                    notesByMetadataName: StudioNoteLink.indexByMetadataName(shown),
                    recent: shown.compactMap { hud[$0.path] },
                    decoded: pass.decoded,
                    revision: revision,
                    hasOlder: shown.count < lastEntries.count,
                    unbuilt: small.count + large.count
                ))
            }
        }
        if defers, !(small.isEmpty && large.isEmpty) {
            backlog = StudioBuildQueue(small: small, large: large, readings: pass.readings, index: index)
        } else {
            await build(small, width: 4, priority: nil, index: index)
            await build(large, width: 1, priority: nil, index: index)
        }
        return await finish(previousCount: previousCount, firstReconcile: firstReconcile, handOver: true, index: index)
    }

    /// Settles the list, completes the HUD slice and makes the snapshot.
    /// `handOver` false (a step between): the entries and indexes are handed
    /// over later, together with what this step changed.
    private func finish(previousCount: Int, firstReconcile: Bool, handOver: Bool,
                        index: RecordingsDirectoryIndex?) async -> Snapshot {
        settleEntries(updatingIndexes: handOver)
        let ordered = lastEntries
        let hudCount = HUDNoteWindow(minimum: limit, today: today()).count(ordered, date: \.absoluteDate)
        let wanted = ordered.suffix(hudCount).map(\.path)
        let wantedSet = Set(wanted)
        hud = hud.filter { wantedSet.contains($0.key) }
        // A deletion/cancellation, a busy day or a larger limit can promote a
        // previously non-HUD entry.
        await build(wanted.filter { hud[$0] == nil }, width: 4, priority: nil, index: index, forHUDOnly: true)
        let changed = pass.decoded > 0 || items.count != previousCount
        let threshold = backlog == nil ? Self.cacheWriteThreshold : Self.backlogCacheWriteThreshold
        if firstReconcile || unsavedChanges >= threshold { saveCache() }
        // The list and the views keyed by the revision change together: a step
        // between moves neither, the next hand-over both.
        let entriesChanged = handOver && (pass.entriesChanged || heldBack)
        if handOver {
            if changed || heldBack { revision &+= 1 }
            heldBack = false
            builtSinceHandOver = 0
        } else if changed {
            heldBack = true
        }
        let result = Snapshot(
            entries: ordered,
            entriesChanged: entriesChanged,
            notesByURLPath: lastNotesByURLPath,
            notesByMetadataName: lastNotesByMetadataName,
            recent: ordered.suffix(hudCount).compactMap { hud[$0.path] },
            decoded: pass.decoded,
            revision: revision,
            hasOlder: hudCount < ordered.count,
            unbuilt: backlog?.count ?? 0
        )
        pass = Pass()
        return result
    }

    /// The files of the HUD slice, known before anything is built: the newest
    /// `limit` and every note of today, by the date an unchanged note keeps and
    /// `noteDate` reads for a changed one.
    private func newestListed(_ candidates: [String]) -> [String] {
        let day = today()
        guard limit > 0 || day != nil else { return [] }
        var dated: [Anchor] = []
        dated.reserveCapacity(candidates.count)
        for path in candidates {
            if let known = items[path], pass.readings[path] == nil {
                if let entry = known.entry { dated.append(Anchor(date: entry.absoluteDate, path: path)) }
            } else if pass.readings[path] != nil,
                      let date = Self.noteDate(of: URL(fileURLWithPath: path, isDirectory: false), checkExists: false) {
                dated.append(Anchor(date: date, path: path))
            }
        }
        dated.sort(by: Self.isOlder)
        let count = HUDNoteWindow(minimum: limit, today: day).count(dated, date: \.date)
        return dated.suffix(count).map(\.path)
    }

    /// Builds `paths`, at most `width` at a time, and takes each note in as it
    /// arrives. `forHUDOnly`: the note is unchanged; only the HUD wants it in full.
    private func build(_ paths: [String], width: Int, priority: TaskPriority?,
                       index: RecordingsDirectoryIndex?, forHUDOnly: Bool = false) async {
        await decode(paths.indices, width: width, priority: priority, index: index,
                     file: { StudioNotePath.url(paths[$0]) }) { slot, note in
            if forHUDOnly { takeForHUD(paths[slot], note) } else { take(paths[slot], note) }
        }
    }

    /// Both projections stream results as they arrive. Only the parent task
    /// touches the store or the caller's slots, even for an out-of-order build.
    private func decode(_ slots: some Collection<Int>, width: Int, priority: TaskPriority?,
                        index: RecordingsDirectoryIndex?, file: (Int) -> URL,
                        receive: (Int, Note) -> Void) async {
        guard !slots.isEmpty else { return }
        let metaRepo = metadata
        let transcriptRepo = transcripts
        await withTaskGroup(of: (Int, Note).self) { group in
            var iterator = slots.makeIterator()
            func enqueue() {
                guard let slot = iterator.next() else { return }
                let url = file(slot)
                group.addTask(priority: priority) {
                    let note = await NoteBuilder.build(file: url, index: 0, metaRepo: metaRepo,
                                                       transcriptRepo: transcriptRepo, directoryIndex: index,
                                                       includeSearchMetadata: false)
                    return (slot, note)
                }
            }
            for _ in 0..<min(width, slots.count) { enqueue() }
            while let (slot, note) = await group.next() {
                receive(slot, note)
                enqueue()
            }
        }
    }

    private func takeForHUD(_ path: String, _ note: Note) {
        pass.decoded += 1
        if !note.isCanceled { hud[path] = note }
    }

    private func take(_ path: String, _ note: Note) {
        pass.decoded += 1
        let entry = note.isCanceled ? nil : StudioLibraryNote(note, path: path)
        if let stamps = pass.readings[path] { set(path, Item(stamps: stamps, entry: entry)) }
        hud.removeValue(forKey: path)
        guard let entry else { return }
        if pass.keep.contains(path) {
            hud[path] = note
        } else if pass.holdsNewest, limit > 0, pass.newest.count < limit || Self.isOlder(pass.newest[0], entry) {
            let index = pass.newest.firstIndex { Self.isOlder(entry, $0) } ?? pass.newest.endIndex
            pass.newest.insert(entry, at: index)
            hud[path] = note
            if pass.newest.count > limit { hud.removeValue(forKey: pass.newest.removeFirst().path) }
        }
    }

    /// The one place `items` changes after a load: remembers what the file's
    /// entry was, for `settleEntries`.
    private func set(_ path: String, _ item: Item?) {
        let old: Item?
        if let item { old = items.updateValue(item, forKey: path) } else { old = items.removeValue(forKey: path) }
        guard old != nil || item != nil else { return }
        unsavedChanges += 1
        if pass.before[path] == nil { pass.before[path] = Before(entry: old?.entry) }
    }

    /// Brings `lastEntries` (and, if asked, both indexes) in line with `items`.
    /// A few changed notes are taken out and put in at their place; the sort,
    /// the list and the indexes are not built again beside the old ones.
    private func settleEntries(updatingIndexes: Bool) {
        var removed: [StudioLibraryNote] = [], added: [StudioLibraryNote] = []
        for (path, before) in pass.before {
            let after = items[path]?.entry
            guard before.entry != after else { continue }
            if let old = before.entry { removed.append(old) }
            if let after { added.append(after) }
        }
        pass.before.removeAll()
        let previousCount = lastEntries.count
        var patched = false
        if pass.resort || removed.count + added.count > Self.patchLimit {
            let sorted = items.values.compactMap(\.entry).sorted(by: Self.isOlder)
            if sorted != lastEntries {
                lastEntries = sorted
                pass.entriesChanged = true
                indexesStale = true
            }
            pass.resort = false
        } else if !removed.isEmpty || !added.isEmpty {
            for note in removed {
                let index = position(of: note)
                if index < lastEntries.count, lastEntries[index].path == note.path { lastEntries.remove(at: index) }
            }
            for note in added { lastEntries.insert(note, at: position(of: note)) }
            pass.entriesChanged = true
            patched = !indexesStale
            indexesStale = true
        }
        guard updatingIndexes, indexesStale else { return }
        indexesStale = false
        // Each note owns one name and two paths: only then can single notes be
        // taken out and put in. Anything else (two notes sharing a sidecar) is
        // indexed whole, as before.
        if patched, lastNotesByMetadataName.count == previousCount, lastNotesByURLPath.count == 2 * previousCount {
            for note in removed {
                for key in StudioNoteLink.index([note]).keys { lastNotesByURLPath.removeValue(forKey: key) }
                for key in StudioNoteLink.indexByMetadataName([note]).keys { lastNotesByMetadataName.removeValue(forKey: key) }
            }
            for note in added {
                lastNotesByURLPath.merge(StudioNoteLink.index([note])) { _, new in new }
                lastNotesByMetadataName.merge(StudioNoteLink.indexByMetadataName([note])) { _, new in new }
            }
            if lastNotesByMetadataName.count == lastEntries.count, lastNotesByURLPath.count == 2 * lastEntries.count { return }
        }
        lastNotesByURLPath = StudioNoteLink.index(lastEntries)
        lastNotesByMetadataName = StudioNoteLink.indexByMetadataName(lastEntries)
    }

    /// Where `note` stands, or would stand, in `lastEntries`.
    private func position(of note: StudioLibraryNote) -> Int {
        var low = 0, high = lastEntries.count
        while low < high {
            let mid = (low + high) / 2
            if Self.isOlder(lastEntries[mid], note) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// One write at a time, off the store: the records are a copy.
    private func saveCache() {
        guard let cache, hasReconciled, unsavedChanges > 0, cacheWrite == nil else { return }
        unsavedChanges = 0
        let records = items.map { StudioLibraryCache.Record(path: $0.key, stamps: $0.value.stamps, entry: $0.value.entry) }
        cacheWrite = Task.detached(priority: .utility) { [weak self] in
            cache.save(records)
            await self?.cacheWritten()
        }
    }

    private func cacheWritten() {
        cacheWrite = nil
    }

    // MARK: - HUD only

    /// A listed note and its `Note.absoluteDate`, known without decoding it.
    /// The path is kept as a string: ~14k listed `URL`s each carried a Foundation
    /// resource cache (~750 B a note); a `URL` is made only for the notes walked.
    private struct Anchor: Sendable {
        let date: Date
        let path: String
        var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    }
    private struct Built: Sendable {
        let stamps: StudioNoteStamps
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
                let anchor = Anchor(date: date, path: path)
                anchors.insert(anchor, at: insertionIndex(of: anchor))
            }
        } else {
            let paths = await listedPaths()
            var fresh: [Anchor] = []
            fresh.reserveCapacity(paths.count)
            for path in paths {
                guard let date = Self.noteDate(of: URL(fileURLWithPath: path, isDirectory: false),
                                               checkExists: false) else { continue }
                fresh.append(Anchor(date: date, path: path))
            }
            fresh.sort(by: Self.isOlder)
            anchors = fresh
        }

        let checkAll = changedFiles == nil
        let changed = changedFiles ?? []
        let policy = HUDNoteWindow(minimum: limit, today: today())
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
            while index >= 0, policy.needs(list[index].date, after: assumed) {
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
                        recent: recent, decoded: decoded, revision: revision, hasOlder: hasOlder, unbuilt: 0)
    }

    /// One result per anchor, in order; nil: the file is gone. A kept note is
    /// reused without a `stat` unless this is a reconcile or the file changed.
    private func resolve(_ batch: [Anchor], checkAll: Bool, changed: Set<URL>,
                         decoded: inout Int) async -> [Built?] {
        var results = [Built?](repeating: nil, count: batch.count)
        var stamps = [StudioNoteStamps?](repeating: nil, count: batch.count)
        var pending: [Int] = []
        for (slot, anchor) in batch.enumerated() {
            let file = anchor.url
            if let cached = built[file], !checkAll, !changed.contains(file) {
                results[slot] = cached
                continue
            }
            guard let reading = Reading(path: anchor.path) else { continue }
            if let cached = built[file], cached.stamps == reading.stamps {
                results[slot] = cached
            } else {
                stamps[slot] = reading.stamps
                pending.append(slot)
            }
        }
        // A directory index would list the entire folder for just the HUD.
        await decode(pending, width: 16, priority: nil, index: nil, file: { batch[$0].url }) { slot, note in
            if let stamps = stamps[slot] {
                results[slot] = Built(stamps: stamps, note: note.isCanceled ? nil : note)
            }
        }
        decoded += pending.count
        return results
    }
}
