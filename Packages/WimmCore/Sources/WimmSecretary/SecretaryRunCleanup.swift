import Foundation

/// Manual cleanup of finished secretary runs (Studio Settings → «Обслуживание»).
/// Only the heavy copies a run needs while it is open are removed: the
/// registry snapshot taken before the agent (`registry-before-agent.json.lzfse`,
/// read only by that run's own bookkeeping) and the exported packet pages under
/// `export/` except `manifest.json` (the trail `secretary check` expects).
/// `run.json`, the reply, result, reports, backups, holds and queue snapshots
/// stay. A run without an outcome (an open file session) and the newest
/// `keepLatest` runs are never touched; nothing runs on its own.
public enum SecretaryRunCleanup {
    public static let defaultKeepLatest = 10

    public struct Plan: Sendable, Equatable {
        public var runIDs: [String]
        public var files: [URL]
        public var bytes: Int64
        /// The whole `secretary/runs` folder, for the settings line.
        public var totalBytes: Int64
    }

    public static func plan(in workspace: SecretaryWorkspace, keepLatest: Int = defaultKeepLatest) -> Plan {
        let ids = SecretaryRunLog.runIDs(in: workspace)
        let old = ids.dropLast(max(0, keepLatest))
        var plan = Plan(runIDs: [], files: [], bytes: 0, totalBytes: size(of: workspace.runsDirectory))
        for id in old where isFinished(id, in: workspace) {
            let files = removable(in: workspace.runDirectory(id))
            guard !files.isEmpty else { continue }
            plan.runIDs.append(id)
            plan.files += files
            plan.bytes += files.reduce(0) { $0 + fileSize($1) }
        }
        return plan
    }

    /// Removes the planned files under the run lock, so it never races a pass.
    /// Returns the bytes freed.
    @discardableResult
    public static func apply(_ plan: Plan, in workspace: SecretaryWorkspace) throws -> Int64 {
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: "cleanup")
        defer { lock.release() }
        let allowed = Set(plan.runIDs)
        var freed: Int64 = 0
        for file in plan.files {
            // Re-check: only planned runs, still finished, only removable names.
            let run = runID(of: file, in: workspace)
            guard let run, allowed.contains(run), isFinished(run, in: workspace),
                  isRemovable(file, runDirectory: workspace.runDirectory(run)) else { continue }
            let bytes = fileSize(file)
            if (try? FileManager.default.removeItem(at: file)) != nil { freed += bytes }
        }
        return freed
    }

    static func isFinished(_ id: String, in workspace: SecretaryWorkspace) -> Bool {
        guard let data = try? Data(contentsOf: workspace.runDirectory(id).appendingPathComponent("run.json")),
              let record = try? JSONDecoder().decode(SecretaryRunRecord.self, from: data) else { return false }
        return record.outcome != nil
    }

    static func removable(in directory: URL) -> [URL] {
        var result: [URL] = []
        let snapshot = directory.appendingPathComponent(SecretaryRegistryRevision.snapshotName)
        if FileManager.default.fileExists(atPath: snapshot.path) { result.append(snapshot) }
        let export = directory.appendingPathComponent("export", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: export.path)) ?? []
        for name in names.sorted() where name != "manifest.json" {
            result.append(export.appendingPathComponent(name))
        }
        return result
    }

    private static func isRemovable(_ file: URL, runDirectory: URL) -> Bool {
        let run = runDirectory.standardizedFileURL.path
        let path = file.standardizedFileURL.path
        if path == run + "/" + SecretaryRegistryRevision.snapshotName { return true }
        let export = run + "/export/"
        return path.hasPrefix(export) && !path.dropFirst(export.count).contains("/")
            && file.lastPathComponent != "manifest.json"
    }

    private static func runID(of file: URL, in workspace: SecretaryWorkspace) -> String? {
        let runs = workspace.runsDirectory.standardizedFileURL.path + "/"
        let path = file.standardizedFileURL.path
        guard path.hasPrefix(runs) else { return nil }
        return path.dropFirst(runs.count).split(separator: "/").first.map(String.init)
    }

    static func fileSize(_ url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        return isDirectory.boolValue ? size(of: url) : Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func size(of directory: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
        }
        return total
    }
}
