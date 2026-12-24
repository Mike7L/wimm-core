import Foundation
import WimmDomain
import WimmInfrastructure

/// An explicit user hold on exact sources (`user_exclusion`), set by Wimm so
/// no agent script edits the registry. Preparation reports a held source in
/// `held_sources` and never reads or acknowledges it (`SecretaryPacket`).
///
/// Only existing registry rows are held: the row whose `path` is the note's
/// sidecar. Its `note_file` becomes the named file (with `media_file_history`),
/// because a hold matches by the exact media file. Status, reading evidence
/// and other flags (`wimm_unindexed`) are not touched; releasing the hold is a
/// separate, explicit user decision. Dry run unless `apply`.
public enum SecretaryUserHold {
    /// An active explicit user hold on this registry row, as preparation honours it.
    static func isActive(_ row: [String: Any]) -> Bool {
        guard let hold = row["user_exclusion"] as? [String: Any] else { return false }
        return hold["active"] as? Bool == true && hold["authority"] as? String == "user"
            && hold["scope"] as? String == "source" && hold["resume"] as? String == "explicit_user_release"
            && !(hold["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Notes preparation skips as held (`held_sources`): the exact media file is named by exactly
    /// one active hold whose row points at that note's sidecar. The Rust core counts what waits by the
    /// same rule (`Holds` in `src/registry.rs`), so a hold does not pin the pass boundary; an unreadable
    /// registry holds nothing (the boundary waits).
    static func heldNotes(workspace: SecretaryWorkspace) -> (URL) -> Bool {
        guard let data = try? Data(contentsOf: SecretaryRegistry.url(document: workspace.document)),
              let registry = try? SecretaryRegistry.parse(data) else { return { _ in false } }
        let documentDirectory = workspace.document.deletingLastPathComponent()
        var resolver = SecretaryPathResolver()
        var sidecarByFile: [String: String] = [:]
        for (file, rows) in Dictionary(grouping: registry.rows.filter(isActive), by: { $0["note_file"] as? String ?? "" }) {
            guard !file.isEmpty, rows.count == 1, let raw = rows[0]["path"] as? String,
                  let path = raw.utf8.contains(UInt8(ascii: "%")) ? raw.removingPercentEncoding : raw else { continue }
            sidecarByFile[file] = resolver.resolve(path, relativeTo: documentDirectory)
        }
        guard !sidecarByFile.isEmpty else { return { _ in false } }
        return { url in
            guard let sidecar = sidecarByFile[url.lastPathComponent] else { return false }
            return FileStore.metadataURL(forRecordingURL: url).resolvingSymlinksInPath().path == sidecar
        }
    }

    public struct Report: Codable, Sendable {
        public var runID: String
        public var applied: Bool
        /// source id → held file
        public var held: [String: String] = [:]
        public var alreadyHeld: [String] = []
        public var notInRegistry: [String] = []
        public var ambiguous: [String] = []
        public var registryBackup: String?
    }

    public static func hold(document: URL, files: [String], reason: String, apply: Bool, now: Date = Date()) throws -> Report {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { throw Failure("A hold needs a reason.") }
        let id = SecretaryClock.runID(now) + "-hold"
        let lock = apply ? try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: id) : nil
        defer { lock?.release() }

        let registryURL = workspace.document.deletingPathExtension().appendingPathExtension("sources.json")
        let data = try Data(contentsOf: registryURL)
        let registry = try SecretaryRegistry.parse(data)
        let root = registry.root, sources = registry.rows
        var rowsBySidecar: [String: [[String: Any]]] = [:]
        for row in sources {
            guard let path = (row["path"] as? String)?.removingPercentEncoding,
                  path.hasPrefix("../recordings/"), path.hasSuffix(".meta.json") else { continue }
            rowsBySidecar[String(path.dropFirst("../recordings/".count).dropLast(".meta.json".count)), default: []].append(row)
        }

        let task = SecretaryTask(id: id, kind: .pass, workspace: workspace, threads: [], wimmCLI: "", createdAt: now)
        var report = Report(runID: id, applied: apply)
        var updates: [String: [String: Any]] = [:]
        for file in files {
            let name = (file as NSString).lastPathComponent
            let stem = (name as NSString).deletingPathExtension
            guard name == file, !stem.isEmpty else { report.ambiguous.append(file); continue }
            let rows = rowsBySidecar[stem] ?? []
            guard !rows.isEmpty else { report.notInRegistry.append(name); continue }
            guard rows.count == 1, let row = rows.first, let source = row["source_id"] as? String,
                  updates[source] == nil else { report.ambiguous.append(name); continue }
            if let hold = row["user_exclusion"] as? [String: Any], SecretaryBookkeeping.flag(hold["active"]) {
                report.alreadyHeld.append(source); continue
            }
            var updated = row
            updated["user_exclusion"] = [
                "active": true, "authority": "user", "scope": "source", "resume": "explicit_user_release",
                "reason": reason, "created_at": SecretaryClock.stamp(now),
                "audit": workspace.relative(workspace.runDirectory(id).appendingPathComponent("registry-before-hold.json")),
            ] as [String: Any]
            if row["note_file"] as? String != name {
                var history = row["media_file_history"] as? [[String: Any]] ?? []
                history.append(["run_id": id, "date": SecretaryRegistryRevision.day(now),
                                "previous_file": row["note_file"] ?? NSNull(), "file": name,
                                "reason": "User hold names this file; the hold matches the exact media file. No reading or status change."])
                updated["media_file_history"] = history
                updated["note_file"] = name
            }
            updates[source] = updated
            report.held[source] = name
        }

        guard apply, !updates.isEmpty else { return report }
        let next = try SecretaryRegistryRevision.patched(data: data, original: root, sources: sources, updates: updates, task: task,
                                                         method: "Wimm set explicit user holds (user_exclusion); no reading or status change")
        let directory = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("registry-before-hold.json")
        let audit: [String: Any] = ["run_id": id, "registry_sha256": SecretaryBookkeeping.digest(data),
                                    "sources": sources.filter { ($0["source_id"] as? String).map { updates[$0] != nil } == true }]
        try JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys]).write(to: backup, options: .atomic)
        try SecretaryRegistryRevision.snapshot(data, directory: directory)
        guard try Data(contentsOf: registryURL) == data else { throw Failure("Registry changed while setting holds; nothing applied.") }
        try next.write(to: registryURL, options: .atomic)
        report.registryBackup = workspace.relative(backup)
        return report
    }

    /// Explicit user release (2026-11-14): the named files' active holds become `active: false` with
    /// `released_at`/`release_reason`; the hold record stays for audit and nothing else in the row changes.
    /// Works without the hold run's backup (undo needs it). Dry run unless `apply`.
    /// A boundary that moved past a held note while it was held moves back to it, so the released note
    /// is offered again by the next pass (its mark is kept; preparation decides from the fingerprint).
    public static func release(document: URL, files: [String], reason: String, apply: Bool, now: Date = Date(),
                               marks: AgentMarkStore = AgentMarkStore()) throws -> Report {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { throw Failure("A release needs a reason.") }
        let id = SecretaryClock.runID(now) + "-release"
        let lock = apply ? try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: id) : nil
        defer { lock?.release() }
        let registryURL = workspace.document.deletingPathExtension().appendingPathExtension("sources.json")
        let data = try Data(contentsOf: registryURL)
        let registry = try SecretaryRegistry.parse(data)
        let root = registry.root, sources = registry.rows
        var report = Report(runID: id, applied: apply)
        var updates: [String: [String: Any]] = [:]
        for name in files {
            let rows = sources.filter { $0["note_file"] as? String == name }
            guard rows.count == 1, let row = rows.first, let source = row["source_id"] as? String,
                  var hold = row["user_exclusion"] as? [String: Any] else {
                rows.isEmpty ? report.notInRegistry.append(name) : report.ambiguous.append(name); continue
            }
            guard SecretaryBookkeeping.flag(hold["active"]) else { report.alreadyHeld.append(source); continue }
            hold["active"] = false
            hold["released_at"] = SecretaryClock.stamp(now)
            hold["release_reason"] = reason
            var updated = row
            updated["user_exclusion"] = hold
            updates[source] = updated
            report.held[source] = name
        }
        guard apply, !updates.isEmpty else { return report }
        // Read before anything is written: a released note behind an unmoved boundary would never be offered.
        let pass = try marks.pass()
        let task = SecretaryTask(id: id, kind: .pass, workspace: workspace, threads: [], wimmCLI: "", createdAt: now)
        let next = try SecretaryRegistryRevision.patched(data: data, original: root, sources: sources, updates: updates, task: task,
                                                         method: "Wimm released explicit user holds at the user's request; no reading or status change")
        let directory = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("registry-before-release.json")
        let audit: [String: Any] = ["run_id": id, "registry_sha256": SecretaryBookkeeping.digest(data),
                                    "sources": sources.filter { ($0["source_id"] as? String).map { updates[$0] != nil } == true }]
        try JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys]).write(to: backup, options: .atomic)
        try SecretaryRegistryRevision.snapshot(data, directory: directory)
        guard try Data(contentsOf: registryURL) == data else { throw Failure("Registry changed while releasing holds; nothing applied.") }
        try next.write(to: registryURL, options: .atomic)
        report.registryBackup = workspace.relative(backup)
        let recordings = workspace.root.appendingPathComponent("recordings")
        let earliest = report.held.values.compactMap { LibraryRecallSource.lastChange(of: recordings.appendingPathComponent($0)) }.min()
        if let earliest, let pass, earliest < pass.asOf {
            try marks.setPass(.init(asOf: earliest, cursor: nil,
                                    comment: "moved back to offer notes released from a user hold", setAt: now))
        }
        return report
    }

    /// Explicit user correction (2026-11-14) of a wrong closing `reason` on settled rows: the old text
    /// moves to `reason_history` with the user's note; status, marks and reading evidence stay as they are.
    public static func amendReason(document: URL, files: [String], reason: String, note: String = "",
                                   apply: Bool, now: Date = Date()) throws -> Report {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { throw Failure("An amendment needs the new reason.") }
        let id = SecretaryClock.runID(now) + "-reason"
        let lock = apply ? try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: id) : nil
        defer { lock?.release() }
        let registryURL = workspace.document.deletingPathExtension().appendingPathExtension("sources.json")
        let data = try Data(contentsOf: registryURL)
        let registry = try SecretaryRegistry.parse(data)
        let root = registry.root, sources = registry.rows
        var report = Report(runID: id, applied: apply)
        var updates: [String: [String: Any]] = [:]
        for name in files {
            let rows = sources.filter { $0["note_file"] as? String == name }
            guard rows.count == 1, let row = rows.first, let source = row["source_id"] as? String else {
                rows.isEmpty ? report.notInRegistry.append(name) : report.ambiguous.append(name); continue
            }
            // Only a settled row has a closing reason worth correcting.
            guard ["noise", "applied"].contains(row["status"] as? String ?? ""), row["reason"] is String else {
                report.alreadyHeld.append(source); continue
            }
            var updated = row
            var history = row["reason_history"] as? [[String: Any]] ?? []
            history.append(["run_id": id, "date": SecretaryRegistryRevision.day(now), "previous_reason": row["reason"] ?? NSNull(),
                            "note": note.isEmpty ? "Explicit user correction; no reading or status change." : note])
            updated["reason_history"] = history
            updated["reason"] = reason
            updates[source] = updated
            report.held[source] = name
        }
        guard apply, !updates.isEmpty else { return report }
        let task = SecretaryTask(id: id, kind: .pass, workspace: workspace, threads: [], wimmCLI: "", createdAt: now)
        let next = try SecretaryRegistryRevision.patched(data: data, original: root, sources: sources, updates: updates, task: task,
                                                         method: "Wimm corrected a closing reason at the user's request; no reading or status change")
        let directory = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("registry-before-reason.json")
        let audit: [String: Any] = ["run_id": id, "registry_sha256": SecretaryBookkeeping.digest(data),
                                    "sources": sources.filter { ($0["source_id"] as? String).map { updates[$0] != nil } == true }]
        try JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys]).write(to: backup, options: .atomic)
        try SecretaryRegistryRevision.snapshot(data, directory: directory)
        guard try Data(contentsOf: registryURL) == data else { throw Failure("Registry changed while amending; nothing applied.") }
        try next.write(to: registryURL, options: .atomic)
        report.registryBackup = workspace.relative(backup)
        return report
    }

    /// The files a hold run held, as the registry names them now (`note_file`).
    public static func heldFiles(document: URL, runID: String) throws -> [String] {
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let ids = Set(try backupRows(workspace: workspace, runID: runID).keys)
        let data = try Data(contentsOf: workspace.document.deletingPathExtension().appendingPathExtension("sources.json"))
        let rows = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["sources"] as? [[String: Any]] ?? []
        return rows.filter { ids.contains($0["source_id"] as? String ?? "") }.compactMap { $0["note_file"] as? String }.sorted()
    }

    /// Undoes a hold run for the named files: each row goes back to its copy in
    /// that run's `registry-before-hold.json`, but only while the row is exactly
    /// what the run left (the backup plus `user_exclusion`, `note_file` and the
    /// one `media_file_history` entry); a row changed since is reported, not touched.
    public static func undo(document: URL, runID: String, files: [String], apply: Bool, now: Date = Date()) throws -> Report {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let id = SecretaryClock.runID(now) + "-unhold"
        let lock = apply ? try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: id) : nil
        defer { lock?.release() }
        let originals = try backupRows(workspace: workspace, runID: runID)
        let registryURL = workspace.document.deletingPathExtension().appendingPathExtension("sources.json")
        let data = try Data(contentsOf: registryURL)
        let registry = try SecretaryRegistry.parse(data)
        let root = registry.root, sources = registry.rows
        var report = Report(runID: id, applied: apply)
        var updates: [String: [String: Any]] = [:]
        for name in files {
            let matches = sources.filter { $0["note_file"] as? String == name && originals[$0["source_id"] as? String ?? ""] != nil }
            guard matches.count == 1, let row = matches.first, let source = row["source_id"] as? String,
                  let original = originals[source] else { report.notInRegistry.append(name); continue }
            var expected = original
            if let hold = row["user_exclusion"] as? [String: Any] { expected["user_exclusion"] = hold }
            if original["note_file"] as? String != name {
                expected["note_file"] = name
                var history = original["media_file_history"] as? [[String: Any]] ?? []
                if let last = (row["media_file_history"] as? [[String: Any]])?.last, last["run_id"] as? String == runID { history.append(last) }
                expected["media_file_history"] = history
            }
            guard (row["user_exclusion"] as? [String: Any])?["audit"] as? String == workspace.relative(
                    workspace.runDirectory(runID).appendingPathComponent("registry-before-hold.json")),
                  SecretaryRegistryRevision.equal(row, expected) else { report.ambiguous.append(name); continue }
            updates[source] = original
            report.held[source] = name
        }
        guard apply, !updates.isEmpty else { return report }
        let task = SecretaryTask(id: id, kind: .pass, workspace: workspace, threads: [], wimmCLI: "", createdAt: now)
        let next = try SecretaryRegistryRevision.patched(data: data, original: root, sources: sources, updates: updates, task: task,
                                                         method: "Wimm undid user holds of run \(runID) for named sources; rows restored from its backup")
        let directory = workspace.runDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("registry-before-unhold.json")
        let audit: [String: Any] = ["run_id": id, "undoes": runID, "registry_sha256": SecretaryBookkeeping.digest(data),
                                    "sources": sources.filter { ($0["source_id"] as? String).map { updates[$0] != nil } == true }]
        try JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys]).write(to: backup, options: .atomic)
        try SecretaryRegistryRevision.snapshot(data, directory: directory)
        guard try Data(contentsOf: registryURL) == data else { throw Failure("Registry changed while undoing holds; nothing applied.") }
        try next.write(to: registryURL, options: .atomic)
        report.registryBackup = workspace.relative(backup)
        return report
    }

    private static func backupRows(workspace: SecretaryWorkspace, runID: String) throws -> [String: [String: Any]] {
        guard runID.hasSuffix("-hold"), !runID.contains("/") else { throw Failure("Not a hold run: \(runID)") }
        let url = workspace.runDirectory(runID).appendingPathComponent("registry-before-hold.json")
        guard let audit = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let rows = audit["sources"] as? [[String: Any]] else { throw Failure("No hold backup in \(runID).") }
        do { return try SecretaryRegistry.index(rows) }
        catch { throw Failure("Hold backup of \(runID) is malformed: \(error.localizedDescription)") }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
