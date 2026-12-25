import Foundation
import WimmDomain
import WimmInfrastructure

/// Carries the secretary workspace between the Mac and a phone that runs passes itself
/// (docs/Secretary_On_iPhone.md). The Mac publishes its workspace and installs the
/// phone's result; the phone does the reverse. It rides on every recording sync
/// (`CloudRecordingSyncService.addSyncCompanion`) and never calls a model. What is sent, taken and
/// refused is decided in the Rust core (`src/workspace_transfer.rs`, `src/phone_copy.rs`).
public actor SecretaryWorkspaceSync {
    public enum Role: Sendable {
        /// Publishes the workspace of the document the closure names (nil: none chosen).
        case mac(document: @Sendable () -> URL?)
        case phone(SecretaryPhoneWorkspace)
    }

    /// What a newer archive from the Mac means for the phone's copy.
    public enum Refresh: String, Decodable, Equatable, Sendable {
        /// Nothing new.
        case current
        /// The Mac has not caught up with this copy's passes: keep the copy.
        case ahead
        case adopt
        /// The Mac's archive replaces this copy and its passes, after a backup.
        case conflict
    }

    private let workspaceTransport: any PersonalDocumentSnapshotTransport
    private let resultTransport: any PersonalDocumentSnapshotTransport
    private let role: Role
    private let core: RustCore
    private let deviceID: String
    private let now: @Sendable () -> Date
    /// The other device's record is asked for this often at most; syncs come every few seconds.
    private let remoteCheckInterval: TimeInterval
    private var lastRemoteCheck: Date?

    init(workspaceTransport: any PersonalDocumentSnapshotTransport,
         resultTransport: any PersonalDocumentSnapshotTransport,
         role: Role, core: RustCore,
         deviceID: String,
         remoteCheckInterval: TimeInterval = 60,
         now: @escaping @Sendable () -> Date = Date.init) {
        self.remoteCheckInterval = remoteCheckInterval
        self.workspaceTransport = workspaceTransport
        self.resultTransport = resultTransport
        self.role = role
        self.core = core
        self.deviceID = deviceID
        self.now = now
    }

    /// The app's own sync over iCloud; nil where there is no live sync or no core.
    public static func live(role: Role, core: RustCore?) -> SecretaryWorkspaceSync? {
        guard let core, let workspace = PersonalDocumentSync.liveTransport(channel: .secretaryWorkspace),
              let result = PersonalDocumentSync.liveTransport(channel: .secretaryResult),
              let device = try? SyncDevice.id(core) else { return nil }
        return SecretaryWorkspaceSync(workspaceTransport: workspace, resultTransport: result, role: role, core: core,
                                      deviceID: device)
    }

    /// A failure only waits for the next sync.
    public func syncNow() async {
        let checksRemote = lastRemoteCheck.map { now().timeIntervalSince($0) >= remoteCheckInterval } ?? true
        if checksRemote { lastRemoteCheck = now() }
        do {
            switch role {
            case .mac(let document):
                guard let url = document(), try SecretaryWorkspace(document: url) != nil else { return }
                if checksRemote { try await installPhoneResult(into: url) }
                try await publishWorkspace(of: url)
            case .phone(let copy):
                if checksRemote { _ = try await exchange(copy) } else { try await publishResult() }
            }
        } catch {
            log("[SecretarySync] \(error.localizedDescription)")
        }
    }

    // MARK: - Mac

    /// Unchanged files cost a few `stat` calls.
    private func publishWorkspace(of document: URL) async throws {
        let file = Self.scratch()
        defer { try? FileManager.default.removeItem(at: file) }
        guard let archive = try core.told(WorkspaceExport(document: document.path, to: file.path)).archive else { return }
        try await publish(archive.sha256, file, archive.detail, .secretaryWorkspace, "secretary-workspace.wsa", over: workspaceTransport)
        _ = try core.told(WorkspacePublished(sha256: archive.sha256, stamp: archive.stamp))
        log("[SecretarySync] published the workspace (\(archive.bytes) bytes)")
    }

    /// Looks at the phone's result once per archive: installs it, or records why not.
    private func installPhoneResult(into document: URL) async throws {
        guard let info = try await resultTransport.fetchInfo(), info.kind == PersonalDocumentChannel.secretaryResult.kind,
              let detail = info.detail else { return }
        // Decided from the description first: a stale result is not downloaded.
        let offer = try core.told(WorkspaceOffered(document: document.path, sha256: info.sha256, detail: detail))
        if let reason = offer.rejected { return log("[SecretarySync] the phone's passes were not installed: \(reason)") }
        guard offer.wanted == true else { return }
        guard let (fetched, data) = try await resultTransport.fetchSnapshot(), fetched.sha256 == info.sha256 else {
            throw SyncError.invalidRecord("secretary result hash mismatch")
        }
        let file = Self.scratch()
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let asked = WorkspaceInstall(result: .init(document: document.path, sha256: info.sha256, detail: detail), archive: file.path)
        let outcome = try Self.coordinated(document) { try core.told(asked) }
        if let installed = outcome.installed {
            log("[SecretarySync] installed the phone's passes \(installed.runs.joined(separator: ", ")); backup \(installed.backup)")
        } else if let reason = outcome.rejected {
            log("[SecretarySync] the phone's passes were not installed: \(reason)")
        }
    }

    /// Through the file coordinator, so an editor that has the document open learns of the change.
    private static func coordinated<Value>(_ document: URL, _ write: () throws -> Value) throws -> Value {
        var failure: NSError?, result: Result<Value, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: document, options: [], error: &failure) { _ in result = Result { try write() } }
        if let failure { throw failure }
        return try result.get()
    }

    // MARK: - Phone

    /// Sends what the passes made here changed. The same archive is not sent twice.
    private func publishResult() async throws {
        let file = Self.scratch()
        defer { try? FileManager.default.removeItem(at: file) }
        guard let archive = try core.told(CopyResult(to: file.path)).archive else { return }
        try await publish(archive.sha256, file, archive.detail, .secretaryResult, "secretary-result.wsa", over: resultTransport)
        _ = try core.told(CopySent(sha256: archive.sha256, chain: archive.detail["chain"] ?? ""))
        log("[SecretarySync] sent \(archive.detail["runs"] ?? "") to the Mac (\(archive.bytes) bytes)")
    }

    /// Takes the Mac's archive when this copy has nothing the Mac lacks, or when the Mac moved on without it.
    private func refresh() async throws -> Refresh {
        guard let info = try await workspaceTransport.fetchInfo(), info.kind == PersonalDocumentChannel.secretaryWorkspace.kind else {
            return .current
        }
        let verdict = try core.told(CopyOffered(sha256: info.sha256, version: info.detail?["version"])).decision
        guard verdict == .adopt || verdict == .conflict else { return verdict }
        guard let (fetched, data) = try await workspaceTransport.fetchSnapshot() else {
            throw SyncError.invalidRecord("the secretary workspace is gone")
        }
        let file = Self.scratch()
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        return try core.told(CopyAdopt(archive: file.path, sha256: fetched.sha256)).decision
    }

    /// For the phone's own screen: send and fetch now, and say what came of it.
    public func exchangeNow() async throws -> Refresh {
        guard case .phone(let copy) = role else { return .current }
        return try await exchange(copy)
    }

    /// A result that cannot be sent does not keep the Mac's newer copy away: that copy is what
    /// replaces damaged marks here. The failure is reported unless the copy was replaced, since
    /// then the Mac either has the passes or would refuse them.
    private func exchange(_ copy: SecretaryPhoneWorkspace) async throws -> Refresh {
        var unsent: Error?
        do { try await publishResult() } catch {
            unsent = error
            // The screen has its own words for marks that cannot be read.
            do { _ = try copy.marks.marks() } catch { unsent = error }
        }
        let verdict = try await refresh()
        if let unsent, verdict != .adopt, verdict != .conflict { throw unsent }
        return verdict
    }

    // MARK: - Archives

    private static func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("secretary-\(UUID().uuidString).wsa")
    }

    private func publish(_ sha256: String, _ file: URL, _ detail: [String: String], _ channel: PersonalDocumentChannel, _ name: String,
                         over transport: any PersonalDocumentSnapshotTransport) async throws {
        let data = try Data(contentsOf: file)
        let info = PersonalDocumentSnapshotInfo(kind: channel.kind, sha256: sha256, byteCount: data.count, fileName: name,
                                                publishedAt: now(), originDeviceId: deviceID, detail: detail)
        try await transport.publish(info, text: data)
    }
}

// MARK: - What the core is asked

private struct WorkspaceExport: WorkspaceRequest {
    struct Archive: Decodable { let sha256: String, bytes: Int, detail: [String: String], stamp: String }
    /// Nil: nothing new, or not right now.
    struct Answer: Decodable { let archive: Archive? }
    let op = "workspace_export"
    let document, to: String
}

private struct WorkspacePublished: WorkspaceRequest {
    typealias Answer = WorkspaceDone
    let op = "workspace_published"
    let sha256, stamp: String
}

private struct WorkspaceOffered: WorkspaceRequest {
    /// Neither: it was judged before.
    struct Answer: Decodable { let wanted: Bool?, rejected: String? }
    let op = "workspace_offered"
    let document, sha256: String, detail: [String: String]
}

private struct WorkspaceInstall: WorkspaceRequest {
    struct Result: Encodable { let document, sha256: String, detail: [String: String] }
    struct Installed: Decodable { let runs: [String], backup: String }
    /// Neither: it was there already.
    struct Answer: Decodable { let installed: Installed?, rejected: String? }
    let op = "workspace_install"
    let utc_offset = TimeZone.current.secondsFromGMT()
    let result: Result, archive: String
}

private struct CopyResult: WorkspaceRequest {
    struct Archive: Decodable { let sha256: String, bytes: Int, detail: [String: String] }
    struct Answer: Decodable { let archive: Archive? }
    let op = "copy_result"
    let to: String
}

private struct CopySent: WorkspaceRequest {
    typealias Answer = WorkspaceDone
    let op = "copy_sent"
    let sha256, chain: String
}

private struct CopyOffered: WorkspaceRequest {
    struct Answer: Decodable { let decision: SecretaryWorkspaceSync.Refresh }
    let op = "copy_offered"
    let sha256: String, version: String?
}

private struct CopyAdopt: WorkspaceRequest {
    typealias Answer = CopyOffered.Answer
    let op = "copy_adopt"
    let utc_offset = TimeZone.current.secondsFromGMT()
    let archive, sha256: String
}
