import CryptoKit
import Foundation
import WimmDomain
import WimmInfrastructure

/// Whether a full pass has anything to decide, answered from Wimm's own data
/// (the agent's marks, the pass boundary, file times) without a model call.
/// A note is pending when it changed at or after the stored boundary and is
/// either unmarked, or marked but with content that differs from the mark's
/// fingerprint *and* a new transcript or a human edit since the boundary. That
/// is exactly what the pass prompt asks `changed_notes` for
/// (`skip_unchanged_marked` plus `marked_changes: "transcript,edited"`), so a
/// re-analysis, a sync or a late OCR pass does not wake the agent. It counts
/// only what preparation would offer: a settled note whose re-run only moved
/// punctuation and a note under an explicit user hold are not pending, or they
/// would pin the boundary for good (2026-11: it stayed at 10-25 for weeks).
public struct SecretaryPassScan: Sendable, Equatable {
    public var boundary: Date
    public var pending: Int
    /// Of `pending`: never marked.
    public var unmarked = 0
    /// Oldest change among the pending notes; the boundary may advance no further.
    public var oldestPending: Date?
    /// UTF-8 bytes of the pending notes' body text (live text when there is no run yet):
    /// an estimate of the packet source budget they would fill, not the packet itself.
    public var pendingBytes = 0
}

/// One note of the queue as `prepare` saw it: saved with the file session so `apply`
/// can tell what is left without listing the library again.
public struct SecretaryWaitingNote: Codable, Sendable, Equatable {
    public var file: String
    /// The note's last change when the queue was built.
    public var changed: Date
    /// Fingerprints of the mark it had then; nil when it was unmarked.
    public var markText: String?
    public var markAnalysis: String?
}

public enum SecretaryPassPlanner {
    /// What is left of the queue `prepare` saved, read from the marks alone: a note is
    /// settled once it has a mark it did not have then. A note that appeared or changed
    /// after `prepare` changed after the pass started, and the boundary never moves past
    /// the start, so the next `prepare` still finds it.
    static func remaining(of waiting: [SecretaryWaitingNote], marks: AgentMarkStore) throws -> SecretaryPassScan {
        let known = try marks.marks()
        var scan = SecretaryPassScan(boundary: try marks.pass()?.asOf ?? .distantPast, pending: 0)
        for note in waiting {
            let mark = known[note.file]
            if let mark, note.markText == nil || mark.text != note.markText || mark.analysis != note.markAnalysis { continue }
            scan.pending += 1
            if mark == nil { scan.unmarked += 1 }
            scan.oldestPending = min(scan.oldestPending ?? note.changed, note.changed)
        }
        return scan
    }

    /// What the packet header promises: the saved queue without the notes of this portion.
    /// It is what `remaining(of:marks:)` answers after an apply that settles every one of them.
    static func remaining(of waiting: [SecretaryWaitingNote], afterPortion files: Set<String>) -> Int {
        waiting.count { !files.contains($0.file) }
    }

    /// The library never lists a canceled recording (`LibraryRecallSource.build`), so no
    /// packet offers it and it must not count as pending either.
    public static func isCanceled(_ url: URL) -> Bool {
        RecallSidecar.load(forRecordingURL: url)?.sidecar.isCanceled == true
    }

    /// nil when no boundary is stored: nothing says what is new, so the pass runs. Also nil
    /// when the marks cannot be read; the pass itself then refuses to start, with the reason.
    ///
    /// The scan reads a note only when it must. What it learned about a note is kept per
    /// note file stamp, sidecar stamp and mark (`SecretaryPassMemo`), in memory and in a
    /// rebuildable file, so an unchanged note costs its two file stamps; and when the marks
    /// file, the boundary and the library folders are as the previous scan in this process
    /// found them, the previous answer is returned without listing anything. A caller that
    /// supplies its own reader (`lastChange`, `fingerprint`, `kinds`, `canceled`,
    /// `textBytes`) is asked about every note every time.
    public static func scan(
        marks: AgentMarkStore = AgentMarkStore(),
        initialBoundary: Date? = nil,
        recordings: (() async -> [URL])? = nil,
        lastChange: ((URL) -> Date?)? = nil,
        fingerprint: ((URL) -> NoteFingerprint)? = nil,
        kinds: ((URL, Date) -> [NoteChangeKind])? = nil,
        held: ((URL) -> Bool)? = nil,
        canceled: ((URL) -> Bool)? = nil,
        textBytes: ((URL) -> Int)? = nil
    ) async -> SecretaryPassScan? {
        await scan(marks: marks, initialBoundary: initialBoundary, recordings: recordings, lastChange: lastChange,
                   fingerprint: fingerprint, kinds: kinds, held: held, canceled: canceled, textBytes: textBytes,
                   folders: recordings == nil ? libraryFolders() : nil, memo: .shared)
    }

    /// The backlog as a pass over this workspace would find it: `scan` without the notes its
    /// registry keeps under a user hold, which preparation never offers. The registry is
    /// parsed only after its file changed, and only when a note would otherwise count.
    public static func scan(workspace: SecretaryWorkspace, marks: AgentMarkStore = AgentMarkStore(),
                            initialBoundary: Date? = nil) async -> SecretaryPassScan? {
        let memo = SecretaryPassMemo.shared
        let holds = heldNotes(workspace, memo: memo)
        return await scan(marks: marks, initialBoundary: initialBoundary, held: holds.held, heldVersion: holds.version,
                          folders: libraryFolders(), memo: memo)
    }

    /// The folders `FileRepository` lists notes from.
    private static func libraryFolders() -> [URL] {
        [FileStore.recordingsDirectory(), FileStore.legacyRecordingsDirectory()]
    }

    /// The workspace's user holds, built on first use, and what they were built from: the
    /// registry file's stamp, taken before the registry is read.
    static func heldNotes(_ workspace: SecretaryWorkspace, memo: SecretaryPassMemo) -> (held: (URL) -> Bool, version: String) {
        let registry = SecretaryRegistry.url(document: workspace.document).path
        var info = stat()
        let version = stat(registry, &info) == 0
            ? "\(registry) \(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
            : "\(registry) missing"
        return ({ memo.held(workspace, version: version)($0) }, version)
    }

    /// `scan` with its memo named. `folders` are the folders `recordings` lists in full and
    /// `heldVersion` says what `held` was built from: with both, an unchanged library is
    /// answered from the previous scan. No `held` means nothing is held.
    static func scan(
        marks: AgentMarkStore = AgentMarkStore(),
        initialBoundary: Date? = nil,
        recordings: (() async -> [URL])? = nil,
        lastChange: ((URL) -> Date?)? = nil,
        fingerprint: ((URL) -> NoteFingerprint)? = nil,
        kinds: ((URL, Date) -> [NoteChangeKind])? = nil,
        held: ((URL) -> Bool)? = nil,
        heldVersion: String? = nil,
        canceled: ((URL) -> Bool)? = nil,
        textBytes: ((URL) -> Int)? = nil,
        folders: [URL]? = nil,
        memo: SecretaryPassMemo
    ) async -> SecretaryPassScan? {
        let ownReads = lastChange == nil && fingerprint == nil && kinds == nil && canceled == nil && textBytes == nil
        // Stamps before the reads they stand for: a write in between shows as a change next time.
        let marksStamp = marks.fileStamp()
        let known: [String: AgentMarkStore.Mark], stored: Date?
        do { known = try marks.marks(); stored = try marks.pass()?.asOf } catch { return nil }
        guard let boundary = stored ?? initialBoundary else { return nil }
        var inputs: SecretaryPassMemo.Inputs?
        if ownReads, let folders, let heldVersion = held == nil ? "" : heldVersion {
            let current = SecretaryPassMemo.Inputs(marks: marksStamp, boundary: boundary,
                                                   library: SecretaryLibraryDigest(folders), held: heldVersion)
            if let same = memo.lastScan(marks.directory.path, inputs: current) { return same }
            inputs = current
        }
        let recordings = recordings ?? { await FileRepository().recordings() }

        let lastChange = lastChange ?? { LibraryRecallSource.lastChange(of: $0) }
        let fingerprint = fingerprint ?? { NoteFingerprint.read(forRecordingURL: $0) }
        let kinds = kinds ?? { NoteChangeKind.kinds(forRecordingURL: $0, since: $1) }
        let canceled = canceled ?? { SecretaryPassPlanner.isCanceled($0) }
        let textBytes = textBytes ?? { SecretaryPassPlanner.textBytes($0) }
        func readEachTime(_ url: URL, _ mark: AgentMarkStore.Mark?) -> (changed: Date, bytes: Int)? {
            guard let changed = lastChange(url), changed >= boundary else { return nil }
            if let mark {
                guard NoteFingerprint.needsPass(mark: mark, now: fingerprint(url)) else { return nil }
                let changes = kinds(url, boundary)
                guard changes.contains(.transcript) || changes.contains(.edited) else { return nil }
            }
            guard !canceled(url), held?(url) != true else { return nil }
            return (changed, textBytes(url))
        }

        var pending = 0
        var unmarked = 0
        var oldest: Date?
        var bytes = 0
        let generation = ownReads ? memo.begin() : 0
        for url in await recordings() {
            // A note's file data and JSON tree go with the note: in one pool for the whole
            // loop they grew the process by some 120 MB until the scan ended.
            autoreleasepool {
                let mark = known[url.lastPathComponent]
                let found = ownReads ? pendingNote(url, boundary: boundary, mark: mark, held: held, memo: memo)
                    : readEachTime(url, mark)
                guard let found else { return }
                if mark == nil { unmarked += 1 }
                pending += 1
                bytes += found.bytes
                oldest = min(oldest ?? found.changed, found.changed)
            }
        }
        let scan = SecretaryPassScan(boundary: boundary, pending: pending, unmarked: unmarked, oldestPending: oldest,
                                     pendingBytes: bytes)
        if ownReads {
            // A full listing: what it did not reach is gone or behind the boundary.
            if folders != nil { memo.forget(untouchedSince: generation) }
            if let inputs { memo.remember(scan, marks.directory.path, inputs: inputs) }
            memo.save()
        }
        return scan
    }

    /// One note read through the memo: nil when it is not pending. The same answer as the
    /// readers `scan` falls back to give, with the sidecar parsed at most once and only for a
    /// note whose files or mark changed since the memo last saw it. A hold is asked last and
    /// only about a note that would count: building it parses the workspace registry.
    private static func pendingNote(_ url: URL, boundary: Date, mark: AgentMarkStore.Mark?, held: ((URL) -> Bool)?,
                                    memo: SecretaryPassMemo) -> (changed: Date, bytes: Int)? {
        let path = url.path
        let sidecarURL = FileStore.metadataURL(forRecordingURL: url)
        let file = SecretaryPassMemo.Listed(path), sidecar = SecretaryPassMemo.Listed(sidecarURL.path)
        // `LibraryRecallSource.lastChange`, from the two `lstat` calls that also stamp the memo.
        guard let changed = [file?.modified, sidecar?.modified].compactMap({ $0 }).max(), changed >= boundary else { return nil }
        // Behind a symbolic link the content can change under an unchanged stamp: read every time.
        let stamps = file?.isLink == true || sidecar?.isLink == true ? nil
            : SecretaryPassMemo.Stamps(file: file?.stamp ?? .missing, sidecar: sidecar?.stamp ?? .missing)

        var parsed: [String: Any]?
        func sidecarOnce() -> [String: Any] {
            if let parsed { return parsed }
            let loaded = Self.sidecar(at: sidecarURL)
            memo.countRead()
            parsed = loaded
            return loaded
        }

        var entry: SecretaryPassMemo.Entry
        var learned = false
        if let stamps, let kept = memo.entry(path, stamps) { entry = kept } else {
            entry = SecretaryPassMemo.Entry(facts: NotePassFacts(sidecar: sidecarOnce()))
            learned = true
        }
        var counts = true
        if let mark {
            counts = entry.facts.hasContentChange(url, since: boundary)
            if counts {
                let identity = SecretaryPassMemo.MarkIdentity(mark)
                if entry.verdict?.mark != identity {
                    let needsPass = NoteFingerprint.needsPass(url, sidecar: sidecarOnce(), mark: mark)
                    entry.verdict = SecretaryPassMemo.Verdict(mark: identity, needsPass: needsPass)
                    learned = true
                }
                counts = entry.verdict?.needsPass == true
            }
        }
        counts = counts && !entry.facts.isCanceled && held?(url) != true
        if counts, entry.bytes == nil {
            entry.bytes = textBytes(url, sidecar: sidecarOnce)
            learned = true
        }
        if learned, let stamps { memo.store(path, stamps, entry) }
        guard counts, let bytes = entry.bytes else { return nil }
        return (changed, bytes)
    }

    /// The sidecar as `RecallSidecar.load` parses it; empty when missing or unreadable.
    private static func sidecar(at url: URL) -> [String: Any] {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    /// The note's body (`NoteContent`), else the live text of a recording without a run.
    public static func textBytes(_ url: URL) -> Int {
        var sidecar: [String: Any]?
        return textBytes(url) {
            if let sidecar { return sidecar }
            let loaded = Self.sidecar(at: FileStore.metadataURL(forRecordingURL: url))
            sidecar = loaded
            return loaded
        }
    }

    /// `sidecar` parses the note's sidecar; it is called only when the answer needs it.
    private static func textBytes(_ url: URL, sidecar: () -> [String: Any]) -> Int {
        if let body = NoteContent.load(anchor: url, sidecar: sidecar()).body { return body.utf8.count }
        guard NoteContent.kind(of: url) == .audio,
              let live = (sidecar()["transcription"] as? [String: Any])?["localTranscript"] as? String else { return 0 }
        return live.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }

    /// Where the boundary can move after a clean pass that started at `started`:
    /// up to the start when nothing is left pending, else only to the oldest
    /// note still waiting. Never backwards.
    public static func advancedBoundary(after scan: SecretaryPassScan, started: Date) -> Date? {
        let target = min(started, scan.oldestPending ?? started)
        return target > scan.boundary ? target : nil
    }
}

/// What `SecretaryPassPlanner.scan` remembers between scans, so an idle library costs it one
/// folder listing and a changed one only the notes that changed.
///
/// - Per note: what its sidecar says (`NotePassFacts`), whether it needs a pass under the mark
///   it has, and its text bytes, valid while the note file's and the sidecar's `lstat` stamps
///   are what they were. Nothing is assumed from `markedAt` or from the clock.
/// - Per marks folder: the last scan and the inputs it was computed from.
///
/// The per-note part is also kept in a file under `AgentState/`, outside the notes and the
/// marks: a missing, unreadable or older file only means the notes are read again.
final class SecretaryPassMemo: @unchecked Sendable {
    /// The library's own memo. Its file is found when it is read or written: where the
    /// library is stays `StoragePaths`' to say, also in a test process that moves it.
    static let shared = SecretaryPassMemo {
        StoragePaths.baseDirectory().appendingPathComponent("AgentState/SecretaryPassScan", isDirectory: true)
            .appendingPathComponent("notes-\(version).plist")
    }

    /// This file's part (the layout and `SecretaryPassPlanner.textBytes`: raise the number with
    /// either), then what the other answers are made of. It is part of the shared file's name,
    /// so an installed older build keeps its own file instead of emptying this one.
    static let version = "1-\(NoteFingerprint.passFactsVersion)"

    struct FileStamp: Equatable {
        var inode: Int64
        var size: Int64
        var modified: Int64
        var changed: Int64

        static let missing = FileStamp(inode: -1, size: -1, modified: -1, changed: -1)
    }

    struct Stamps: Equatable {
        var file: FileStamp
        var sidecar: FileStamp
    }

    /// One `lstat` of a note file or sidecar; nil when there is no such file.
    struct Listed {
        let stamp: FileStamp
        let modified: Date
        let isLink: Bool

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            let m = info.st_mtimespec, c = info.st_ctimespec
            stamp = FileStamp(inode: Int64(bitPattern: UInt64(info.st_ino)), size: Int64(info.st_size),
                              modified: Int64(m.tv_sec) * 1_000_000_000 + Int64(m.tv_nsec),
                              changed: Int64(c.tv_sec) * 1_000_000_000 + Int64(c.tv_nsec))
            modified = Date(timeIntervalSince1970: TimeInterval(m.tv_sec) + TimeInterval(m.tv_nsec) / 1e9)
            isLink = (info.st_mode & S_IFMT) == S_IFLNK
        }
    }

    /// Everything `NoteFingerprint.needsPass` reads from a mark, as a 128-bit digest.
    struct MarkIdentity: Equatable {
        var high: Int64
        var low: Int64

        init(high: Int64, low: Int64) {
            self.high = high
            self.low = low
        }

        init(_ mark: AgentMarkStore.Mark) {
            let parts = [mark.status.rawValue, mark.text, mark.analysis, mark.wording == nil ? "" : "w", mark.wording ?? ""]
            let digest = Array(SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8)))
            func word(_ range: Range<Int>) -> Int64 {
                Int64(bitPattern: digest[range].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            }
            self.init(high: word(0..<8), low: word(8..<16))
        }
    }

    struct Verdict: Equatable {
        var mark: MarkIdentity
        var needsPass: Bool
    }

    struct Entry: Equatable {
        var facts: NotePassFacts
        /// `SecretaryPassPlanner.textBytes`; nil until the note first counted as pending.
        var bytes: Int?
        /// nil until the note was first compared with a mark.
        var verdict: Verdict?
    }

    /// What a scan of a full listing depends on besides the code.
    struct Inputs: Equatable {
        var marks: AgentMarkStore.FileStamp?
        var boundary: Date
        var library: SecretaryLibraryDigest
        var held: String
    }

    private struct Note {
        var stamps: Stamps
        var entry: Entry
        /// The scan generation that last asked for it; not saved.
        var touched: UInt64
    }

    private let lock = NSLock()
    private let file: @Sendable () -> URL?
    private let version: String
    private var loaded = false
    private var unsaved = false
    private var notes: [String: Note] = [:]
    private var generation: UInt64 = 0
    private var scans: [String: (inputs: Inputs, scan: SecretaryPassScan)] = [:]
    private var holds: [String: (version: String, held: (URL) -> Bool)] = [:]
    private var reads = 0

    /// `version` is a parameter only so a test can play another build.
    init(version: String = SecretaryPassMemo.version, file: @escaping @Sendable () -> URL?) {
        self.file = file
        self.version = version
    }

    /// `file` nil keeps the memo in memory only.
    convenience init(file: URL?, version: String = SecretaryPassMemo.version) {
        self.init(version: version) { file }
    }

    /// Sidecars parsed through this memo so far.
    var sidecarReads: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    func countRead() {
        lock.lock(); defer { lock.unlock() }
        reads += 1
    }

    /// Starts a scan: entries asked for from now on carry the returned generation or a later one.
    func begin() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        generation += 1
        return generation
    }

    /// What is known about the note at `path`, if its files are still as stamped.
    func entry(_ path: String, _ stamps: Stamps) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        guard let note = notes[path], note.stamps == stamps else { return nil }
        notes[path]?.touched = generation
        return note.entry
    }

    func store(_ path: String, _ stamps: Stamps, _ entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        notes[path] = Note(stamps: stamps, entry: entry, touched: generation)
        unsaved = true
    }

    /// After a scan of a full listing: drops the notes it never asked for.
    func forget(untouchedSince generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        let before = notes.count
        notes = notes.filter { $0.value.touched >= generation }
        if notes.count != before { unsaved = true }
    }

    /// The previous scan of this marks folder, when it was computed from exactly these inputs.
    func lastScan(_ marksFolder: String, inputs: Inputs) -> SecretaryPassScan? {
        lock.lock(); defer { lock.unlock() }
        guard let last = scans[marksFolder], last.inputs == inputs else { return nil }
        return last.scan
    }

    func remember(_ scan: SecretaryPassScan, _ marksFolder: String, inputs: Inputs) {
        lock.lock(); defer { lock.unlock() }
        scans[marksFolder] = (inputs, scan)
    }

    /// `SecretaryUserHold.heldNotes`, built again only when `version` (the registry's stamp) moved.
    func held(_ workspace: SecretaryWorkspace, version: String) -> (URL) -> Bool {
        let key = workspace.document.path
        lock.lock()
        let kept = holds[key]
        lock.unlock()
        if let kept, kept.version == version { return kept.held }
        let built = SecretaryUserHold.heldNotes(workspace: workspace)
        lock.lock(); defer { lock.unlock() }
        holds[key] = (version, built)
        return built
    }

    // MARK: File

    /// Numbers a note in the file: two stamps of four, flags, content stamp, bytes, mark digest.
    private static let width = 13

    private struct Saved: Codable {
        var version: String
        var paths: [String]
        /// `width` little-endian `Int64` values per path.
        var values: Data
    }

    /// Caller holds the lock.
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let file = file(), let data = try? Data(contentsOf: file),
              let saved = try? PropertyListDecoder().decode(Saved.self, from: data),
              saved.version == version,
              saved.values.count == saved.paths.count * Self.width * MemoryLayout<Int64>.size else { return }
        notes.reserveCapacity(saved.paths.count)
        saved.values.withUnsafeBytes { raw in
            for (index, path) in saved.paths.enumerated() {
                func value(_ column: Int) -> Int64 {
                    Int64(littleEndian: raw.loadUnaligned(fromByteOffset: (index * Self.width + column) * MemoryLayout<Int64>.size,
                                                          as: Int64.self))
                }
                let flags = value(8)
                let facts = NotePassFacts(
                    contentStamp: flags & 1 == 0 ? nil
                        : Date(timeIntervalSinceReferenceDate: Double(bitPattern: UInt64(bitPattern: value(9)))),
                    isCanceled: flags & 2 != 0)
                let entry = Entry(
                    facts: facts, bytes: flags & 4 == 0 ? nil : Int(value(10)),
                    verdict: flags & 8 == 0 ? nil
                        : Verdict(mark: MarkIdentity(high: value(11), low: value(12)), needsPass: flags & 16 != 0))
                let stamps = Stamps(
                    file: FileStamp(inode: value(0), size: value(1), modified: value(2), changed: value(3)),
                    sidecar: FileStamp(inode: value(4), size: value(5), modified: value(6), changed: value(7)))
                notes[path] = Note(stamps: stamps, entry: entry, touched: 0)
            }
        }
    }

    /// Writes the per-note part when a scan changed it. Atomic; a failed write is only a
    /// colder next launch.
    func save() {
        guard let file = file() else { return }
        lock.lock()
        guard unsaved else { lock.unlock(); return }
        unsaved = false
        let notes = notes
        lock.unlock()

        var paths: [String] = []
        var values: [Int64] = []
        paths.reserveCapacity(notes.count)
        values.reserveCapacity(notes.count * Self.width)
        for (path, note) in notes {
            let entry = note.entry
            var flags: Int64 = 0
            if entry.facts.contentStamp != nil { flags |= 1 }
            if entry.facts.isCanceled { flags |= 2 }
            if entry.bytes != nil { flags |= 4 }
            if let verdict = entry.verdict { flags |= verdict.needsPass ? 24 : 8 }
            let contentStamp = entry.facts.contentStamp?.timeIntervalSinceReferenceDate ?? 0
            paths.append(path)
            values += [
                note.stamps.file.inode, note.stamps.file.size, note.stamps.file.modified, note.stamps.file.changed,
                note.stamps.sidecar.inode, note.stamps.sidecar.size, note.stamps.sidecar.modified, note.stamps.sidecar.changed,
                flags, Int64(bitPattern: contentStamp.bitPattern), Int64(entry.bytes ?? 0),
                entry.verdict?.mark.high ?? 0, entry.verdict?.mark.low ?? 0,
            ].map(\.littleEndian)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let saved = Saved(version: version, paths: paths, values: values.withUnsafeBufferPointer { Data(buffer: $0) })
        guard let data = try? encoder.encode(saved) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// The visible entries of the library folders, their names and file stamps folded into
/// three integers: equal digests mean no file appeared, went or was rewritten, in place or
/// by rename. One `readdir` pass with `fstatat`, nothing kept per entry; a rewrite in place
/// leaves the folder's own time alone, so the folder's time and count would not be enough.
struct SecretaryLibraryDigest: Equatable {
    private var count = 0
    private var sum: UInt64 = 0
    private var mixed: UInt64 = 0

    init(_ folders: [URL]) {
        var count = 0
        var sum: UInt64 = 0
        var mixed: UInt64 = 0
        for (index, folder) in folders.enumerated() {
            guard let directory = opendir(folder.path) else { continue }
            defer { closedir(directory) }
            let descriptor = dirfd(directory)
            while let entry = readdir(directory) {
                let length = Int(entry.pointee.d_namlen)
                withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                        // Hidden files are in no listing.
                        guard length > 0, name[0] != 0x2E else { return }
                        // Through a symbolic link, so a change of its target counts; a dangling one by itself.
                        var info = stat()
                        guard fstatat(descriptor, name, &info, 0) == 0
                                || fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                        // FNV-1a over the name and the stamp, then a SplitMix64 finalizer.
                        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ UInt64(index)
                        func fold(_ value: UInt64) { hash = (hash ^ value) &* 0x0000_0100_0000_01b3 }
                        for offset in 0..<length { fold(UInt64(UInt8(bitPattern: name[offset]))) }
                        fold(UInt64(info.st_ino))
                        fold(UInt64(bitPattern: Int64(info.st_size)))
                        fold(UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)))
                        fold(UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec)))
                        fold(UInt64(bitPattern: Int64(info.st_ctimespec.tv_sec)))
                        fold(UInt64(bitPattern: Int64(info.st_ctimespec.tv_nsec)))
                        var z = hash &+ 0x9e37_79b9_7f4a_7c15
                        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
                        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
                        z ^= z >> 31
                        count += 1
                        sum &+= z
                        mixed ^= z &* 0xff51_afd7_ed55_8ccd
                    }
                }
            }
        }
        self.count = count
        self.sum = sum
        self.mixed = mixed
    }
}
