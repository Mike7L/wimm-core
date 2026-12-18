import Foundation
import WimmDomain

/// The check on a user-approved list of notes to move to `Trash/` (a trash
/// request, `NoteTrashRequests`).
///
/// Only names the user listed count, and each must be an existing note file directly
/// in `Recordings/` (no paths, no sidecars, no derived audio). The move itself is the
/// user's delete, `NoteTrash`, so nothing is deleted and each note can be restored.
public enum NoteTrashBatch {
    public enum Rejection: String, CaseIterable, Sendable {
        case notAName = "not a plain file name"
        case notFound = "not found in Recordings"
        case notANote = "sidecar or derived file, not a note"
        case duplicate = "listed twice"
    }

    public struct Plan: Sendable {
        public var notes: [URL] = []
        public var rejected: [(name: String, reason: Rejection)] = []
    }

    public static func plan(names: [String], fileManager: FileManager = .default) -> Plan {
        let recordings = FileStore.recordingsDirectory()
        var plan = Plan()
        var seen = Set<String>()
        for raw in names {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            guard !name.contains("/"), name != ".", name != ".." else {
                plan.rejected.append((name, .notAName)); continue
            }
            guard seen.insert(name).inserted else {
                plan.rejected.append((name, .duplicate)); continue
            }
            let url = recordings.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                plan.rejected.append((name, .notFound)); continue
            }
            guard !name.hasSuffix(".meta.json"), !FileStore.isDerivedAudioFile(url) else {
                plan.rejected.append((name, .notANote)); continue
            }
            plan.notes.append(url)
        }
        return plan
    }
}
