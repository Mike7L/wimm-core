import Foundation
import WimmInfrastructure

// The secretary on a phone (docs/Secretary_On_iPhone.md). A pass needs the whole
// workspace on disk, so the Mac publishes it as one archive, the phone runs
// passes on its copy, and what those passes changed comes back as a second
// archive. Neither side ever merges text: a result is installed only while the
// Mac's files are still a version the phone started from or produced itself.

/// The three files a pass rewrites, by hash. Two workspaces with the same
/// version hold the same document, registry and question queue.
public struct SecretaryWorkspaceVersion: Codable, Equatable, Sendable {
    public var document: String
    public var registry: String
    public var queue: String

    public var id: String {
        PersonalDocumentSnapshotInfo.digest(Data("\(document)\n\(registry)\n\(queue)".utf8))
    }

    public static func of(document: Data, registry: Data, queue: Data) -> SecretaryWorkspaceVersion {
        SecretaryWorkspaceVersion(document: PersonalDocumentSnapshotInfo.digest(document),
                                  registry: PersonalDocumentSnapshotInfo.digest(registry),
                                  queue: PersonalDocumentSnapshotInfo.digest(queue))
    }

    /// A workspace without a question queue counts as one with an empty queue.
    public static func read(_ workspace: SecretaryWorkspace) throws -> SecretaryWorkspaceVersion {
        of(document: try Data(contentsOf: workspace.document),
           registry: try Data(contentsOf: SecretaryRegistry.url(document: workspace.document)),
           queue: (try? Data(contentsOf: SecretaryWorkspaceFiles.queueURL(workspace))) ?? Data())
    }
}

/// Names inside the two archives. They do not depend on the document's own name.
enum SecretaryWorkspaceFiles {
    static let document = "document.md"
    static let registry = "registry.json"
    static let queue = "queue.md"
    static let people = "people.json"
    static let policy = "policy/packet.md"
    static let editsPolicy = "policy/packet-edits.md"
    /// Where it lies in the workspace.
    static let editsPolicyPath = "secretary/protocol/packet-edits.md"
    static let marks = "marks.json"
    static let prices = "prices.json"
    static let meta = "meta.json"
    /// Result only: the marks the phone's passes set, without a boundary.
    static let marksDelta = "marks-delta.json"
    static let runsPrefix = "runs/"
    /// The small files of a run that say what it did; the packet and its export stay on the phone.
    static let runFiles = ["run.json", "apply-report.json", SecretaryEditsReport.fileName, "response.json",
                           "result.json"]

    static func queueURL(_ workspace: SecretaryWorkspace) -> URL {
        workspace.root.appendingPathComponent("secretary/review_queue.md")
    }
    static func peopleURL(_ workspace: SecretaryWorkspace) -> URL {
        workspace.document.deletingPathExtension().appendingPathExtension("people.json")
    }
    static func policyURL(_ workspace: SecretaryWorkspace) -> URL {
        workspace.root.appendingPathComponent("secretary/protocol/packet.md")
    }
    static func editsPolicyURL(_ workspace: SecretaryWorkspace) -> URL {
        workspace.root.appendingPathComponent(SecretaryWorkspaceFiles.editsPolicyPath)
    }
}

/// Keys of the `detail` a published archive carries beside its hash.
public enum SecretaryWorkspaceDetail {
    /// Workspace archive: the Mac's `SecretaryWorkspaceVersion.id`.
    public static let version = "version"
    /// Result archive: the Mac version the phone started from, the version after each
    /// of its passes (comma-separated, oldest first) and the ids of those passes.
    public static let base = "base"
    public static let chain = "chain"
    public static let runs = "runs"
}

/// The Mac side of "Mac → phone": everything a packet pass reads, in one archive.
public enum SecretaryWorkspaceExport {
    struct Meta: Codable, Equatable {
        var documentName: String
        /// Open comment threads: the Mac answers them first, and so must the phone wait.
        var openThreads: Int
    }

    private static func sources(_ workspace: SecretaryWorkspace, marks: AgentMarkStore, priceTable: URL) -> [(name: String, url: URL)] {
        [(SecretaryWorkspaceFiles.document, workspace.document),
         (SecretaryWorkspaceFiles.registry, SecretaryRegistry.url(document: workspace.document)),
         (SecretaryWorkspaceFiles.queue, SecretaryWorkspaceFiles.queueURL(workspace)),
         (SecretaryWorkspaceFiles.people, SecretaryWorkspaceFiles.peopleURL(workspace)),
         (SecretaryWorkspaceFiles.policy, SecretaryWorkspaceFiles.policyURL(workspace)),
         (SecretaryWorkspaceFiles.editsPolicy, SecretaryWorkspaceFiles.editsPolicyURL(workspace)),
         (SecretaryWorkspaceFiles.marks, marks.directory.appendingPathComponent("marks.json")),
         (SecretaryWorkspaceFiles.prices, priceTable),
         ("threads", workspace.threadsFile)]
    }

    /// Sizes and times of the source files: while it stands, nothing is read or packed again.
    public static func stamp(workspace: SecretaryWorkspace, marks: AgentMarkStore = AgentMarkStore(),
                             priceTable: URL = ModelPricing.tableURL()) -> String {
        sources(workspace, marks: marks, priceTable: priceTable).map { source -> String in
            var info = stat()
            guard stat(source.url.path, &info) == 0 else { return "\(source.name):-" }
            return "\(source.name):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    /// nil while a run holds the workspace or the files moved under the read: the next
    /// sync tries again. A workspace without a packet policy has no packet passes to offer.
    public static func archive(workspace: SecretaryWorkspace, marks: AgentMarkStore = AgentMarkStore(),
                               priceTable: URL = ModelPricing.tableURL()) async throws -> (data: Data, detail: [String: String])? {
        let lock = workspace.runsDirectory.appendingPathComponent(".lock")
        guard !FileManager.default.fileExists(atPath: lock.path) else { return nil }
        let before = stamp(workspace: workspace, marks: marks, priceTable: priceTable)
        _ = try marks.marks() // Marks that cannot be read never replace the good copy the phone works from.
        var files: [String: Data] = [:]
        for source in sources(workspace, marks: marks, priceTable: priceTable) where source.name != "threads" {
            if let data = try? Data(contentsOf: source.url) { files[source.name] = data }
        }
        guard let document = files[SecretaryWorkspaceFiles.document], let registry = files[SecretaryWorkspaceFiles.registry],
              files[SecretaryWorkspaceFiles.policy] != nil || files[SecretaryWorkspaceFiles.editsPolicy] != nil else { return nil }
        let threads = try await DocumentCommentStore(document: workspace.document).load().threads
        let meta = Meta(documentName: workspace.document.lastPathComponent, openThreads: threads.count { $0.status == .open })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        files[SecretaryWorkspaceFiles.meta] = try encoder.encode(meta)
        guard !FileManager.default.fileExists(atPath: lock.path),
              stamp(workspace: workspace, marks: marks, priceTable: priceTable) == before else { return nil }
        let version = SecretaryWorkspaceVersion.of(document: document, registry: registry,
                                                   queue: files[SecretaryWorkspaceFiles.queue] ?? Data())
        return (try SecretaryArchive.pack(files), [SecretaryWorkspaceDetail.version: version.id])
    }
}

/// The Mac side of "phone → Mac": installs what the phone's passes changed.
public enum SecretaryPhoneResult {
    public enum Outcome: Equatable, Sendable {
        case installed(runs: [String], backup: String)
        /// The Mac already holds the phone's final version.
        case alreadyInstalled
        /// The Mac's files are not a version the phone knew: nothing was written.
        case rejected(String)
    }

    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Whether the Mac's current version lets a result with this description in: its
    /// base, or the version after any of its passes but the last (which is "installed").
    static func accepts(current: String, detail: [String: String]) -> Bool {
        let chain = (detail[SecretaryWorkspaceDetail.chain] ?? "").split(separator: ",").map(String.init)
        return current == detail[SecretaryWorkspaceDetail.base] || chain.dropLast().contains(current)
    }

    static func finalVersion(_ detail: [String: String]) -> String? {
        (detail[SecretaryWorkspaceDetail.chain] ?? "").split(separator: ",").last.map(String.init)
    }

    /// Checks the archive against its description and the Mac's files, backs the document
    /// up, then replaces registry, queue and document and adds the phone's marks. Throws
    /// `SecretaryError.busy` while a run holds the workspace; nothing is written then.
    public static func install(archive: Data, detail: [String: String], workspace: SecretaryWorkspace,
                               marks: AgentMarkStore = AgentMarkStore(), now: Date = Date()) throws -> Outcome {
        let files = try SecretaryArchive.unpack(archive)
        guard let document = files[SecretaryWorkspaceFiles.document], let registry = files[SecretaryWorkspaceFiles.registry],
              let rawDelta = files[SecretaryWorkspaceFiles.marksDelta], let final = finalVersion(detail) else {
            throw Failure("The phone's secretary result is incomplete.")
        }
        let queue = files[SecretaryWorkspaceFiles.queue] ?? Data()
        guard SecretaryWorkspaceVersion.of(document: document, registry: registry, queue: queue).id == final else {
            throw Failure("The phone's secretary result does not match its description.")
        }
        guard !document.isEmpty, String(data: document, encoding: .utf8) != nil else {
            throw Failure("The phone's secretary result holds no readable document.")
        }
        try SecretaryRegistry.parse(registry).checkCounts()
        let delta = try AgentMarkStore.decode(marks: rawDelta)
        _ = try marks.marks() // The phone's marks go in last; checked before anything is replaced.

        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: "phone-result")
        defer { lock.release() }
        let current = try SecretaryWorkspaceVersion.read(workspace)
        if current.id == final {
            // A repeat after an install whose record was lost: the marks are the same ones.
            try marks.update(delta.mapValues { Optional($0) })
            return .alreadyInstalled
        }
        guard accepts(current: current.id, detail: detail) else {
            return .rejected("The document, registry or question queue changed on this Mac after the phone's copy was made.")
        }
        let backup = try SecretaryDispatcher.backUp(workspace.document, at: now)
        let record = workspace.runsDirectory.appendingPathComponent("phone-install-\(SecretaryClock.runID(now))", isDirectory: true)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        let registryURL = SecretaryRegistry.url(document: workspace.document), queueURL = SecretaryWorkspaceFiles.queueURL(workspace)
        try SecretaryRegistry.snapshot(try Data(contentsOf: registryURL), directory: record)
        if let old = try? Data(contentsOf: queueURL) {
            try old.write(to: record.appendingPathComponent("review_queue-before.md"), options: .atomic)
        }
        // The document goes last: it is what readers and the document sync watch.
        try registry.write(to: registryURL, options: .atomic)
        if !queue.isEmpty || FileManager.default.fileExists(atPath: queueURL.path) {
            try queue.write(to: queueURL, options: .atomic)
        }
        try coordinatedWrite(document, to: workspace.document)
        try marks.update(delta.mapValues { Optional($0) })

        var runs: [String] = []
        for (path, data) in files.sorted(by: { $0.key < $1.key }) where path.hasPrefix(SecretaryWorkspaceFiles.runsPrefix) {
            let parts = path.dropFirst(SecretaryWorkspaceFiles.runsPrefix.count).split(separator: "/").map(String.init)
            guard parts.count == 2, parts[0].range(of: SecretaryRunLog.idPattern, options: .regularExpression) != nil,
                  SecretaryWorkspaceFiles.runFiles.contains(parts[1]) else { continue }
            let directory = workspace.runDirectory(parts[0])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(parts[1])
            // A run directory that is already here keeps its files.
            if !FileManager.default.fileExists(atPath: target.path) { try data.write(to: target, options: .atomic) }
            if !runs.contains(parts[0]) { runs.append(parts[0]) }
        }
        let summary: [String: Any] = ["installed_at": SecretaryClock.stamp(now), "base": current.id, "final": final,
                                      "runs": runs, "marks": delta.count, "backup": workspace.relative(backup)]
        try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
            .write(to: record.appendingPathComponent("phone-install.json"), options: .atomic)
        return .installed(runs: runs, backup: workspace.relative(backup))
    }

    /// Through the file coordinator, so an editor that has the document open learns of the change.
    private static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            result = Result { try data.write(to: target, options: .atomic) }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
    }
}
