import Foundation

/// The one door to a note's sidecar: a change is a request to the Rust core (`Rust/crates/wimm-core/src/note_change.rs`),
/// which reads the sidecar, changes only what the request names, keeps every text that it replaces and writes, all under
/// the lock that the other programs take too. The note is a file of `Recordings/`.
public enum NoteChange {
    public struct Outcome: Decodable, Equatable, Sendable {
        /// False also when the note said all of it already.
        public let is_written: Bool
        /// Why nothing was written: `empty`, `text`, `no_file`, `edited`, `other_text` or `card`.
        public let kept: String?
    }

    /// The core that can change this note. Whoever pays for a text asks first: afterwards it could not be saved.
    @discardableResult
    public static func writer(of file: URL) throws -> RustCore {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        // The core looks the name up in `Recordings/`: a file elsewhere must not change a note of the same name.
        func path(_ folder: URL) -> String { folder.resolvingSymlinksInPath().path }
        guard path(file.deletingLastPathComponent()) == path(FileStore.recordingsDirectory()) else {
            throw NoteReadError(code: "note_missing")
        }
        return core
    }

    /// `what` holds JSON values. Throws when nothing could be written; that is logged too, since many callers have no
    /// one to tell.
    @discardableResult
    public static func make(_ kind: String, _ what: [String: Any] = [:], of file: URL, isNew: Bool = false) throws -> Outcome {
        var change = what
        change["kind"] = kind
        var request: [String: Any] = ["file": file.lastPathComponent, "change": change]
        if isNew { request["is_new"] = true }
        do {
            let core = try writer(of: file)
            let outcome: Outcome = try core.call("note_change", object: request)
            if outcome.is_written {
                NotificationCenter.default.post(name: FileStore.sidecarDidChange, object: FileStore.metadataURL(forRecordingURL: file))
            }
            return outcome
        } catch {
            // stderr, never stdout: the MCP server's stdout is the protocol.
            fputs("[Wimm] sidecar write failed (\(file.lastPathComponent)): \(error)\n", stderr)
            UnifiedEventLogger.shared.logAppEvent(
                kind: "sidecar_write_failed", phase: "error", origin: "NoteChange.\(kind)", message: file.lastPathComponent,
                attributes: ["path": StoragePaths.relativePath(for: file)], error: String(describing: error), source: "NoteChange")
            throw error
        }
    }

    /// Fields that no other change owns: a title, where the note comes from, a place.
    /// `merge` goes into objects field by field, `missing` only where there is nothing yet.
    @discardableResult
    public static func fields(
        _ set: [String: Any] = [:], missing: [String: Any] = [:], merge: [String: Any] = [:], remove: [String] = [],
        of file: URL, isNew: Bool = false, needsFile: Bool = false
    ) -> Bool {
        var what: [String: Any] = [:]
        if !set.isEmpty { what["set"] = set }
        if !missing.isEmpty { what["set_missing"] = missing }
        if !merge.isEmpty { what["merge"] = merge }
        if !remove.isEmpty { what["remove"] = remove }
        if needsFile { what["needs_file"] = true }
        return (try? make("fields", what, of: file, isNew: isNew)) != nil
    }
}
