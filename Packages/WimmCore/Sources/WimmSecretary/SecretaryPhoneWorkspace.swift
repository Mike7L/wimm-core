import Foundation
import WimmDomain
import WimmInfrastructure

/// The phone's copy of the secretary workspace (docs/Secretary_On_iPhone.md). The Rust core keeps it
/// (`src/phone_copy.rs`): it takes the Mac's archive, writes a pass and packs what goes back. Here are the screen's
/// questions; `SecretaryWorkspaceSync` carries the archives.
public struct SecretaryPhoneWorkspace: Sendable {
    public struct Status: Decodable, Equatable, Sendable {
        let document: String
        /// Milliseconds since 1970.
        let adopted_at: Int64
        /// Passes made here that the Mac has not installed yet.
        let unsent_passes: Int
        var dropped_passes: Int
        var state_lost: Bool
        let open_threads: Int

        public var adoptedAt: Date { Date(timeIntervalSince1970: Double(adopted_at) / 1000) }
        public var unsentPasses: Int { unsent_passes }
        /// Passes made for nothing: the Mac's files had changed.
        public var droppedPasses: Int { dropped_passes }
        /// The state could not be read and the Mac's archive replaced the copy, unsent passes included.
        public var stateLost: Bool { state_lost }
        /// The Mac answers comments first, and so must the phone wait.
        public var openThreads: Int { open_threads }

        public mutating func acknowledge() { (dropped_passes, state_lost) = (0, false) }
    }

    /// What one pass did, for the screen.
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

    public enum Failure: LocalizedError, Equatable {
        case noWorkspace
        case openThreads(Int)

        public var errorDescription: String? {
            switch self {
            case .noWorkspace: "The secretary workspace has not arrived from the Mac yet."
            case .openThreads(let count): "\(count) open comment thread(s) wait for the secretary on the Mac first."
            }
        }
    }

    /// Nil where the program has none (the simulator).
    let core: RustCore?
    /// Of the same library.
    let marks: AgentMarkStore

    public init(core: RustCore?, marks: AgentMarkStore = AgentMarkStore()) {
        self.core = core; self.marks = marks
    }

    // MARK: - State

    public func status() -> Status? {
        guard let core else { return nil }
        return try? core.told(CopyState()).state
    }

    /// The document and the question queue as this copy holds them: newer than the
    /// Mac's published snapshot while passes made here wait to be installed there.
    public func aheadTexts() -> (document: String, queue: String?)? {
        guard let core, let texts = try? core.told(CopyTexts()).texts else { return nil }
        return (texts.document, texts.queue)
    }

    public func acknowledgeDroppedPasses() {
        _ = try? core?.told(CopyAcknowledge())
    }

    /// What waits for a pass in this library, by the marks this copy holds. No model call.
    /// Throws when those marks or the library cannot be read: "nothing waits" would be a wrong answer.
    public func pending() throws -> SecretaryPassScan? {
        guard let status = status() else { return nil }
        _ = try marks.marks()
        guard let core else { throw SecretaryCore.Failure.missing }
        return try SecretaryPassPlanner.scan(document: URL(fileURLWithPath: status.document), fromStart: true, core: core)
    }

    // MARK: - A pass

    /// Smaller than the Mac's default: one request the phone can finish while it is in the hand.
    public static let defaultSourceKB = 128

    /// One packet from this library, sent once (twice when the reply asks for sections) and written into the copy.
    /// Started only by the user.
    public func runPass(model: String = SecretaryModel.defaultAPIModel, effort: String? = nil, budgetUSD: Double = 1,
                        sourceKB: Int = SecretaryPhoneWorkspace.defaultSourceKB) async throws -> PassReport {
        try await runPass(model: SecretaryModel(.claudeAPI, model: model, effort: effort, budgetUSD: budgetUSD), sourceKB: sourceKB)
    }

    func runPass(model: SecretaryModel, sourceKB: Int,
                 send: @escaping SecretaryAsk.Send = { await SecretaryAttempt.carryOut($0, $1, tell: $2, line: $3) }) async throws -> PassReport {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let core else { throw SecretaryCore.Failure.missing }
        guard let status = status() else { throw Failure.noWorkspace }
        guard status.openThreads == 0 else { throw Failure.openThreads(status.openThreads) }
        var ask = SecretaryAsk(core: core, model: model)
        ask.send = send
        let data = try await ask.copy(sourceKB: sourceKB)
        let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let validation = report?["validation"] as? [String: Any] ?? [:], usage = validation["usage"] as? [String: Any] ?? [:]
        return PassReport(
            runID: report?["run_id"] as? String ?? "", committed: validation["committed"] as? Bool ?? false,
            summary: validation["summary"] as? String ?? "",
            used: validation["used_sources"] as? [String] ?? [], reviewed: validation["reviewed_sources"] as? [String] ?? [],
            unfinished: (validation["unfinished_sources"] as? [Any])?.count ?? 0,
            rejectedEdits: (validation["rejected_edits"] as? [Any])?.count ?? 0,
            rejection: validation["rejection"] as? String, findings: validation["findings"] as? [String] ?? [],
            costUSD: usage["cost_usd"] as? Double, tokensIn: usage["tokens_in"] as? Int, tokensOut: usage["tokens_out"] as? Int,
            remainingNotes: validation["remaining_notes"] as? Int)
    }

    /// An upper estimate of one packet's cost for the button, from the price table the Mac sent.
    public func estimate(pendingBytes: Int, model: String, sourceKB: Int = SecretaryPhoneWorkspace.defaultSourceKB) -> Double? {
        guard let core else { return nil }
        return try? SecretaryAsk(core: core, model: SecretaryModel(.claudeAPI, model: model, budgetUSD: 0)).estimate(pendingBytes: pendingBytes, sourceKB: sourceKB)
    }
}

// MARK: - What the core is asked

/// A question about the workspace on its way between the devices. The core refuses in words.
protocol WorkspaceRequest: RustCoreRequest {
    associatedtype Answer: Decodable
}

extension RustCore {
    private struct Refusal: Decodable { let refused: String? }
    private struct Told<Answer: Decodable>: Decodable {
        let answer: Result<Answer, SecretaryCore.Failure>
        init(from decoder: any Decoder) throws {
            if let reason = try Refusal(from: decoder).refused { answer = .failure(.refused(reason)) } else { answer = .success(try Answer(from: decoder)) }
        }
    }

    func told<Request: WorkspaceRequest>(_ request: Request) throws -> Request.Answer {
        try (call(request) as Told<Request.Answer>).answer.get()
    }
}

struct WorkspaceDone: Decodable {}

private struct CopyState: WorkspaceRequest {
    struct Answer: Decodable { let state: SecretaryPhoneWorkspace.Status? }
    let op = "copy_state"
}

private struct CopyTexts: WorkspaceRequest {
    struct Texts: Decodable { let document: String, queue: String? }
    struct Answer: Decodable { let texts: Texts? }
    let op = "copy_texts"
}

private struct CopyAcknowledge: WorkspaceRequest {
    typealias Answer = WorkspaceDone
    let op = "copy_acknowledge"
}
