import Foundation
import WimmDomain
import WimmInfrastructure

/// Has the Rust core (`sessions.rs`) write a chat with an agent into a note after the chat has been idle for an hour,
/// and rewrite the note when the chat was continued and went idle again. Decided here: when a log may be read, and
/// which logs are not offered again.
actor StudioSessionImport {
    private struct Due: Decodable {
        struct Log: Decodable {
            let log: String
            let agent: String
            let modified: Int64
            let note: String?
        }
        let due: [Log]
        let gone: [String]
    }

    private struct Outcome: Decodable {
        let file: String?
        let is_ignored: Bool
    }

    private let home: URL
    /// Log path → the version (modification date) that was read and gave nothing
    /// to write. Kept in the app's defaults: without it every launch parsed all
    /// such logs again (over 1 GB of JSON). A changed log has a new date and is read again.
    private var ignoredVersions: [String: Date]
    private let defaults: UserDefaults?
    private static let ignoredKey = "WimmStudio.sessionImport.ignoredVersions.v2"

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         defaults: UserDefaults? = StoragePaths.isTestProcess ? nil : .standard) {
        self.home = home
        self.defaults = defaults
        ignoredVersions = defaults?.dictionary(forKey: Self.ignoredKey) as? [String: Date] ?? [:]
        // The map from before `.v2`: no code reads it, and it was most of the defaults file.
        defaults?.removeObject(forKey: "WimmStudio.sessionImport.ignoredVersions")
    }

    /// `isRecording` is asked before each log is read: a log can be tens of MB of JSON,
    /// and it is never parsed beside a recording. What is left waits for the next run.
    func run(isRecording: @Sendable () async -> Bool = { false }) async -> [URL] {
        guard !PrivateMode.isEnabled, let core = RustCore.current else { return [] }
        let due: Due
        do {
            due = try core.call("sessions_due", object: [
                "private": PrivateMode.isEnabled, "home": home.path,
                "ignored": ignoredVersions.mapValues { Int64(($0.timeIntervalSince1970 * 1000).rounded()) },
            ])
        } catch {
            log("[SessionImport] \(error.localizedDescription)")
            return []
        }
        let ignoredBefore = ignoredVersions
        defer { if ignoredVersions != ignoredBefore { defaults?.set(ignoredVersions, forKey: Self.ignoredKey) } }
        for path in due.gone { ignoredVersions[path] = nil }

        var files: [URL] = []
        for chat in due.due {
            if await isRecording() { break }
            guard !Task.isCancelled, !PrivateMode.isEnabled else { break }
            let name = URL(fileURLWithPath: chat.log).lastPathComponent
            do {
                let outcome: Outcome = try core.ask("sessions_import", [
                    "private": PrivateMode.isEnabled, "log": chat.log, "agent": chat.agent, "modified": chat.modified,
                    "note": chat.note ?? NSNull(),
                ])
                if outcome.is_ignored {
                    ignoredVersions[chat.log] = Date(timeIntervalSince1970: Double(chat.modified) / 1000)
                }
                if let file = outcome.file { files.append(FileStore.recordingsDirectory().appendingPathComponent(file)) }
            } catch {
                log("[SessionImport] \(chat.agent) \(name): \(error.localizedDescription)")
            }
        }
        return files
    }
}
