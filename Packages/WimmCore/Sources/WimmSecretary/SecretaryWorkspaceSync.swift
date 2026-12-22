import Foundation
import WimmDomain
import WimmInfrastructure

/// Carries the secretary workspace between the Mac and a phone that runs passes itself
/// (docs/Secretary_On_iPhone.md). The Mac publishes its workspace and installs the
/// phone's result; the phone does the reverse. It rides on every recording sync
/// (`CloudRecordingSyncService.addSyncCompanion`) and never calls a model.
public actor SecretaryWorkspaceSync {
    public enum Role: Sendable {
        /// Publishes the workspace of the document the closure names (nil: none chosen).
        case mac(document: @Sendable () -> URL?)
        case phone(SecretaryPhoneWorkspace)
    }

    /// What this device last sent and, on the Mac, which results it has dealt with.
    struct Ledger: Codable, Equatable {
        var workspaceStamp: String?
        var workspaceArchive: String?
        var resultArchive: String?
        /// The chain of the result last sent: while it stands, the archive is not built again.
        var resultChain: String?
        /// Result archive hash → "installed" or the reason it was refused.
        var results: [String: String] = [:]
    }

    private let workspaceTransport: any PersonalDocumentSnapshotTransport
    private let resultTransport: any PersonalDocumentSnapshotTransport
    private let role: Role
    private let marks: AgentMarkStore
    private let ledgerURL: URL
    private let deviceID: String
    private let priceTable: URL
    private let now: @Sendable () -> Date
    /// The other device's record is asked for this often at most; syncs come every few seconds.
    private let remoteCheckInterval: TimeInterval
    private var lastRemoteCheck: Date?

    public init(workspaceTransport: any PersonalDocumentSnapshotTransport,
                resultTransport: any PersonalDocumentSnapshotTransport,
                role: Role,
                marks: AgentMarkStore = AgentMarkStore(),
                directory: URL = StoragePaths.baseDirectory().appendingPathComponent("SecretarySync", isDirectory: true),
                deviceID: String = RecordingSyncDeviceIdentity.currentDeviceID(),
                priceTable: URL = ModelPricing.tableURL(),
                remoteCheckInterval: TimeInterval = 60,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.remoteCheckInterval = remoteCheckInterval
        self.workspaceTransport = workspaceTransport
        self.resultTransport = resultTransport
        self.role = role
        self.marks = marks
        self.ledgerURL = directory.appendingPathComponent("ledger.json")
        self.deviceID = deviceID
        self.priceTable = priceTable
        self.now = now
    }

    /// The app's own sync over iCloud; nil where there is no live sync.
    public static func live(role: Role) -> SecretaryWorkspaceSync? {
        guard let workspace = PersonalDocumentSync.liveTransport(channel: .secretaryWorkspace),
              let result = PersonalDocumentSync.liveTransport(channel: .secretaryResult) else { return nil }
        return SecretaryWorkspaceSync(workspaceTransport: workspace, resultTransport: result, role: role)
    }

    /// A failure only waits for the next sync.
    public func syncNow() async {
        let checksRemote = lastRemoteCheck.map { now().timeIntervalSince($0) >= remoteCheckInterval } ?? true
        if checksRemote { lastRemoteCheck = now() }
        do {
            switch role {
            case .mac(let document):
                guard let url = document(), let workspace = SecretaryWorkspace(document: url) else { return }
                if checksRemote { try await installPhoneResult(into: workspace) }
                try await publishWorkspace(workspace)
            case .phone(let copy):
                if checksRemote { _ = try await exchange(copy) } else { try await publishResult(of: copy) }
            }
        } catch {
            log("[SecretarySync] \(error.localizedDescription)")
        }
    }

    // MARK: - Mac

    /// Returns whether a new archive went up. Unchanged files cost a few `stat` calls.
    @discardableResult
    func publishWorkspace(_ workspace: SecretaryWorkspace) async throws -> Bool {
        var ledger = loadLedger()
        let stamp = SecretaryWorkspaceExport.stamp(workspace: workspace, marks: marks, priceTable: priceTable)
        guard ledger.workspaceStamp != stamp else { return false }
        guard let (data, detail) = try await SecretaryWorkspaceExport.archive(workspace: workspace, marks: marks, priceTable: priceTable) else {
            return false
        }
        let sha = PersonalDocumentSnapshotInfo.digest(data)
        if ledger.workspaceArchive != sha {
            let info = PersonalDocumentSnapshotInfo(kind: PersonalDocumentChannel.secretaryWorkspace.kind, sha256: sha,
                byteCount: data.count, fileName: "secretary-workspace.wsa", publishedAt: now(), originDeviceId: deviceID, detail: detail)
            try await workspaceTransport.publish(info, text: data)
            log("[SecretarySync] published the workspace (\(data.count) bytes)")
        }
        ledger.workspaceStamp = stamp
        let published = ledger.workspaceArchive != sha
        ledger.workspaceArchive = sha
        try save(ledger)
        return published
    }

    /// Looks at the phone's result once per archive: installs it, or records why not.
    @discardableResult
    func installPhoneResult(into workspace: SecretaryWorkspace) async throws -> SecretaryPhoneResult.Outcome? {
        guard let info = try await resultTransport.fetchInfo(), info.kind == PersonalDocumentChannel.secretaryResult.kind,
              let detail = info.detail else { return nil }
        var ledger = loadLedger()
        guard ledger.results[info.sha256] == nil else { return nil }
        // Decided from the description first: a stale result is not downloaded.
        let current = try SecretaryWorkspaceVersion.read(workspace).id
        let outcome: SecretaryPhoneResult.Outcome
        if current != SecretaryPhoneResult.finalVersion(detail), !SecretaryPhoneResult.accepts(current: current, detail: detail) {
            outcome = .rejected("The document, registry or question queue changed on this Mac after the phone's copy was made.")
        } else {
            // `install` refuses without readable marks; asked here first, it costs no download each time.
            _ = try marks.marks()
            guard let (fetched, data) = try await resultTransport.fetchSnapshot(), fetched.sha256 == info.sha256,
                  PersonalDocumentSnapshotInfo.digest(data) == fetched.sha256 else {
                throw RecordingSyncError.invalidCloudPayload("secretary result hash mismatch")
            }
            outcome = try SecretaryPhoneResult.install(archive: data, detail: detail, workspace: workspace, marks: marks, now: now())
        }
        switch outcome {
        case .installed(let runs, let backup):
            ledger.results[info.sha256] = "installed"
            log("[SecretarySync] installed the phone's passes \(runs.joined(separator: ", ")); backup \(backup)")
        case .alreadyInstalled:
            ledger.results[info.sha256] = "installed"
        case .rejected(let reason):
            ledger.results[info.sha256] = reason
            log("[SecretarySync] the phone's passes were not installed: \(reason)")
        }
        // Only the newest few matter: the record in the cloud holds one result at a time.
        if ledger.results.count > 20 { ledger.results = [info.sha256: ledger.results[info.sha256]!] }
        try save(ledger)
        return outcome
    }

    // MARK: - Phone

    /// Sends what the passes made here changed. The same archive is not sent twice.
    @discardableResult
    func publishResult(of copy: SecretaryPhoneWorkspace) async throws -> Bool {
        var ledger = loadLedger()
        guard let chain = copy.resultDetail()?[SecretaryWorkspaceDetail.chain], chain != ledger.resultChain,
              let (data, detail) = try copy.resultArchive() else { return false }
        let sha = PersonalDocumentSnapshotInfo.digest(data)
        ledger.resultChain = chain
        guard ledger.resultArchive != sha else { try save(ledger); return false }
        let info = PersonalDocumentSnapshotInfo(kind: PersonalDocumentChannel.secretaryResult.kind, sha256: sha,
            byteCount: data.count, fileName: "secretary-result.wsa", publishedAt: now(), originDeviceId: deviceID, detail: detail)
        try await resultTransport.publish(info, text: data)
        ledger.resultArchive = sha
        try save(ledger)
        log("[SecretarySync] sent \(detail[SecretaryWorkspaceDetail.runs] ?? "") to the Mac (\(data.count) bytes)")
        return true
    }

    /// Takes the Mac's archive when this copy has nothing the Mac lacks, or when the Mac moved on without it.
    @discardableResult
    func refresh(_ copy: SecretaryPhoneWorkspace) async throws -> SecretaryPhoneWorkspace.Refresh {
        guard let info = try await workspaceTransport.fetchInfo(), info.kind == PersonalDocumentChannel.secretaryWorkspace.kind else {
            return .current
        }
        let verdict = copy.decision(remoteArchive: info.sha256, remoteVersion: info.detail?[SecretaryWorkspaceDetail.version])
        guard verdict == .adopt || verdict == .conflict else { return verdict }
        guard let (fetched, data) = try await workspaceTransport.fetchSnapshot(),
              PersonalDocumentSnapshotInfo.digest(data) == fetched.sha256 else {
            throw RecordingSyncError.invalidCloudPayload("secretary workspace hash mismatch")
        }
        try copy.adopt(archive: data, sha: fetched.sha256, now: now())
        return verdict
    }

    /// For the phone's own screen: send and fetch now, and say what came of it.
    public func exchangeNow() async throws -> SecretaryPhoneWorkspace.Refresh {
        guard case .phone(let copy) = role else { return .current }
        return try await exchange(copy)
    }

    /// A result that cannot be sent does not keep the Mac's newer copy away: that copy is what
    /// replaces damaged marks here. The failure is reported unless the copy was replaced, since
    /// then the Mac either has the passes or would refuse them.
    private func exchange(_ copy: SecretaryPhoneWorkspace) async throws -> SecretaryPhoneWorkspace.Refresh {
        var unsent: Error?
        do { try await publishResult(of: copy) } catch { unsent = error }
        let verdict = try await refresh(copy)
        if let unsent, verdict != .adopt, verdict != .conflict { throw unsent }
        return verdict
    }

    // MARK: - Ledger

    private func loadLedger() -> Ledger {
        guard let data = try? Data(contentsOf: ledgerURL), let ledger = try? JSONDecoder().decode(Ledger.self, from: data) else { return Ledger() }
        return ledger
    }

    private func save(_ ledger: Ledger) throws {
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(ledger).write(to: ledgerURL, options: .atomic)
    }
}
