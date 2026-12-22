import CryptoKit
import Foundation
import WimmDomain

/// One note = one media, the second old form: `{base}_Attach_*` files beside a
/// note that no sidecar names (the old Wimm Mac app's clipboard texts and PDF
/// copies, older iPhone builds' capture photos, and sync, which carried both
/// between devices). This is the only code that knows the name form; nothing
/// else groups a file with a note by its name.
///
/// Per file, in name order:
/// - `duplicate`: byte-identical to the note's own file, or to a file this run
///   keeps → removed (moved into the backup folder when one is given);
/// - `promote`: the note has no media of its own → it becomes `{base}.<ext>`.
///   A document whose page preview an earlier split promoted (`splitPromoted`)
///   takes that place too, so the preview is a preview again;
/// - `split`: anything else → a note of its own, named like
///   `AttachmentSplitMigration`'s (`Wimm_<parent time + n s>_<id>`), with
///   `splitFrom`, linked from a text parent (`[[…]]`) and given the parent's
///   settled secretary mark (`SplitMarkInheritance`);
/// - `left`: no parent sidecar and no copy elsewhere, or a type the library
///   does not list → reported, untouched.
///
/// A note whose shown file changes (promote, or its old anchor removed) keeps
/// its secretary mark: marks are keyed by the file name. Sidecars are written
/// through `FileStore.mutateSidecar` only. A file is removed only after a
/// byte comparison with the copy that stays. Dry-run unless `apply`; a library
/// run needs a backup folder. A run stopped at any point resumes: a split
/// note's id comes from the file name, so the next run finds it again.
public enum AttachFileSplit {
    public static let tool = "split-attach-files"
    public static let version = 1
    /// The name form's marker. Spelled here only.
    static let marker = "_Attach_"

    public struct Item: Codable, Sendable, Equatable {
        public var file: String
        public var parentSidecar: String?
        public var parentFile: String?
        /// duplicate, promote, split, left
        public var action: String
        public var target: String?
        /// Why a file is left, or what a duplicate equals.
        public var reason: String?
        /// appended, present, non-text-parent, promoted, none
        public var link: String
        /// "old → new" when the note's secretary mark moved with its file.
        public var markMoved: String?
        public var error: String?
    }

    public struct Report: Codable, Sendable {
        public var tool = AttachFileSplit.tool
        public var version = AttachFileSplit.version
        public var dryRun: Bool
        public var library: String
        public var startedAt: String
        public var finishedAt: String = ""
        public var backupDirectory: String?
        public var items: [Item] = []
        public var byAction: [String: Int] = [:]
        /// Split notes that took their parent's settled mark; nil in a dry run.
        public var marksInherited: Int?
        /// Marks left on old-form files that are gone (`moveLeftMarks`); planned in a dry run.
        public var markMoves: [MarkMove] = []
        public var failed: Int { items.filter { $0.error != nil }.count }
    }

    /// A mark on a gone old-form file: `to` is where it moves, or `reason` why it stays.
    public struct MarkMove: Codable, Sendable, Equatable {
        public var from: String
        public var to: String?
        public var reason: String?
    }

    public enum Failure: LocalizedError {
        case backupRequired
        public var errorDescription: String? { "Applying the split needs a backup directory." }
    }

    // MARK: - Entry points

    /// Every `{base}_Attach_*` file in `Recordings/`.
    public static func run(apply: Bool, backupDirectory: URL?, library: URL = StoragePaths.baseDirectory(),
                           now: Date = Date()) throws -> Report {
        if apply, backupDirectory == nil { throw Failure.backupRequired }
        // Marks follow the files this moves, so nothing moves while they cannot be read.
        _ = try AgentMarkStore(directory: library.appendingPathComponent("AgentState", isDirectory: true)).marks()
        let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: recordings.path).sorted()
        var report = Report(dryRun: !apply, library: library.path, startedAt: ISO8601.string(from: now),
                            backupDirectory: backupDirectory?.path)
        var groups: [String: [String]] = [:]
        for name in names {
            guard let range = name.range(of: marker), !name.hasSuffix(".meta.json"),
                  !name.hasSuffix(".metadata.json") else { continue }
            groups[String(name[..<range.lowerBound]), default: []].append(name)
        }
        let context = Context(recordings: recordings, library: library, names: names, backup: backupDirectory,
                              apply: apply, now: now)
        for base in groups.keys.sorted() {
            report.items += process(base: base, files: groups[base]!.map { recordings.appendingPathComponent($0) },
                                    context: context)
        }
        for item in report.items { report.byAction[item.action, default: 0] += 1 }
        report.markMoves = try moveLeftMarks(recordings: recordings, library: library, apply: apply)
        if apply {
            let written = Set(report.items.filter { $0.action == "split" && $0.error == nil }
                .compactMap { $0.target.map { ($0 as NSString).lastPathComponent } })
            if !written.isEmpty {
                let inherited = try SplitMarkInheritance.run(library: library, apply: true, only: written, now: now)
                report.marksInherited = inherited.inheritedStatus.values.reduce(0, +)
            }
        }
        report.finishedAt = ISO8601.string(from: Date())
        return report
    }

    /// Files sync has just installed beside `primary` as the bundle's
    /// attachments: another device still holds them in the old form. Applied
    /// at once, nothing to back up; a duplicate is only that device's echo.
    /// Never throws: a file that cannot be split stays for `notes split-attachments`.
    @discardableResult
    public static func splitInstalled(_ files: [URL], primary: URL,
                                      library: URL = StoragePaths.baseDirectory()) -> [Item] {
        guard !files.isEmpty else { return [] }
        let recordings = primary.deletingLastPathComponent()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []).sorted()
        let context = Context(recordings: recordings, library: library, names: names, backup: nil,
                              apply: true, now: Date())
        let base = primary.deletingPathExtension().lastPathComponent
        let items = process(base: base, files: files, context: context)
        let written = Set(items.filter { $0.action == "split" && $0.error == nil }
            .compactMap { $0.target.map { ($0 as NSString).lastPathComponent } })
        if !written.isEmpty {
            _ = try? SplitMarkInheritance.run(library: library, apply: true, only: written)
        }
        return items
    }

    /// Marks are keyed by file name, and the old listing showed a note `{base}` by
    /// its `{base}_Attach_…` file. When a split made another file the note's own
    /// (`AttachmentSplitMigration`'s promote, 2026-11-21: 179 marks), the mark stayed
    /// on a name that no longer exists, so the note looked unread and its registry
    /// source failed the pass check. Such a mark moves, unchanged, to the file note
    /// `{base}` shows now, never over a mark and never when one note has several.
    /// Marks only; dry-run unless `apply`.
    @discardableResult
    public static func moveLeftMarks(recordings: URL, library: URL, apply: Bool,
                                     bases: Set<String>? = nil) throws -> [MarkMove] {
        let store = AgentMarkStore(directory: library.appendingPathComponent("AgentState", isDirectory: true))
        let marks = try store.marks()
        var left: [String: [String]] = [:]
        for name in marks.keys {
            guard let range = name.range(of: marker) else { continue }
            let base = String(name[..<range.lowerBound])
            if let bases, !bases.contains(base) { continue }
            guard !FileManager.default.fileExists(atPath: recordings.appendingPathComponent(name).path) else { continue }
            left[base, default: []].append(name)
        }
        var moves: [MarkMove] = []
        var changes: [String: AgentMarkStore.Mark?] = [:]
        for base in left.keys.sorted() {
            let names = left[base]!.sorted()
            guard names.count == 1, let old = names.first else {
                moves += names.map { MarkMove(from: $0, reason: "several marks for one note") }
                continue
            }
            guard let now = anchor(base: base, extra: [], recordings: recordings)?.lastPathComponent else {
                moves.append(MarkMove(from: old, reason: "note has no file")); continue
            }
            guard marks[now] == nil else {
                moves.append(MarkMove(from: old, reason: "\(now) already has a mark")); continue
            }
            changes[old] = .some(nil)
            changes[now] = marks[old]
            moves.append(MarkMove(from: old, to: now))
        }
        if apply, !changes.isEmpty { try store.update(changes) }
        return moves
    }

    /// Whether `name` is an old-form file of the note `base`. Lost-media
    /// conversion asks, so a sidecar whose media is such a file waits for the split.
    static func belongs(_ name: String, to base: String) -> Bool { name.hasPrefix(base + marker) }

    /// Whether any file of the old form is left (one directory listing).
    public static func hasFiles(library: URL = StoragePaths.baseDirectory()) -> Bool {
        let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []
        return names.contains { $0.contains(marker) && !$0.hasSuffix(".meta.json") && !$0.hasSuffix(".metadata.json") }
    }

    // MARK: - One note

    struct Context {
        let recordings: URL
        let library: URL
        let names: [String]
        let backup: URL?
        let apply: Bool
        let now: Date
    }

    private struct Plan {
        var item: Item
        var source: URL
        var target: URL?
        /// For a duplicate: the file it equals.
        var original: URL?
    }

    static func process(base: String, files: [URL], context: Context) -> [Item] {
        let fm = FileManager.default
        let recordings = context.recordings
        let sidecar = [base + ".meta.json", base + ".metadata.json"].map { recordings.appendingPathComponent($0) }
            .first { fm.fileExists(atPath: $0.path) }
        let json: [String: Any] = sidecar.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let sidecarName = sidecar?.lastPathComponent
        let primary = AttachmentSplitMigration.primaryFile(base: base, in: recordings)
        let previousAnchor = anchor(base: base, extra: files, recordings: recordings)
        let promotedSource = ((json[AttachmentSplitMigration.promotedKey] as? [String: Any])?["source"] as? String)
            .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        let parentDate = FileStore.recordingDateFromFileName(recordings.appendingPathComponent(base + ".x"))
            ?? (json[RecordingIdentity.createdAtMetadataKey] as? String).flatMap(ISO8601.date(from:))
            ?? primary.flatMap { try? fm.attributesOfItem(atPath: $0.path)[.creationDate] as? Date }
            ?? Date(timeIntervalSince1970: 0)

        var kept: [URL] = primary.map { [$0] } ?? []
        var hasPrimary = primary != nil
        var position = 0
        var plans: [Plan] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let item = Item(file: file.lastPathComponent, parentSidecar: sidecarName,
                            parentFile: primary?.lastPathComponent, action: "left", link: "none")
            var plan = Plan(item: item, source: file)
            guard fm.fileExists(atPath: file.path) else {
                plan.item.reason = "missing"; plans.append(plan); continue
            }
            if let same = kept.first(where: { identical($0, file) }) {
                plan.item.action = "duplicate"; plan.original = same
                plan.item.reason = "same as \(same.lastPathComponent)"
                plans.append(plan); continue
            }
            guard let ext = AttachmentSplitMigration.targetExtension(for: file) else {
                plan.item.reason = "unsupported"; plans.append(plan); continue
            }
            guard sidecarName != nil else {
                if let same = copyElsewhere(of: file, names: context.names, recordings: recordings) {
                    plan.item.action = "duplicate"; plan.original = same
                    plan.item.reason = "same as \(same.lastPathComponent)"
                } else {
                    plan.item.reason = "no-parent"
                }
                plans.append(plan); continue
            }
            let stem = file.deletingPathExtension().lastPathComponent
            let ownPreview = primary.map { LibraryImageInventory.isImage($0) && $0.deletingPathExtension()
                .lastPathComponent == base } ?? false
            let promotedTarget = recordings.appendingPathComponent(base + "." + ext.lowercased())
            if ownPreview, promotedSource == stem, !LibraryImageInventory.isImage(file),
               !fm.fileExists(atPath: promotedTarget.path) {
                // Its page preview stood in for it; the document takes its place back.
                plan.item.action = "promote"; plan.target = promotedTarget
            } else if !hasPrimary, !fm.fileExists(atPath: promotedTarget.path) {
                hasPrimary = true
                plan.item.action = "promote"; plan.target = promotedTarget
            } else {
                position += 1
                plan.item.action = "split"
                plan.target = AttachmentSplitMigration.childURL(
                    parentSidecar: sidecarName!, attachmentID: fileID(file).uuidString,
                    date: parentDate.addingTimeInterval(TimeInterval(position)), extension: ext, in: recordings)
            }
            plan.item.target = plan.target.map { AttachmentSplitMigration.relativePath($0, library: context.library) }
            kept.append(file)
            plans.append(plan)
        }

        // A text parent gets one `[[link]]` per split note.
        let body: String? = primary.flatMap { NoteContent.load(anchor: $0, sidecar: [:]).fileText }
        var links: [AttachmentSplitMigration.Link] = []
        for index in plans.indices {
            switch plans[index].item.action {
            case "promote": plans[index].item.link = "promoted"
            case "split":
                if body == nil { plans[index].item.link = "non-text-parent"; continue }
                let relative = AttachmentSplitMigration.relativePath(plans[index].source, library: context.library)
                links.append(.init(index: index, childBase: plans[index].target!.deletingPathExtension().lastPathComponent,
                                   sourcePaths: [relative, plans[index].source.lastPathComponent], journalPrompt: nil))
            default: break
            }
        }
        var newBody: String?
        var newRefined: String?
        if let body, !links.isEmpty {
            let result = AttachmentSplitMigration.linkedBody(body, links: links)
            for (index, outcome) in result.outcomes { plans[index].item.link = outcome }
            if result.text != body { newBody = result.text }
            if let refined = (json["noteCard"] as? [String: Any])?["refined_text"] as? String {
                let linked = AttachmentSplitMigration.linkedBody(refined, links: links).text
                if linked != refined { newRefined = linked }
            }
        }

        let changing = plans.contains { ["duplicate", "promote", "split"].contains($0.item.action) }
        guard context.apply, changing else { return plans.map(\.item) }

        // Apply: backups → split sidecars → links → moves → duplicates → mark.
        do {
            if let backup = context.backup {
                try AttachmentSplitMigration.backUpFiles([sidecar, body == nil ? nil : primary].compactMap { $0 },
                                                         to: backup)
            }
        } catch {
            return plans.map { var item = $0.item; item.error = error.localizedDescription; return item }
        }
        var sidecarsReady = true
        for index in plans.indices where plans[index].item.action == "split" {
            do {
                try writeChildSidecar(for: plans[index], parentSidecar: sidecar!, parentJSON: json,
                                      library: context.library, now: context.now)
            } catch {
                plans[index].item.error = error.localizedDescription
                sidecarsReady = false
            }
        }
        if sidecarsReady, let primary, newBody != nil || newRefined != nil {
            do {
                if let newBody { try Data(newBody.utf8).write(to: primary, options: .atomic) }
                if let newRefined, let sidecar {
                    try FileStore.mutateSidecar(at: sidecar) { meta in
                        guard var card = meta["noteCard"] as? [String: Any] else { return false }
                        card["refined_text"] = newRefined
                        meta["noteCard"] = card
                        return true
                    }
                }
            } catch {
                for link in links { plans[link.index].item.error = error.localizedDescription }
            }
        } else if !sidecarsReady {
            for link in links where plans[link.index].item.error == nil { plans[link.index].item.link = "pending" }
        }
        for index in plans.indices where ["promote", "split"].contains(plans[index].item.action)
            && plans[index].item.error == nil && plans[index].item.link != "pending" {
            do {
                try move(plans[index].source, to: plans[index].target!)
                if plans[index].item.action == "promote", let sidecar {
                    try recordPromotion(plans[index], sidecar: sidecar, now: context.now)
                }
            } catch {
                plans[index].item.error = error.localizedDescription
            }
        }
        for index in plans.indices where plans[index].item.action == "duplicate" {
            do {
                try removeDuplicate(plans[index], plans: plans, backup: context.backup)
            } catch {
                plans[index].item.error = error.localizedDescription
            }
        }
        if let moved = moveMark(base: base, previousAnchor: previousAnchor, files: files,
                                promotedSource: promotedSource, recordings: recordings, library: context.library),
           let index = plans.firstIndex(where: { $0.item.action == "promote" }) ?? plans.indices.first {
            plans[index].item.markMoved = moved
        }
        return plans.map(\.item)
    }

    // MARK: - Steps

    private static func writeChildSidecar(for plan: Plan, parentSidecar: URL, parentJSON: [String: Any],
                                          library: URL, now: Date) throws {
        let target = plan.target!
        let id = fileID(plan.source).uuidString
        let childSidecar = FileStore.metadataURL(forRecordingURL: target)
        try FileStore.mutateSidecar(at: childSidecar) { meta in
            if let split = meta[AttachmentSplitMigration.splitFromKey] as? [String: Any] {
                guard (split["attachmentID"] as? String)?.uppercased() == id,
                      split["parentSidecar"] as? String == parentSidecar.lastPathComponent else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: childSidecar.path])
                }
                return false
            }
            guard meta.isEmpty else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: childSidecar.path])
            }
            let identity = AttachmentSplitMigration.childIdentity(parentSidecar: parentSidecar.lastPathComponent,
                                                                  attachmentID: id, target: target)
            meta[RecordingIdentity.metadataKey] = identity.id.uuidString
            meta[RecordingIdentity.createdAtMetadataKey] = ISO8601.string(from: identity.createdAt)
            for key in ["schema", "importSource", "origin"] where parentJSON[key] != nil { meta[key] = parentJSON[key] }
            meta[AttachmentSplitMigration.splitFromKey] = [
                "parentSidecar": parentSidecar.lastPathComponent,
                "attachmentID": id,
                "source": AttachmentSplitMigration.relativePath(plan.source, library: library),
                "file": target.lastPathComponent,
                "at": ISO8601.string(from: now),
                "tool": "\(tool)/\(version)",
            ]
            return true
        }
    }

    /// Moves a file into its new place. A byte-identical file already there is
    /// this file from an earlier run (sync brought it back): the echo goes.
    private static func move(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        if fm.fileExists(atPath: target.path) {
            guard fm.contentsEqual(atPath: source.path, andPath: target.path) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
            try fm.removeItem(at: source)
        } else {
            try fm.moveItem(at: source, to: target)
        }
    }

    private static func recordPromotion(_ plan: Plan, sidecar: URL, now: Date) throws {
        try FileStore.mutateSidecar(at: sidecar) { meta in
            guard meta[AttachmentSplitMigration.promotedKey] == nil else { return false }
            meta[AttachmentSplitMigration.promotedKey] = [
                "attachmentID": fileID(plan.source).uuidString,
                "source": "Recordings/" + plan.source.lastPathComponent,
                "file": plan.target!.lastPathComponent,
                "at": ISO8601.string(from: now),
                "tool": "\(tool)/\(version)",
            ]
            return true
        }
    }

    /// Removes a duplicate only while the file it equals is still there with
    /// the same bytes (at its new place, if this run moved it).
    private static func removeDuplicate(_ plan: Plan, plans: [Plan], backup: URL?) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: plan.source.path), let original = plan.original else { return }
        let moved = plans.first { $0.source == original && $0.item.error == nil }?.target
        let current = [moved, original].compactMap { $0 }.first { fm.fileExists(atPath: $0.path) }
        guard let current, identical(current, plan.source) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: original.path])
        }
        if let backup {
            let folder = backup.appendingPathComponent("duplicates", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(plan.source.lastPathComponent)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: plan.source) }
            else { try fm.moveItem(at: plan.source, to: destination) }
        } else {
            try fm.removeItem(at: plan.source)
        }
    }

    /// Marks are keyed by the note's file: when the file the listing shows for
    /// this note changed, the mark of its old file (or of another old-form file
    /// that stood for it, or of the preview a split promoted) follows. Never
    /// over an existing mark, never when the shown file stayed the same.
    private static func moveMark(base: String, previousAnchor: URL?, files: [URL], promotedSource: String?,
                                 recordings: URL, library: URL) -> String? {
        guard let now = anchor(base: base, extra: [], recordings: recordings)?.lastPathComponent,
              now != previousAnchor?.lastPathComponent else { return nil }
        let store = AgentMarkStore(directory: library.appendingPathComponent("AgentState", isDirectory: true))
        guard let marks = try? store.marks(), marks[now] == nil else { return nil }
        let promoted = marks.keys.filter { key in
            promotedSource.map { (key as NSString).deletingPathExtension == $0 } ?? false
        }.sorted()
        let candidates = [previousAnchor?.lastPathComponent].compactMap { $0 }
            + files.map(\.lastPathComponent).sorted() + promoted
        guard let old = candidates.first(where: { $0 != now && marks[$0] != nil }), let mark = marks[old] else { return nil }
        do { try store.update([old: nil, now: mark]) } catch { return nil }
        return "\(old) → \(now)"
    }

    // MARK: - Helpers

    /// The file the note list shows for `base` (`FileRepository.anchor`), with
    /// `extra` files counted as the note's own.
    static func anchor(base: String, extra: [URL], recordings: URL) -> URL? {
        let fm = FileManager.default
        var group = Set(extra.filter { fm.fileExists(atPath: $0.path) && FileRepository.isListed($0) })
        let exts = FileStore.supportedAudioExtensions.union(FileStore.supportedDocumentExtensions)
        for ext in exts {
            let url = recordings.appendingPathComponent(base + "." + ext)
            if fm.fileExists(atPath: url.path), FileRepository.isListed(url) { group.insert(url) }
        }
        let sorted = group.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return sorted.isEmpty ? nil : FileRepository.anchor(in: sorted, base: base)
    }

    /// A stable id for an old-form file, from its name (the split note's id
    /// and name derive from it, so a stopped run finds its note again).
    static func fileID(_ url: URL) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("attach-file|\(url.lastPathComponent)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func identical(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard a.standardizedFileURL != b.standardizedFileURL,
              let sizeA = (try? fm.attributesOfItem(atPath: a.path))?[.size] as? Int,
              let sizeB = (try? fm.attributesOfItem(atPath: b.path))?[.size] as? Int,
              sizeA == sizeB else { return false }
        return fm.contentsEqual(atPath: a.path, andPath: b.path)
    }

    /// A note's file elsewhere in `Recordings/` with the same bytes (same
    /// extension; another old-form file does not count).
    private static func copyElsewhere(of file: URL, names: [String], recordings: URL) -> URL? {
        let ext = file.pathExtension.lowercased()
        return names.lazy
            .filter { !$0.contains(marker) && ($0 as NSString).pathExtension.lowercased() == ext }
            .map { recordings.appendingPathComponent($0) }
            .first { identical($0, file) }
    }
}
