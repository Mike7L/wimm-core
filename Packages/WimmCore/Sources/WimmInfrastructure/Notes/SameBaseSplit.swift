import CryptoKit
import Foundation
import WimmDomain

/// One note = one media, the third old form: two different media with one base
/// name (`Letter.pdf` + `Letter.docx`) share one `{base}.meta.json`, and the
/// listing (`FileRepository.anchor`) shows only one of them. The same file was
/// imported twice from different folders in two formats; the second import
/// found the first one's sidecar by base and wrote nothing of its own.
///
/// Per group (files of one `canonicalSessionID` that are not derived files):
/// - the **owner** is the file the sidecar describes: the one whose extension
///   matches the sidecar's `sourcePath`, else the one the sync ledger names for
///   the sidecar's sync id. It keeps the sidecar, its sync record and its text.
///   A recording (the listing shows audio) owns the group; an image beside it
///   is its screenshot and is left alone (`left`, "screenshot").
/// - `duplicate`: byte-identical to the owner → moved into the backup folder;
/// - `split`: anything else → `{base}_{ext}.{ext}` with a sidecar of its own
///   (`sameBaseSplit` says where it came from). It gets no mark and no text:
///   nobody has read it yet (`meta backfill-text` extracts it, locally);
/// - `left`: no sidecar, owner unknown, target name taken → reported, untouched.
///
/// The note `{base}` then shows its owner; the secretary mark that sat on the
/// file it showed before moves there (it judged the sidecar's text), never
/// over a mark. Sidecars are written through `FileStore.mutateSidecar` only;
/// the parent sidecar is never written. Dry-run unless `apply`; applying needs
/// a backup folder. A stopped run resumes: the split note's name and id come
/// from the old file name.
public enum SameBaseSplit {
    public static let tool = "split-same-base"
    public static let version = 1
    /// Sidecar key of a split-off note. Not `splitFrom`: `SplitMarkInheritance`
    /// must not give it the parent's mark, which judged another file.
    public static let splitKey = "sameBaseSplit"

    public struct Item: Codable, Sendable, Equatable {
        public var base: String
        public var file: String
        /// The file that keeps the sidecar, and how it was found (sourcePath, ledger, recording).
        public var owner: String?
        public var ownerBy: String?
        /// The file the note list shows for `base` before and after (planned in a dry run).
        public var shownBefore: String?
        public var shownAfter: String?
        /// split, duplicate, left
        public var action: String
        public var target: String?
        public var reason: String?
        /// "old → new" when the note's secretary mark moves with its shown file.
        public var markMoved: String?
        public var error: String?
    }

    public struct Report: Codable, Sendable {
        public var tool = SameBaseSplit.tool
        public var version = SameBaseSplit.version
        public var dryRun: Bool
        public var library: String
        public var startedAt: String
        public var finishedAt: String = ""
        public var backupDirectory: String?
        public var items: [Item] = []
        public var byAction: [String: Int] = [:]
        public var failed: Int { items.filter { $0.error != nil }.count }
    }

    public enum Failure: LocalizedError {
        case backupRequired
        public var errorDescription: String? { "Applying the split needs a backup directory." }
    }

    // MARK: - Entry point

    public static func run(apply: Bool, backupDirectory: URL?, library: URL = StoragePaths.baseDirectory(),
                           now: Date = Date()) throws -> Report {
        if apply, backupDirectory == nil { throw Failure.backupRequired }
        let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
        let urls = try FileManager.default.contentsOfDirectory(atPath: recordings.path)
            .map { recordings.appendingPathComponent($0) }
        var report = Report(dryRun: !apply, library: library.path, startedAt: ISO8601.string(from: now),
                            backupDirectory: backupDirectory?.path)
        let ledger = ledgerFiles(library: library)
        let marks = AgentMarkStore(directory: library.appendingPathComponent("AgentState", isDirectory: true))
        // Marks follow the files this moves, so nothing moves while they cannot be read.
        _ = try marks.marks()
        for group in FileRepository.sessionGroups(urls) {
            let media = group.files.filter { isMedia($0, base: group.base) }
            guard media.count > 1 else { continue }
            report.items += process(base: group.base, group: group.files, media: media, recordings: recordings,
                                    library: library, ledger: ledger, marks: marks,
                                    backup: apply ? backupDirectory : nil, now: now)
        }
        for item in report.items { report.byAction[item.action, default: 0] += 1 }
        report.finishedAt = ISO8601.string(from: Date())
        return report
    }

    /// A file that is a note's media in its own right: named exactly `{base}.<ext>`,
    /// not a preview (`{base}.heic`/`.png`), not `_screenN` or `_micro`/`_mini`.
    static func isMedia(_ url: URL, base: String) -> Bool {
        url.deletingPathExtension().lastPathComponent == base
            && FileRepository.isListed(url)
            && !FileStore.isDerivedPreviewImage(url, sessionBase: base)
    }

    // MARK: - One group

    private static func process(base: String, group: [URL], media: [URL], recordings: URL, library: URL,
                                ledger: [String: String], marks: AgentMarkStore, backup: URL?, now: Date) -> [Item] {
        let fm = FileManager.default
        let sidecar = [base + ".meta.json", base + ".metadata.json"].map { recordings.appendingPathComponent($0) }
            .first { fm.fileExists(atPath: $0.path) }
        let json: [String: Any] = sidecar.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let shownBefore = FileRepository.anchor(in: group, base: base)
        let found = owner(of: media, json: json, shown: shownBefore, ledger: ledger)
        let blank = Item(base: base, file: "", owner: found?.file.lastPathComponent, ownerBy: found?.by,
                         shownBefore: shownBefore?.lastPathComponent, action: "left")

        var items: [Item] = []
        var plans: [(index: Int, source: URL, target: URL?)] = []
        for file in media where file != found?.file {
            var item = blank
            item.file = file.lastPathComponent
            guard sidecar != nil else { item.reason = "no sidecar"; items.append(item); continue }
            guard let owner = found?.file else { item.reason = "owner unknown"; items.append(item); continue }
            if found?.by == "recording", LibraryImageInventory.isImage(file) {
                item.reason = "screenshot"; items.append(item); continue
            }
            if AttachFileSplit.identical(owner, file) {
                item.action = "duplicate"; item.reason = "same as \(owner.lastPathComponent)"
                plans.append((items.count, file, nil)); items.append(item); continue
            }
            let target = targetURL(for: file, base: base, in: recordings)
            let targetSidecar = FileStore.metadataURL(forRecordingURL: target)
            guard !fm.fileExists(atPath: target.path),
                  !fm.fileExists(atPath: targetSidecar.path)
                    || isOwnSplit(targetSidecar, source: file, library: library) else {
                item.reason = "target exists"; item.target = target.lastPathComponent
                items.append(item); continue
            }
            item.action = "split"; item.target = target.lastPathComponent
            plans.append((items.count, file, target)); items.append(item)
        }
        let movedAway = Set(plans.map(\.source))
        let plannedShown = FileRepository.anchor(in: group.filter { !movedAway.contains($0) }, base: base)
        func finish(_ shownAfter: URL?, apply: Bool) -> [Item] {
            for index in items.indices { items[index].shownAfter = shownAfter?.lastPathComponent }
            if let moved = moveMark(from: shownBefore, to: shownAfter, marks: marks, apply: apply),
               let index = plans.first(where: { items[$0.index].error == nil })?.index {
                items[index].markMoved = moved
            }
            return items
        }
        guard let backup, !plans.isEmpty, let sidecar else { return finish(plannedShown, apply: false) }

        // Apply: backup → new sidecars → moves → duplicates → mark.
        do {
            try AttachmentSplitMigration.backUpFiles([sidecar], to: backup)
        } catch {
            for plan in plans { items[plan.index].error = error.localizedDescription }
            return items
        }
        for plan in plans {
            do {
                if let target = plan.target {
                    try writeSidecar(for: target, source: plan.source, parentSidecar: sidecar, parentJSON: json,
                                     library: library, now: now)
                    try fm.moveItem(at: plan.source, to: target)
                } else {
                    let folder = backup.appendingPathComponent("duplicates", isDirectory: true)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent(plan.source.lastPathComponent)
                    guard !fm.fileExists(atPath: destination.path) else {
                        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
                    }
                    try fm.moveItem(at: plan.source, to: destination)
                }
            } catch {
                items[plan.index].error = error.localizedDescription
            }
        }
        return finish(FileRepository.anchor(in: group.filter { fm.fileExists(atPath: $0.path) }, base: base),
                      apply: true)
    }

    /// The file the sidecar describes. A recording owns its group; otherwise
    /// the import's `sourcePath` decides by extension, then the sync ledger.
    static func owner(of media: [URL], json: [String: Any], shown: URL?,
                      ledger: [String: String]) -> (file: URL, by: String)? {
        if let shown, FileStore.supportedAudioExtensions.contains(shown.pathExtension.lowercased()),
           media.contains(shown) {
            return (shown, "recording")
        }
        if let source = json["sourcePath"] as? String {
            let ext = (source as NSString).pathExtension.lowercased()
            let matches = media.filter { $0.pathExtension.lowercased() == ext }
            if !ext.isEmpty, matches.count == 1 { return (matches[0], "sourcePath") }
        }
        for key in ["syncId", RecordingIdentity.metadataKey] {
            guard let id = (json[key] as? String)?.uppercased(), let name = ledger[id] else { continue }
            if let match = media.first(where: { $0.lastPathComponent == name }) { return (match, "ledger") }
        }
        return nil
    }

    /// `{base}_{ext}.{ext}`: keeps the name a person gave the file, and
    /// `canonicalSessionID` never folds it back into `{base}`.
    static func targetURL(for file: URL, base: String, in recordings: URL) -> URL {
        let ext = file.pathExtension.lowercased()
        return recordings.appendingPathComponent("\(base)_\(ext).\(ext)")
    }

    private static func writeSidecar(for target: URL, source: URL, parentSidecar: URL, parentJSON: [String: Any],
                                     library: URL, now: Date) throws {
        let created = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.creationDate] as? Date
        try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: target)) { meta in
            if let split = meta[splitKey] as? [String: Any],
               split["source"] as? String == AttachmentSplitMigration.relativePath(source, library: library) {
                return false  // An earlier run wrote it and stopped before the move.
            }
            guard meta.isEmpty else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
            meta[RecordingIdentity.metadataKey] = noteID(source).uuidString
            if let created { meta[RecordingIdentity.createdAtMetadataKey] = ISO8601.string(from: created) }
            for key in ["schema", "importSource", "origin"] where parentJSON[key] != nil { meta[key] = parentJSON[key] }
            meta[splitKey] = [
                "parentSidecar": parentSidecar.lastPathComponent,
                "source": AttachmentSplitMigration.relativePath(source, library: library),
                "file": target.lastPathComponent,
                "at": ISO8601.string(from: now),
                "tool": "\(tool)/\(version)",
            ]
            return true
        }
    }

    /// Marks are keyed by file name: the note `{base}` was marked under the
    /// file it showed, but the mark judged the sidecar's text, which stays.
    private static func moveMark(from old: URL?, to new: URL?, marks: AgentMarkStore, apply: Bool) -> String? {
        guard let old = old?.lastPathComponent, let new = new?.lastPathComponent, old != new else { return nil }
        guard let all = try? marks.marks(), let mark = all[old], all[new] == nil else { return nil }
        if apply {
            do { try marks.update([old: nil, new: mark]) } catch { return nil }
        }
        return "\(old) → \(new)"
    }

    /// The sidecar this tool wrote for `source` in a run that stopped before the move.
    private static func isOwnSplit(_ sidecar: URL, source: URL, library: URL) -> Bool {
        guard let data = try? Data(contentsOf: sidecar),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let split = json[splitKey] as? [String: Any] else { return false }
        return split["source"] as? String == AttachmentSplitMigration.relativePath(source, library: library)
    }

    // MARK: - Helpers

    /// A stable id for the split-off note, from its old file name.
    static func noteID(_ url: URL) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("same-base|\(url.lastPathComponent)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Sync id (upper case) → file name the sync ledger holds for it. Read only.
    static func ledgerFiles(library: URL) -> [String: String] {
        let url = library.appendingPathComponent("sync/state.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["entries"] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (id, value) in entries {
            guard let path = (value as? [String: Any])?["localRelativePath"] as? String else { continue }
            result[id.uppercased()] = (path as NSString).lastPathComponent
        }
        return result
    }
}
