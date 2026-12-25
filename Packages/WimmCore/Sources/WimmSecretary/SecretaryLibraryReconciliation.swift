import Foundation
import WimmDomain
import WimmInfrastructure

/// Records only a deletion proven by Wimm's own Trash (the note's sidecar is there,
/// nothing of it is left in Recordings; it names the recording, or matches the registry's sha256). A missing file alone is insufficient. Never restores, deletes, edits a note, or changes semantic status.
enum SecretaryLibraryReconciliation {
    static func removals(sources: [[String: Any]], task: SecretaryTask,
                         active: URL = FileStore.recordingsDirectory(),
                         trash: URL = FileStore.trashDirectory()) -> [String: [String: Any]] {
        var updates: [String: [String: Any]] = [:]
        let manager = FileManager.default
        // Nearly every source lives in one directory: its identity is compared with the
        // library's once per directory, not once per source.
        let documentDirectory = task.workspace.document.deletingLastPathComponent()
        let activeDirectory = active.standardizedFileURL.resolvingSymlinksInPath()
        var inActive: [String: Bool] = [:]
        func isActive(_ directory: URL) -> Bool {
            if let known = inActive[directory.path] { return known }
            let same = sameDirectory(directory, activeDirectory)
            inActive[directory.path] = same
            return same
        }
        for source in sources {
            if let flag = source["removed_from_wimm"], !(flag is NSNull), (flag as? Bool) != false { continue }
            guard let id = source["source_id"] as? String,
                  let path = (source["path"] as? String)?.removingPercentEncoding else { continue }
            let url = documentDirectory.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            guard isActive(url.deletingLastPathComponent()),
                  !manager.fileExists(atPath: url.path), url.lastPathComponent.hasSuffix(".meta.json") else { continue }
            let stem = String(url.lastPathComponent.dropLast(".meta.json".count))
            if manager.fileExists(atPath: active.appendingPathComponent(stem + ".metadata.json").path) { continue }
            if let file = source["note_file"] as? String, manager.fileExists(atPath: active.appendingPathComponent((file as NSString).lastPathComponent).path) { continue }
            let primary = ["m4a", "caf", "wav", "mp3", "txt", "md", "pdf", "heic", "png", "jpg", "jpeg"]
            if primary.contains(where: { manager.fileExists(atPath: active.appendingPathComponent(stem + "." + $0).path) }) { continue }
            // The sidecar sitting in this library's Trash is the proof. Delete paths differ in
            // whether they also write `trashed`/`trashedAt` (sync and manual moves did not),
            // so that flag is only used for the date when present.
            guard let data = try? Data(contentsOf: trash.appendingPathComponent(url.lastPathComponent)),
                  let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let identity = ((metadata["recordingId"] ?? metadata["syncId"]) as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let identity {
                if let expected = source["recording_id"] as? String, expected != identity { continue }
            } else {
                // Old imports and media-less cards carry no identity. The trashed sidecar is then
                // proof only when it is byte-for-byte the one the registry recorded.
                guard let recorded = source["sha256"] as? String, !recorded.isEmpty,
                      SecretaryBookkeeping.digest(data) == recorded.lowercased() else { continue }
            }
            var updated = source
            updated["removed_from_wimm"] = ["date": SecretaryRegistryRevision.day(task.createdAt),
                                            "reason": identity == nil ? "Confirmed deleted in Wimm Trash (sidecar matches registry sha256)"
                                                                      : "Confirmed deleted in Wimm Trash",
                                            "recording_id": identity ?? NSNull() as Any,
                                            "trashed_at": metadata["trashedAt"] ?? NSNull()]
            updates[id] = updated
        }
        return updates
    }
    static func sameDirectory(_ left: URL, _ right: URL) -> Bool {
        // Resolving a missing leaf does not resolve its existing symlink parent
        // on macOS. Resolve the directory itself before comparing its identity.
        let left = left.resolvingSymlinksInPath(), right = right.resolvingSymlinksInPath()
        if left == right { return true }
        // On a case-insensitive volume, the historical _ME symlink may spell
        // "recordings" while StoragePaths spells "Recordings". Compare identity,
        // never lower-case note filenames or accept another library by prefix.
        guard let a = try? FileManager.default.attributesOfItem(atPath: left.path),
              let b = try? FileManager.default.attributesOfItem(atPath: right.path),
              let aFile = a[.systemFileNumber] as? NSNumber, let bFile = b[.systemFileNumber] as? NSNumber,
              let aDevice = a[.systemNumber] as? NSNumber, let bDevice = b[.systemNumber] as? NSNumber else { return false }
        return aFile == bFile && aDevice == bDevice
    }

}
