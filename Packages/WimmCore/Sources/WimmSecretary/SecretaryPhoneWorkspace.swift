import Foundation
import os
import WimmDomain
import WimmInfrastructure

/// The phone's copy of the secretary workspace (docs/Secretary_On_iPhone.md): the
/// Mac's files laid out as a workspace, so the same packet code prepares, validates
/// and applies a pass here. The phone runs passes through a paid API, keeps the
/// versions they produced as a chain, and hands the last one back to the Mac.
public struct SecretaryPhoneWorkspace: Sendable {
    /// One pass that changed this copy and is not on the Mac yet.
    public struct Step: Codable, Equatable, Sendable {
        public var runID: String
        /// `SecretaryWorkspaceVersion.id` after the pass.
        public var version: String
        public var finishedAt: Date
        public var costUSD: Double?
        public var summary: String
        public var used: Int
        public var reviewed: Int
    }

    struct LocalState: Codable, Equatable {
        var documentName: String
        /// The Mac version this copy was made from, and the hash of that archive.
        var base: String
        var baseArchive: String
        var adoptedAt: Date
        var openThreads: Int
        var steps: [Step] = []
        /// Passes thrown away because the Mac's files had changed; shown once.
        var droppedPasses: Int = 0
        /// This file could not be read, so passes made here may have gone with it; shown once.
        var stateLost: Bool?
    }

    public struct Status: Equatable, Sendable {
        public var documentName: String
        public var adoptedAt: Date
        /// Passes made here that the Mac has not installed yet.
        public var unsentPasses: Int
        public var lastPass: Step?
        public var droppedPasses: Int
        /// The state could not be read and the Mac's archive replaced the copy, unsent passes included.
        public var stateLost: Bool
        public var openThreads: Int
    }

    public struct PassReport: Equatable, Sendable {
        public var runID: String
        /// Whether anything was written (document, registry or marks).
        public var committed: Bool
        public var summary: String
        public var used: [String]
        public var reviewed: [String]
        public var unfinished: Int
        public var rejectedEdits: Int
        /// Why the whole reply was refused, when it was.
        public var rejection: String?
        public var findings: [String]
        public var costUSD: Double?
        public var tokensIn: Int?
        public var tokensOut: Int?
        public var remainingNotes: Int?
    }

    /// What a newer archive from the Mac means for this copy.
    public enum Refresh: Equatable, Sendable {
        /// Nothing new.
        case current
        /// The Mac has not caught up with this copy's passes: keep the copy.
        case ahead
        case adopt
        /// The Mac's files changed on their own, or this copy's state cannot be read and passes
        /// may wait in it: the Mac's archive replaces this copy and its passes, after a backup.
        case conflict
    }

    public enum Failure: LocalizedError, Equatable {
        case noWorkspace
        case busy
        case openThreads(Int)
        case damaged(String)

        public var errorDescription: String? {
            switch self {
            case .noWorkspace: "The secretary workspace has not arrived from the Mac yet."
            case .busy: "A secretary pass is running."
            case .openThreads(let count): "\(count) open comment thread(s) wait for the secretary on the Mac first."
            case .damaged(let what): "The secretary workspace from the Mac is unusable: \(what)."
            }
        }
    }

    public let root: URL
    public let marks: AgentMarkStore
    /// The library's recordings folder; the workspace's `recordings` entry points at it.
    public let recordings: URL
    public let priceTable: URL

    public init(root: URL = StoragePaths.baseDirectory().appendingPathComponent("SecretaryWorkspace", isDirectory: true),
                marks: AgentMarkStore = AgentMarkStore(),
                recordings: URL = FileStore.recordingsDirectory(),
                priceTable: URL = ModelPricing.tableURL()) {
        self.root = root
        self.marks = marks
        self.recordings = recordings
        self.priceTable = priceTable
    }

    // MARK: - State

    private var stateURL: URL { root.appendingPathComponent("state.json") }
    private var baseMarksURL: URL { root.appendingPathComponent("base-marks.json") }

    func loadState() -> LocalState? { try? readState() }

    /// Nil only while there is no state file.
    private func readState() throws -> LocalState? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try ExistingFile.decode(LocalState.self, at: stateURL, decoder: decoder)
    }

    private func save(_ state: LocalState) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    private func workspace(_ state: LocalState) -> SecretaryWorkspace? {
        SecretaryWorkspace(document: root.appendingPathComponent("docs/\(state.documentName)"))
    }

    public func status() -> Status? {
        guard let state = loadState() else { return nil }
        return Status(documentName: state.documentName, adoptedAt: state.adoptedAt, unsentPasses: state.steps.count,
                      lastPass: state.steps.last, droppedPasses: state.droppedPasses,
                      stateLost: state.stateLost == true, openThreads: state.openThreads)
    }

    /// The document and the question queue as this copy holds them: newer than the
    /// Mac's published snapshot while passes made here wait to be installed there.
    public func aheadTexts() -> (document: String, queue: String?)? {
        guard let state = loadState(), !state.steps.isEmpty, let workspace = workspace(state),
              let document = try? String(contentsOf: workspace.document, encoding: .utf8) else { return nil }
        return (document, try? String(contentsOf: SecretaryWorkspaceFiles.queueURL(workspace), encoding: .utf8))
    }

    public func acknowledgeDroppedPasses() {
        guard var state = loadState(), state.droppedPasses > 0 || state.stateLost == true else { return }
        state.droppedPasses = 0
        state.stateLost = nil
        try? save(state)
    }

    /// What waits for a pass in this library, by the marks this copy holds. No model call.
    /// Throws when those marks cannot be read: "nothing waits" would be a wrong answer.
    public func pending(recordings listing: (() async -> [URL])? = nil) async throws -> SecretaryPassScan? {
        guard let state = loadState(), let workspace = workspace(state) else { return nil }
        _ = try marks.marks()
        return await SecretaryPassPlanner.scan(marks: marks, initialBoundary: .distantPast, recordings: listing,
                                               held: SecretaryUserHold.heldNotes(workspace: workspace))
    }

    // MARK: - From the Mac

    public func decision(remoteArchive sha: String, remoteVersion: String?) -> Refresh {
        let state: LocalState
        do {
            guard let read = try readState() else { return .adopt }
            state = read
        } catch { return .conflict } // Unsent passes may wait here, and nothing says which.
        guard let last = state.steps.last else {
            guard sha == state.baseArchive else { return .adopt }
            // With no pass of its own to lose, a copy whose marks cannot be read is taken from the Mac again.
            return (try? marks.marks()) != nil && (try? baseMarks()) != nil ? .current : .adopt
        }
        if remoteVersion == last.version { return .adopt } // The Mac installed everything made here.
        if remoteVersion == state.base || state.steps.contains(where: { $0.version == remoteVersion }) { return .ahead }
        return .conflict
    }

    /// Replaces this copy with the Mac's archive. Refused while a pass runs here.
    public func adopt(archive: Data, sha: String, now: Date = Date()) throws {
        try Self.activity.begin(root)
        defer { Self.activity.end(root) }
        let files = try SecretaryArchive.unpack(archive)
        guard let document = files[SecretaryWorkspaceFiles.document], let registry = files[SecretaryWorkspaceFiles.registry],
              let marksData = files[SecretaryWorkspaceFiles.marks], let rawMeta = files[SecretaryWorkspaceFiles.meta],
              let meta = try? JSONDecoder().decode(SecretaryWorkspaceExport.Meta.self, from: rawMeta) else {
            throw Failure.damaged("a file is missing")
        }
        let name = (meta.documentName as NSString).lastPathComponent
        guard name == meta.documentName, name.hasSuffix(".md"), !name.hasPrefix("."), String(data: document, encoding: .utf8) != nil else {
            throw Failure.damaged("the document is not a Markdown file")
        }
        do { try SecretaryRegistry.parse(registry).checkCounts() } catch { throw Failure.damaged(error.localizedDescription) }
        guard (try? AgentMarkStore.marks(in: marksData)) != nil else { throw Failure.damaged("the marks are unreadable") }
        guard files[SecretaryWorkspaceFiles.policy] != nil || files[SecretaryWorkspaceFiles.editsPolicy] != nil else {
            throw Failure.damaged("there is no packet policy")
        }
        var previous: LocalState?, stateLost = false
        do { previous = try readState() } catch { stateLost = true }
        let verdict = decision(remoteArchive: sha, remoteVersion: SecretaryWorkspaceVersion.of(
            document: document, registry: registry, queue: files[SecretaryWorkspaceFiles.queue] ?? Data()).id)
        // Passes made here that the Mac can still install are never overwritten.
        guard verdict == .adopt || verdict == .conflict else { return }
        let conflict = verdict == .conflict

        let fm = FileManager.default
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        let protocolDirectory = root.appendingPathComponent("secretary/protocol", isDirectory: true)
        for directory in [docs, protocolDirectory, root.appendingPathComponent("secretary/runs", isDirectory: true)] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // A copy of what is replaced, when passes made here are about to be dropped. Without it
        // nothing is replaced. By extension: an unreadable state does not name the document.
        if conflict {
            for old in try fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) where old.pathExtension == "md" {
                _ = try SecretaryDispatcher.backUp(old, at: now)
            }
        }
        // The state goes first: a copy half written is "no workspace" until it is whole again.
        if stateLost { try ExistingFile.setAside(stateURL) } else { try? fm.removeItem(at: stateURL) }
        for stale in (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        where stale.lastPathComponent != ".backups" { try fm.removeItem(at: stale) }
        let target = docs.appendingPathComponent(name)
        func place(_ key: String, at url: URL) throws {
            if let data = files[key] { try data.write(to: url, options: .atomic) }
            else if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        try document.write(to: target, options: .atomic)
        try registry.write(to: SecretaryRegistry.url(document: target), options: .atomic)
        try place(SecretaryWorkspaceFiles.people, at: target.deletingPathExtension().appendingPathExtension("people.json"))
        try place(SecretaryWorkspaceFiles.queue, at: root.appendingPathComponent("secretary/review_queue.md"))
        try place(SecretaryWorkspaceFiles.policy, at: protocolDirectory.appendingPathComponent("packet.md"))
        try place(SecretaryWorkspaceFiles.editsPolicy, at: root.appendingPathComponent(SecretaryPacket.editsPolicyPath))
        if let prices = files[SecretaryWorkspaceFiles.prices] {
            try fm.createDirectory(at: priceTable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try prices.write(to: priceTable, options: .atomic)
        }
        try marks.importData(marksData)
        try marksData.write(to: baseMarksURL, options: .atomic)
        try linkRecordings()

        guard let workspace = SecretaryWorkspace(document: target) else { throw Failure.damaged("the copy is not a workspace") }
        var state = LocalState(documentName: name, base: try SecretaryWorkspaceVersion.read(workspace).id, baseArchive: sha,
                               adoptedAt: now, openThreads: meta.openThreads)
        if conflict { state.droppedPasses = (previous?.droppedPasses ?? 0) + (previous?.steps.count ?? 0) }
        else { state.droppedPasses = previous?.droppedPasses ?? 0 }
        state.stateLost = stateLost ? true : previous?.stateLost
        try save(state)
    }

    /// Registry rows name notes as `../recordings/<file>`: the entry must be the library itself.
    private func linkRecordings() throws {
        let link = root.appendingPathComponent("recordings")
        let fm = FileManager.default
        if let type = (try? fm.attributesOfItem(atPath: link.path))?[.type] as? FileAttributeType {
            if type == .typeSymbolicLink, (try? fm.destinationOfSymbolicLink(atPath: link.path)) == recordings.path { return }
            guard type == .typeSymbolicLink else { throw Failure.damaged("recordings is not a link") }
            try fm.removeItem(at: link)
        }
        try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: recordings)
    }

    // MARK: - A pass

    /// One packet: prepared from this library, sent once (twice when the reply asks for
    /// sections), validated and applied by the host code. Started only by the user.
    public func runPass(model: String = ClaudeAPIExecutor.defaultModel, effort: String? = nil, budgetUSD: Double = 1,
                        sourceKB: Int = SecretaryPhoneWorkspace.defaultSourceKB,
                        executor: ClaudeAPIExecutor = ClaudeAPIExecutor(), library: RecallLibrary? = nil,
                        recordings listing: (() async -> [URL])? = nil, now: Date = Date()) async throws -> PassReport {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard var state = loadState(), let workspace = workspace(state) else { throw Failure.noWorkspace }
        guard state.openThreads == 0 else { throw Failure.openThreads(state.openThreads) }
        _ = try baseMarks() // Without them the finished pass could not be sent to the Mac.
        try Self.activity.begin(root)
        defer { Self.activity.end(root) }
        let loaded: RecallLibrary
        if let library { loaded = library } else {
            loaded = await LibraryRecallSource(buildMode: .inProcess, includeFingerprints: true,
                cacheDirectory: marks.directory.appendingPathComponent("SecretaryRecallCache")).load()
        }
        let prepared = try await SecretaryPacketFiles.prepare(document: workspace.document, cli: URL(fileURLWithPath: "/dev/null"),
            sourceKB: sourceKB, library: loaded, marks: marks, now: now)
        guard let manifest = try JSONSerialization.jsonObject(with: prepared) as? [String: Any],
              let id = manifest["run_id"] as? String else { throw SecretaryPacket.Failure("The packet was prepared without a run id.") }
        defer { cleanUp(workspace: workspace) }
        guard (manifest["source_count"] as? Int ?? 0) > 0 || !((manifest["oversize_previews"] as? [Any]) ?? []).isEmpty else {
            throw SecretaryError.nothingToDo
        }
        let data = try await SecretaryPacketFiles.claudeAPI(runID: id, executor: executor, commit: true, model: model,
            effort: effort, budgetUSD: budgetUSD, marks: marks, priceTable: ModelPricing.loadTable(at: priceTable),
            recordings: listing)
        let validation = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["validation"] as? [String: Any] ?? [:]
        let usage = validation["usage"] as? [String: Any] ?? [:]
        let report = PassReport(
            runID: id, committed: validation["committed"] as? Bool ?? false,
            summary: validation["summary"] as? String ?? "",
            used: validation["used_sources"] as? [String] ?? [], reviewed: validation["reviewed_sources"] as? [String] ?? [],
            unfinished: (validation["unfinished_sources"] as? [Any])?.count ?? 0,
            rejectedEdits: (validation["rejected_edits"] as? [Any])?.count ?? 0,
            rejection: validation["rejection"] as? String, findings: validation["findings"] as? [String] ?? [],
            costUSD: usage["cost_usd"] as? Double, tokensIn: usage["tokens_in"] as? Int, tokensOut: usage["tokens_out"] as? Int,
            remainingNotes: validation["remaining_notes"] as? Int)
        let version = try SecretaryWorkspaceVersion.read(workspace).id
        // A pass that only set marks changed the registry too; an unchanged version means nothing was written.
        if report.committed, version != (state.steps.last?.version ?? state.base) {
            state.steps.append(Step(runID: id, version: version, finishedAt: Date(), costUSD: report.costUSD,
                                    summary: report.summary, used: report.used.count, reviewed: report.reviewed.count))
            try save(state)
        }
        return report
    }

    static let keptBackups = 5

    /// Smaller than the Mac's default: one request the phone can finish while it is in the hand.
    public static let defaultSourceKB = 128

    /// An upper estimate of one packet's cost for the button, from the price table the Mac sent.
    public func estimate(pendingBytes: Int, model: String, sourceKB: Int = SecretaryPhoneWorkspace.defaultSourceKB) -> Double? {
        // Sources up to the budget, plus the document context and the policy around them.
        let input = min(pendingBytes, sourceKB * 1000) + SecretaryPacket.documentBudget + 32_000
        return SecretaryPacketCostEstimate.estimate(inputBytes: input, model: model, executor: ClaudeAPIExecutor.executorName,
                                                    table: ModelPricing.loadTable(at: priceTable))?.usd
    }

    /// The packet pages and old sessions are heavy and of no use after their pass; the
    /// reports that go to the Mac stay.
    private func cleanUp(workspace: SecretaryWorkspace) {
        let fm = FileManager.default
        let runs = SecretaryRunLog.runIDs(in: workspace)
        for id in runs.dropLast(2) {
            let directory = workspace.runDirectory(id)
            try? fm.removeItem(at: directory.appendingPathComponent("export"))
            try? fm.removeItem(at: directory.appendingPathComponent(SecretaryRegistryRevision.snapshotName))
        }
        // Every pass backs the document up first; the phone keeps the newest few.
        let backups = ((try? fm.contentsOfDirectory(at: workspace.document.deletingLastPathComponent()
            .appendingPathComponent(".backups", isDirectory: true), includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in backups.dropLast(Self.keptBackups) { try? fm.removeItem(at: old) }
        let sessions = marks.directory.appendingPathComponent("SecretaryFileSessions", isDirectory: true)
        let manifests = ((try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard manifests.count > 3 else { return }
        for old in manifests.dropLast(3) { try? fm.removeItem(at: old) }
        if let kept = manifests.last { try? SecretarySessionStorage.collectUnreferenced(at: kept) }
    }

    // MARK: - To the Mac

    /// What `resultArchive` would describe, from the state alone: nil when no pass waits for the Mac.
    public func resultDetail() -> [String: String]? {
        guard let state = loadState(), !state.steps.isEmpty else { return nil }
        return Self.detail(state)
    }

    private static func detail(_ state: LocalState) -> [String: String] {
        [SecretaryWorkspaceDetail.base: state.base,
         SecretaryWorkspaceDetail.chain: state.steps.map(\.version).joined(separator: ","),
         SecretaryWorkspaceDetail.runs: state.steps.map(\.runID).joined(separator: ",")]
    }

    /// The marks this copy started from. Without them every old mark would travel as new and
    /// replace newer ones on the Mac.
    private func baseMarks() throws -> [String: AgentMarkStore.Mark] {
        guard let base = try? AgentMarkStore.marks(in: Data(contentsOf: baseMarksURL)) else {
            throw Failure.damaged("the marks it started from are unreadable")
        }
        return base
    }

    /// What the passes made here changed, for the Mac to install; nil when there are none.
    public func resultArchive() throws -> (data: Data, detail: [String: String])? {
        guard let state = loadState(), !state.steps.isEmpty, let workspace = workspace(state) else { return nil }
        // Only marks set here travel, and never the boundary: this library is not the Mac's,
        // so a boundary computed here could hide a note only the Mac holds.
        let base = try baseMarks()
        let changed = try marks.marks().filter { base[$0.key] != $0.value }
        var files: [String: Data] = [
            SecretaryWorkspaceFiles.document: try Data(contentsOf: workspace.document),
            SecretaryWorkspaceFiles.registry: try Data(contentsOf: SecretaryRegistry.url(document: workspace.document)),
        ]
        if let queue = try? Data(contentsOf: SecretaryWorkspaceFiles.queueURL(workspace)) { files[SecretaryWorkspaceFiles.queue] = queue }
        let final = SecretaryWorkspaceVersion.of(document: files[SecretaryWorkspaceFiles.document]!,
            registry: files[SecretaryWorkspaceFiles.registry]!, queue: files[SecretaryWorkspaceFiles.queue] ?? Data()).id
        // A copy changed outside a recorded pass is not something to hand to the Mac.
        guard final == state.steps.last?.version else { throw Failure.damaged("the copy does not match its last pass") }
        files[SecretaryWorkspaceFiles.marksDelta] = try AgentMarkStore.encode(marks: changed)
        for step in state.steps {
            for name in SecretaryWorkspaceFiles.runFiles {
                if let data = try? Data(contentsOf: workspace.runDirectory(step.runID).appendingPathComponent(name)) {
                    files["\(SecretaryWorkspaceFiles.runsPrefix)\(step.runID)/\(name)"] = data
                }
            }
        }
        return (try SecretaryArchive.pack(files), Self.detail(state))
    }

    // MARK: - One pass or one adoption at a time

    private final class Activity: Sendable {
        private let busy = OSAllocatedUnfairLock(initialState: Set<String>())
        func begin(_ root: URL) throws {
            let key = root.standardizedFileURL.path
            guard busy.withLock({ $0.insert(key).inserted }) else { throw Failure.busy }
        }
        func end(_ root: URL) {
            let key = root.standardizedFileURL.path
            busy.withLock { _ = $0.remove(key) }
        }
        func isBusy(_ root: URL) -> Bool { busy.withLock { $0.contains(root.standardizedFileURL.path) } }
    }
    private static let activity = Activity()

    public var isRunning: Bool { Self.activity.isBusy(root) }
}
