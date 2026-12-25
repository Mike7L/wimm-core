import Foundation
import WimmDomain

/// A user's delete and restore, the same on the Mac and on the iPhone. The Rust core moves the note's files
/// (`trash_files.rs`) and puts the deletion into the sync ledger in the same call; iCloud hears of it when it can.
public enum NoteTrash {
    /// What iCloud knows of a deletion.
    public enum CloudOutcome: String, Codable, Sendable {
        case sent, queued
        /// The note never had a record there.
        case local
        /// The ledger could not take it: the note is in Trash here only.
        case failed
    }

    private struct Move: RustCoreRequest {
        let op: String
        let file: String
        /// Whether this library is synchronized at all.
        let in_cloud: Bool
    }

    private struct Moved: Decodable {
        /// Its name where it is now.
        let file: String?
        /// The file that could not be moved, so none was.
        let refused: String?
        let id: String?
        let cloud: CloudOutcome?
    }

    @discardableResult
    public static func moveToTrash(_ file: URL, cloudSync: CloudRecordingSyncService?) async -> URL? {
        guard let moved = move(file, "trash_move", cloudSync != nil), let name = moved.file else { return nil }
        if let cloudSync, let id = moved.id {
            Task.detached(priority: .utility) { await cloudSync.sendDeleteNow(id) }
        }
        return FileStore.trashDirectory().appendingPathComponent(name)
    }

    /// The same delete, awaited, for a caller that reports what happened. `cloud` is nil without a sync engine.
    static func moveToTrashReporting(
        _ name: String, cloudSync: CloudRecordingSyncService?
    ) async -> (isTrashed: Bool, cloud: CloudOutcome?) {
        guard let moved = move(FileStore.recordingsDirectory().appendingPathComponent(name), "trash_move", cloudSync != nil),
              moved.file != nil else { return (false, nil) }
        if let cloudSync, let id = moved.id, await cloudSync.sendDeleteNow(id) { return (true, .sent) }
        return (true, moved.cloud)
    }

    /// The files go back under the name they had, and the note is queued: devices that dropped it get it again.
    @discardableResult
    public static func restore(_ trashedFile: URL, cloudSync: CloudRecordingSyncService?) async -> URL? {
        move(trashedFile, "trash_restore", cloudSync != nil)?.file.map {
            FileStore.recordingsDirectory().appendingPathComponent($0)
        }
    }

    private struct List: RustCoreRequest {
        let op = "trash_list"
        struct Answer: Decodable { let files: [String] }
    }

    /// The notes in Trash, by name.
    public static func notes() throws -> [URL] {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        let answer: List.Answer = try core.call(List())
        return answer.files.map { FileStore.trashDirectory().appendingPathComponent($0) }
    }

    private static func move(_ file: URL, _ op: String, _ inCloud: Bool) -> Moved? {
        guard let core = RustCore.current else {
            log("[Trash] no core: \(file.lastPathComponent) stays")
            return nil
        }
        // The core takes names: another folder's file must not stand for a note of the library.
        let folder = op == "trash_move" ? FileStore.recordingsDirectory() : FileStore.trashDirectory()
        guard file.deletingLastPathComponent().resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            log("[Trash] \(file.lastPathComponent) is no note of the library")
            return nil
        }
        do {
            let moved: Moved = try core.call(Move(op: op, file: file.lastPathComponent, in_cloud: inCloud))
            if let refused = moved.refused { log("[Trash] \(refused) could not be moved, so nothing was") }
            return moved
        } catch {
            log("[Trash] \(file.lastPathComponent) stays: \(error)")
            return nil
        }
    }
}
