import CryptoKit
import Foundation
import WimmDomain
import WimmInfrastructure

/// `wimm-cli notes dedupe-exact`: notes whose media file is byte-identical
/// (same SHA-256) are folded into one. One copy per group is kept untouched;
/// the others go to Trash (restorable). Dry run unless `apply`.
///
/// Which copy stays: the one the secretary knows best — a live `_ME` registry
/// row first, then the stronger status (applied > pending > noise > failed),
/// then the earlier note date, then the name. The kept note's file, sidecar,
/// mark and row are never written.
///
/// A trashed copy with its own S keeps that S and its status: the row now
/// points at the kept note (`path`), says why it left (`removed_from_wimm`,
/// `exact_duplicate_merge`, `merged_with` the kept S), and its `note_file`
/// stays its own trashed name, so no two live rows name one note. Its `[S…]:`
/// definition lines in the document and the Wimm history are relinked to the
/// kept sidecar. Its mark is dropped (one number = one note's mark).
///
/// A group is skipped whole, and reported, when anything would need a human:
/// a different `origin` (a reply anchor; the capture device does not count), ambiguous registry rows, a mark
/// belonging to another source, or a kept copy with an S but no mark while a
/// trashed copy carries one. The cloud tombstone is a separate step: the trash
/// log goes to `wimm-cli sync tombstone-trash --apply --from-log`.
public enum ExactDuplicateMerge {
    public struct Options: Sendable {
        public var recordings: URL
        public var agentState: URL
        /// The secretary workspace root (`_ME`); nil reads no registry (dry run only).
        public var workspace: URL?
        public var backupDirectory: URL
        public var apply: Bool
        public var limit: Int?
        public var now: Date

        public init(recordings: URL = FileStore.recordingsDirectory(),
                    agentState: URL = StoragePaths.baseDirectory().appendingPathComponent("AgentState"),
                    workspace: URL?, backupDirectory: URL, apply: Bool, limit: Int? = nil, now: Date = Date()) {
            self.recordings = recordings; self.agentState = agentState; self.workspace = workspace
            self.backupDirectory = backupDirectory; self.apply = apply; self.limit = limit; self.now = now
        }
    }

    public struct Copy: Sendable, Equatable {
        public let name: String
        /// The live registry row's S, if any.
        public let source: String?
        /// Registry status, else the mark's.
        public let status: String?
        public let marked: Bool
    }

    public enum Outcome: Sendable, Equatable {
        case wouldMerge
        case merged
        case skipped(String)
        case failed(String)
    }

    public struct Row: Sendable {
        public let keep: Copy
        public let drop: [Copy]
        public let outcome: Outcome
    }

    public struct Report: Sendable {
        public var rows: [Row] = []
        /// `trash_log.json` for the tombstone step; nil in a dry run or when nothing moved.
        public var trashLog: URL?
    }

    struct Group {
        let keep: Copy
        let drop: [Copy]
    }

    // MARK: - Finding groups

    /// Listed notes (`FileRepository` anchors) grouped by identical file bytes.
    static func identicalGroups(in recordings: URL) async -> [[URL]] {
        let notes = await FileRepository(directory: recordings).recordings()
            .filter { $0.deletingLastPathComponent().standardizedFileURL.path == recordings.standardizedFileURL.path }
        var bySize: [Int: [URL]] = [:]
        for url in notes {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 else { continue }
            bySize[size, default: []].append(url)
        }
        var groups: [[URL]] = []
        for (_, urls) in bySize where urls.count > 1 {
            var byHash: [String: [URL]] = [:]
            for url in urls {
                guard let hash = fileDigest(url) else { continue }
                byHash[hash, default: []].append(url)
            }
            groups += byHash.values.filter { $0.count > 1 }
        }
        return groups.map { $0.sorted { $0.lastPathComponent < $1.lastPathComponent } }
            .sorted { $0[0].lastPathComponent < $1[0].lastPathComponent }
    }

    static func fileDigest(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Run

    public static func run(options: Options) async throws -> Report {
        var report = Report()
        let marks = try AgentMarkStore(directory: options.agentState).marks()
        let registry = options.workspace.flatMap { VoiceMemosMerge.loadRegistry($0) }
        let rows = registry.map { VoiceMemosMerge.registryRows($0) } ?? []

        var eligible: [Group] = []
        for urls in await identicalGroups(in: options.recordings) {
            if let limit = options.limit, eligible.count >= limit { break }
            let (group, skip) = prepare(urls, marks: marks, registryRows: rows, hasRegistry: registry != nil)
            if let skip {
                report.rows.append(Row(keep: group.keep, drop: group.drop, outcome: .skipped(skip)))
            } else {
                eligible.append(group)
            }
        }
        guard options.apply else {
            report.rows += eligible.map { Row(keep: $0.keep, drop: $0.drop, outcome: .wouldMerge) }
            return report
        }
        guard let workspace = options.workspace else {
            report.rows += eligible.map { Row(keep: $0.keep, drop: $0.drop, outcome: .failed("--workspace is required to apply")) }
            return report
        }
        guard !eligible.isEmpty else { return report }

        let fm = FileManager.default
        let stamp = VoiceMemosMerge.stamp(options.now)
        let backup = options.backupDirectory.appendingPathComponent("dedupe-exact-\(stamp)", isDirectory: true)
        do {
            try fm.createDirectory(at: backup, withIntermediateDirectories: true)
            try VoiceMemosMerge.backupFile(options.agentState.appendingPathComponent("marks.json"), into: backup)
            for group in eligible {
                for copy in [group.keep] + group.drop {
                    try VoiceMemosMerge.backupFile(sidecar(options.recordings, copy.name), into: backup)
                }
            }
        } catch {
            report.rows += eligible.map { Row(keep: $0.keep, drop: $0.drop, outcome: .failed("backup failed: \(error)")) }
            return report
        }

        // Marks of the trashed copies, then the workspace in one coordinated step.
        do {
            var dropped: [String: AgentMarkStore.Mark?] = [:]
            for group in eligible { for copy in group.drop where marks[copy.name] != nil { dropped[copy.name] = .some(nil) } }
            try patchWorkspace(eligible, workspace: workspace, options: options, stamp: stamp)
            if !dropped.isEmpty { try AgentMarkStore(directory: options.agentState).update(dropped) }
        } catch {
            report.rows += eligible.map { Row(keep: $0.keep, drop: $0.drop, outcome: .failed("bookkeeping failed, nothing trashed: \(error)")) }
            return report
        }

        // The copies to Trash; the log is rewritten after every move.
        let logURL = backup.appendingPathComponent("trash_log.json")
        var log: [[String]] = []
        for group in eligible {
            var failed: [String] = []
            for copy in group.drop {
                let url = options.recordings.appendingPathComponent(copy.name)
                if let trashed = RecordingTrashSupport.moveToTrash(file: url) {
                    log.append([url.path, trashed.path])
                } else {
                    failed.append(copy.name)
                }
            }
            if !log.isEmpty { try? VoiceMemosMerge.writeTrashLog(log, to: logURL) }
            report.rows.append(Row(keep: group.keep, drop: group.drop,
                                   outcome: failed.isEmpty ? .merged : .failed("could not move to Trash: \(failed.joined(separator: ", "))")))
        }
        if !log.isEmpty { report.trashLog = logURL }
        return report
    }

    // MARK: - Checks (no writes)

    static func copy(_ url: URL, marks: [String: AgentMarkStore.Mark], rows: [[String: Any]]) -> Copy {
        let name = url.lastPathComponent
        let live = liveRows(rows, name: name)
        let row = live.count == 1 ? live[0] : nil
        let mark = marks[name]
        return Copy(name: name, source: row?["source_id"] as? String,
                    status: (row?["status"] as? String) ?? mark?.status.rawValue, marked: mark != nil)
    }

    static func prepare(_ urls: [URL], marks: [String: AgentMarkStore.Mark], registryRows rows: [[String: Any]],
                        hasRegistry: Bool) -> (group: Group, skip: String?) {
        var copies = urls.map { copy($0, marks: marks, rows: rows) }
        copies.sort { a, b in
            if (a.source != nil) != (b.source != nil) { return a.source != nil }
            let ra = rank(a.status), rb = rank(b.status)
            if ra != rb { return ra > rb }
            let da = FileStore.recordingDateFromFileName(URL(fileURLWithPath: a.name))
            let db = FileStore.recordingDateFromFileName(URL(fileURLWithPath: b.name))
            switch (da, db) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name < b.name
            }
        }
        let keep = copies[0], drop = Array(copies.dropFirst())
        let group = Group(keep: keep, drop: drop)
        for url in urls where liveRows(rows, name: url.lastPathComponent).count > 1 {
            return (group, "\(url.lastPathComponent): several live registry rows")
        }
        let recordings = urls[0].deletingLastPathComponent()
        let kept = VoiceMemosMerge.readDict(sidecar(recordings, keep.name)) ?? [:]
        for copy in drop {
            let dict = VoiceMemosMerge.readDict(sidecar(recordings, copy.name)) ?? [:]
            if !same(meaningfulOrigin(dict["origin"]), meaningfulOrigin(kept["origin"])) {
                return (group, "\(copy.name): origin differs from the kept copy")
            }
            if let mark = marks[copy.name], let source = mark.source, source != copy.source, source != keep.source {
                return (group, "\(copy.name): its mark belongs to \(source)")
            }
            if copy.marked, !keep.marked, keep.source != nil {
                return (group, "kept \(keep.name) has \(keep.source!) but no mark; \(copy.name) is marked")
            }
        }
        if hasRegistry, drop.contains(where: { $0.source != nil }), keep.source == nil {
            return (group, "a trashed copy has an S but the kept one has none")
        }
        return (group, nil)
    }

    /// `origin` without the capture device: which phone a copy came through
    /// says nothing about the note, a reply anchor does.
    static func meaningfulOrigin(_ value: Any?) -> Any? {
        guard var origin = value as? [String: Any] else { return value }
        origin["device"] = nil
        origin["platform"] = nil
        return origin.isEmpty ? nil : origin
    }

    static func rank(_ status: String?) -> Int {
        switch status {
        case "applied": return 4
        case "pending": return 3
        case "noise": return 2
        case "failed": return 1
        default: return 0
        }
    }

    static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return NSDictionary(dictionary: ["v": x]).isEqual(to: ["v": y])
        default: return false
        }
    }

    // MARK: - Workspace

    static func baseName(_ name: String) -> String { (name as NSString).deletingPathExtension }

    static func rowMatches(_ row: [String: Any], name: String) -> Bool {
        let base = baseName(name)
        if let path = row["path"] as? String, (path as NSString).lastPathComponent == "\(base).meta.json" { return true }
        if let file = row["note_file"] as? String, (file as NSString).lastPathComponent == name { return true }
        return false
    }

    static func liveRows(_ rows: [[String: Any]], name: String) -> [[String: Any]] {
        rows.filter { !SecretaryBookkeeping.flag($0["removed_from_wimm"]) && rowMatches($0, name: name) }
    }

    static func patchWorkspace(_ groups: [Group], workspace: URL, options: Options, stamp: String) throws {
        let docs = workspace.appendingPathComponent("docs", isDirectory: true)
        let registryURL = docs.appendingPathComponent("me_structured.sources.json")
        let documentURL = docs.appendingPathComponent("me_structured.md")
        let historyURL = docs.appendingPathComponent("wimm/history.md")
        let backups = docs.appendingPathComponent(".backups", isDirectory: true)
        let tag = "\(stamp)-before-dedupe-exact"
        let moving = groups.flatMap { group in group.drop.filter { $0.source != nil }.map { (group, $0) } }
        guard !moving.isEmpty else { return }

        let registryData = try Data(contentsOf: registryURL)
        let patch = try SecretaryJSONPatch(registryData)
        let members = try patch.members(0..<registryData.count)
        guard let range = members.first(where: { $0.key == "sources" })?.value else { throw VoiceMemosMerge.Failure("registry has no sources") }
        let spans = try patch.elements(range)
        guard let root = try JSONSerialization.jsonObject(with: registryData) as? [String: Any],
              let rows = root["sources"] as? [[String: Any]], rows.count == spans.count else {
            throw VoiceMemosMerge.Failure("registry shape changed")
        }
        let day = VoiceMemosMerge.isoDay(options.now)
        var edits: [(Range<Int>, Data)] = []
        for (group, copy) in moving {
            guard let index = rows.firstIndex(where: {
                $0["source_id"] as? String == copy.source && !SecretaryBookkeeping.flag($0["removed_from_wimm"]) && rowMatches($0, name: copy.name)
            }) else { throw VoiceMemosMerge.Failure("row \(copy.source!) for \(copy.name) changed") }
            var row = rows[index]
            let previousPath = row["path"] as? String
            if let path = previousPath {
                row["path"] = ((path as NSString).deletingLastPathComponent as NSString)
                    .appendingPathComponent("\(baseName(group.keep.name)).meta.json")
            }
            if row["previous_path"] == nil, let previousPath { row["previous_path"] = previousPath }
            if let kept = group.keep.source {
                var merged = row["merged_with"] as? [String] ?? []
                if !merged.contains(kept) { merged.append(kept) }
                row["merged_with"] = merged
            }
            let reason = "Побайтно тот же файл, что \(group.keep.name)\(group.keep.source.map { " (\($0))" } ?? ""); копия убрана в корзину"
            var removed: [String: Any] = ["date": day, "reason": reason]
            if let meta = VoiceMemosMerge.readDict(sidecar(options.recordings, copy.name)),
               let id = (meta["recordingId"] ?? meta["syncId"]) as? String { removed["recording_id"] = id }
            row["removed_from_wimm"] = removed
            var record: [String: Any] = ["date": day, "kept_note": group.keep.name, "trashed_note": copy.name]
            if let kept = group.keep.source { record["merged_into"] = kept }
            if let previousPath { record["previous_path"] = previousPath }
            row["exact_duplicate_merge"] = record
            edits.append((spans[index], try SecretaryJSONPatch.encode(row, indent: patch.indentation(at: spans[index].lowerBound))))
        }
        let newRegistry = try patch.applying(edits)

        // `[S…]:` definitions name the sidecar raw or percent-encoded.
        func variants(_ base: String) -> [String] {
            let file = "\(base).meta.json"
            let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file
            return encoded == file ? [file] : [encoded, file]
        }
        func relink(_ url: URL) throws -> String? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let text = try String(contentsOf: url, encoding: .utf8)
            var lines = text.components(separatedBy: "\n")
            var changed = false
            for index in lines.indices where lines[index].hasPrefix("[S") {
                for (group, copy) in moving {
                    guard let source = copy.source, lines[index].hasPrefix("[\(source)]:") else { continue }
                    let from = variants(baseName(copy.name)), to = variants(baseName(group.keep.name))
                    for (i, variant) in from.enumerated() where lines[index].hasSuffix("/" + variant) {
                        lines[index] = String(lines[index].dropLast(variant.count)) + to[min(i, to.count - 1)]
                        changed = true
                        break
                    }
                }
            }
            return changed ? lines.joined(separator: "\n") : nil
        }
        let document = try relink(documentURL)
        let history = try relink(historyURL)

        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        try VoiceMemosMerge.copy(registryURL, to: backups.appendingPathComponent("me_structured.sources.\(tag).json"))
        if document != nil { try VoiceMemosMerge.copy(documentURL, to: backups.appendingPathComponent("me_structured.\(tag).md")) }
        if history != nil { try VoiceMemosMerge.copy(historyURL, to: backups.appendingPathComponent("wimm-history.\(tag).md")) }
        try newRegistry.write(to: registryURL, options: .atomic)
        if let document { try Data(document.utf8).write(to: documentURL, options: .atomic) }
        if let history { try Data(history.utf8).write(to: historyURL, options: .atomic) }
    }

    static func sidecar(_ recordings: URL, _ name: String) -> URL {
        FileStore.metadataURL(forRecordingURL: recordings.appendingPathComponent(name))
    }
}
