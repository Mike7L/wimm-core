import Foundation
import WimmDomain
import WimmInfrastructure

/// What the secretary was asked to do (`docs/Secretary_Dispatcher.md`).
public enum SecretaryRunKind: String, Codable, Sendable {
    /// Pending comment threads only (`SecretaryAsk.comments`).
    case comments
    /// New and changed Wimm notes into the document, registry and marks (`SecretaryAsk.pass`).
    case pass
}

/// The `_ME`-style workspace a document lives in: a root with a `secretary/` folder.
public struct SecretaryWorkspace: Sendable, Equatable {
    public let root: URL
    public let document: URL
    /// The document's path relative to the root (the `doc` of its comment records).
    public let doc: String
    public let threadsFile: URL

    /// `nil` when the document is not inside a workspace with a `secretary/`
    /// folder: comments then live beside the document and no agent has a
    /// protocol to follow. An error says that the core could not tell.
    public init?(document: URL) throws {
        let comments = try DocumentCommentStore(document: document)
        let secretary = comments.fileURL.deletingLastPathComponent()
        guard comments.fileURL.lastPathComponent == "threads.jsonl", secretary.lastPathComponent == "secretary" else { return nil }
        root = secretary.deletingLastPathComponent().standardizedFileURL
        self.document = document.standardizedFileURL
        doc = comments.doc
        threadsFile = comments.fileURL
    }

    public var runsDirectory: URL { root.appendingPathComponent("secretary/runs", isDirectory: true) }
    public func runDirectory(_ id: String) -> URL { runsDirectory.appendingPathComponent(id, isDirectory: true) }
    /// Path of a file inside the workspace, relative to the root.
    public func relative(_ url: URL) -> String {
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }
}

/// What the agent reports in `result.json`. Every field is optional: a missing
/// or partial result is a finding, never a crash.
public struct SecretaryResult: Codable, Sendable, Equatable {
    public struct ThreadOutcome: Codable, Sendable, Equatable {
        public var id: String
        public var action: String?
        public var note: String?
    }
    public struct SourceDecision: Codable, Sendable, Equatable {
        public var source: String
        public var status: String
        public var reason: String
        public var mergedWith: [String]?
        enum CodingKeys: String, CodingKey {
            case source, status, reason
            case mergedWith = "merged_with"
        }
    }
    public struct Check: Codable, Sendable, Equatable {
        public var name: String
        public var ok: Bool?
        public var detail: String?

        public init(name: String, ok: Bool? = nil, detail: String? = nil) {
            self.name = name; self.ok = ok; self.detail = detail
        }

        /// Some agents return descriptive strings in checks. They are diagnostics,
        /// not successful verification; Wimm still performs its own checks.
        public init(from decoder: Decoder) throws {
            if let description = try? decoder.singleValueContainer().decode(String.self) {
                self.init(name: description)
            } else {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                self.init(name: try values.decode(String.self, forKey: .name),
                          ok: try values.decodeIfPresent(Bool.self, forKey: .ok),
                          detail: try values.decodeIfPresent(String.self, forKey: .detail))
            }
        }
    }
    public var summary: String?
    /// Source IDs actually reviewed; get_note versions are recorded by Wimm, not copied by the model.
    public var reviewedSources: [String]?
    public var sourceDecisions: [SourceDecision]?
    public var threads: [ThreadOutcome]?
    public var changedFiles: [String]?
    public var checks: [Check]?
    public var questions: [String]?

    enum CodingKeys: String, CodingKey {
        case summary, threads, checks, questions
        case reviewedSources = "reviewed_sources"
        case sourceDecisions = "source_decisions"
        case changedFiles = "changed_files"
    }
}

/// `run.json`: what Wimm saw and checked, independent of the agent's own account.
public struct SecretaryRunRecord: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable { case succeeded, incomplete, failed, cancelled }

    public var id: String
    public var kind: SecretaryRunKind
    public var doc: String
    public var executor: String
    public var model: String?
    public var workflow: String? = nil
    public var threadIDs: [String]
    public var startedAt: String
    public var finishedAt: String?
    public var outcome: Outcome?
    public var exitStatus: Int32?
    public var costUSD: Double?
    public var tokensIn: Int?
    public var tokensOut: Int?
    public var turns: Int?
    public var sessionID: String?
    /// Workspace-relative path of the document copy taken before the run.
    public var backup: String?
    /// The agent's closing message.
    public var finalText: String?
    public var result: SecretaryResult?
    /// Deterministic verification findings; empty means every check passed.
    public var bookkeeping: SecretaryBookkeepingReport?
    public var findings: [String] = []
    /// Host scan after bookkeeping, not the agent’s estimate; nil means unknown.
    public var remainingNotes: Int?
    /// Only in records of runs before response format 2: notes put back into the queue because an
    /// applied edit removed their references.
    public var requeuedNotes: [String]?
    /// Sources the packet kept out: waiting for text, waiting for viewing, skipped.
    public var hostQueues: SecretaryHostQueues? = nil
    /// Wall time per stage of the run in milliseconds (monotonic clock), `total` included.
    /// `model_*` stages are time spent waiting for the secretary; the rest is Wimm's own work.
    public var timingsMS: [String: Double]? = nil
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, doc, executor, model, workflow, outcome, backup, result, findings, error, turns, bookkeeping
        case threadIDs = "thread_ids", startedAt = "started_at", finishedAt = "finished_at"
        case exitStatus = "exit_status", costUSD = "cost_usd", tokensIn = "tokens_in", tokensOut = "tokens_out"
        case sessionID = "session_id", finalText = "final_text", remainingNotes = "remaining_notes", requeuedNotes = "requeued_notes"
        case hostQueues = "host_queues", timingsMS = "timings_ms"
    }
}

extension SecretaryRunRecord {
    public static func read(_ directory: URL) -> SecretaryRunRecord? {
        (try? Data(contentsOf: directory.appendingPathComponent("run.json"))).flatMap { try? JSONDecoder().decode(SecretaryRunRecord.self, from: $0) }
    }

    /// The last lines for whoever watches a run.
    func tellEnd(_ tell: (SecretaryEvent) -> Void) {
        findings.forEach { tell(.init(.error, $0)) }
        tell(.init(.info, "\(outcome?.rawValue ?? "?")\(costUSD.map { String(format: " · $%.2f", $0) } ?? "")"))
        if let line = SecretaryRunLog.timingLine(timingsMS) { tell(.init(.info, line)) }
    }

    /// The token counters use the event log's `tokens_*` keys, which survive redaction.
    static func log(_ record: SecretaryRunRecord) {
        var attributes = ["run": record.id, "run_kind": record.kind.rawValue, "executor": record.executor,
                          "outcome": record.outcome?.rawValue ?? "unknown", "threads": String(record.threadIDs.count),
                          "findings": String(record.findings.count)]
        if let model = record.model { attributes["model"] = model }
        if let cost = record.costUSD { attributes["cost_usd"] = String(format: "%.4f", cost) }
        if let tokens = record.tokensIn { attributes["tokens_in"] = String(tokens) }
        if let tokens = record.tokensOut { attributes["tokens_out"] = String(tokens) }
        UnifiedEventLogger.shared.logAppEvent(kind: "secretary", phase: record.outcome?.rawValue, origin: record.doc,
                                              message: record.result?.summary ?? record.finalText,
                                              attributes: attributes, error: record.error, source: "SecretaryDispatcher")
    }
}

public enum SecretaryError: LocalizedError, Equatable {
    case notAWorkspace(String)
    case nothingToDo
    case privateMode
    case unsupportedPlatform
    case busy(String)
    case executorMissing(String)
    case wimmCLIMissing
    /// The CLI lacks what the task relies on (an old copy); nothing was started.
    case wimmCLIStale(String, [String])

    public var errorDescription: String? {
        switch self {
        case .notAWorkspace(let path): "\(path) is not inside a workspace with a secretary/ folder."
        case .nothingToDo: "Nothing is waiting for the secretary: no open comment threads and no new or changed notes."
        case .privateMode: "Private mode is on: secretary runs are off."
        case .unsupportedPlatform: "Secretary runs require macOS and cannot launch an external agent on this platform."
        case .busy(let run): "Another secretary run is in progress (\(run))."
        case .executorMissing(let name): "\(name) was not found. Install it or set its path."
        case .wimmCLIMissing: "The Wimm CLI (WimmCLI.app or ~/.local/share/wimm/WimmCLI) was not found."
        case .wimmCLIStale(let path, let missing):
            "The Wimm CLI at \(path) is too old for this run (missing: \(missing.joined(separator: ", "))). "
                + "Rebuild it (scripts/make_cli.sh -i) or point WIMM_CLI_PATH at a current build."
        }
    }
}

enum SecretaryClock {
    static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// `20261025-183012-3fa9`: sortable, readable, unique enough for one workspace.
    static func runID(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date) + "-" + String(UUID().uuidString.lowercased().prefix(4))
    }
}

/// One run at a time per workspace: `secretary/runs/.lock`, created
/// exclusively. A lock whose process is gone is stale and taken over.
public struct SecretaryRunLock: Sendable {
    public let url: URL

    public static func acquire(in runsDirectory: URL, runID: String) throws -> SecretaryRunLock {
        try FileManager.default.createDirectory(at: runsDirectory, withIntermediateDirectories: true)
        let url = runsDirectory.appendingPathComponent(".lock")
        let body = Data("{\"pid\":\(getpid()),\"run\":\"\(runID)\"}\n".utf8)
        for _ in 0..<2 {
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if fd >= 0 {
                _ = body.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                close(fd)
                return SecretaryRunLock(url: url)
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let holder = Self.holder(of: url)
            if let pid = holder.pid, kill(pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            throw SecretaryError.busy(holder.run ?? "unknown")
        }
        throw SecretaryError.busy("unknown")
    }

    public func release() { try? FileManager.default.removeItem(at: url) }

    static func holder(of url: URL) -> (pid: pid_t?, run: String?) {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        return ((object["pid"] as? NSNumber).map { pid_t($0.int32Value) }, object["run"] as? String)
    }
}
