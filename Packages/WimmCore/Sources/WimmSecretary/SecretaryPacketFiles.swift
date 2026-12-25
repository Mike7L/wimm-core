import Foundation
import WimmDomain
import WimmInfrastructure

/// A pass made with files: `src/session.rs` in the Rust core prepares the packet, gives out more of it, checks the
/// answer and applies it. The secretary is an agent that runs already and calls `wimm-cli secretary`, or a model that
/// `SecretaryAsk` asks. The session lies in the core's own library.
public enum SecretaryPacketFiles {
    /// - Parameters:
    ///   - cli: the program that the secretary calls for more.
    ///   - packetOnly: for a trial; an answer to the packet cannot be applied.
    /// - Returns: the packet's manifest, which names the files to read.
    public static func prepare(document: URL, cli: URL, core: RustCore, sourceKB: Int = 512, packetOnly: Bool = false,
                               sampleSourceIDs: Set<String> = [], unreadPending: Bool = false, retryUnfinished: Bool = false,
                               maxSources: Int? = nil, excludedSourceIDs: Set<String> = [], contextKB: Int = 96) throws -> Data {
        try text(PrepareQuestion(prepare: .init(
            document: document.path, cli: cli.path, sourceKB: max(0, sourceKB), contextKB: max(0, contextKB),
            packetOnly: packetOnly, samples: sampleSourceIDs, unreadPending: unreadPending, excluded: excludedSourceIDs,
            retryUnfinished: retryUnfinished, maxSources: maxSources.map { max(0, $0) }, admitImages: ProcessInfo.processInfo.environment["WIMM_SECRETARY_ADMIT_IMAGES"] == "1")), core)
    }

    /// - Parameters:
    ///   - operation: `part`, `source`, `section`, `find` or `outline`.
    ///   - refresh: the note as it is now takes the place of the one in the packet.
    ///   - tail: the end of a section instead of a page from `offset` on.
    public static func read(runID: String, operation: String, query: String = "", offset: Int = 0, limit: Int = 8_000,
                            refresh: Bool = false, tail: Bool = false, core: RustCore) throws -> Data {
        try text(ReadQuestion(run: runID, operation: operation, query: query, offset: offset, limit: limit, refresh: refresh, tail: tail), core)
    }

    /// - Parameter dryRun: only what the answer would do.
    public static func apply(runID: String, response: Data, dryRun: Bool = false, core: RustCore) throws -> Data {
        guard let response = String(data: response, encoding: .utf8) else { throw SecretaryCore.Failure.refused("The response is not UTF-8 text.") }
        let answer = try ask(ApplyQuestion(apply: .init(run: runID, response: response, dryRun: dryRun)), core)
        if let record = answer.record { SecretaryRunRecord.log(record) }
        return Data((answer.text ?? "").utf8)
    }

    /// The whole session as JSON, for audits: the workspace may have changed since.
    public static func sessionSnapshot(runID: String, core: RustCore) throws -> Data {
        try text(SnapshotQuestion(run: runID, checkpoint: nil), core)
    }

    /// The same from the copy of a session in a `.json.lzfse` file.
    public static func checkpointSnapshot(file: URL, core: RustCore) throws -> Data {
        try text(SnapshotQuestion(run: nil, checkpoint: file.path), core)
    }

    /// Deletes the data of sessions whose files are gone.
    static func collect(core: RustCore) throws { _ = try ask(CollectQuestion(), core) }

    // MARK: - The core

    private static func text(_ question: some RustCoreRequest, _ core: RustCore) throws -> Data {
        guard let text = try ask(question, core).text else { throw NoteReadError(code: "bad_reply") }
        return Data(text.utf8)
    }

    private static func ask(_ question: some RustCoreRequest, _ core: RustCore) throws -> Answer {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let answer: Answer = try core.call(question)
        if let refused = answer.refused { throw SecretaryCore.Failure.refused(refused) }
        if answer.nothing == true { throw SecretaryError.nothingToDo }
        return answer
    }

    private struct Answer: Decodable {
        let text: String?, record: SecretaryRunRecord?
        let nothing: Bool?, refused: String?
    }

    private struct PrepareQuestion: RustCoreRequest {
        struct Prepare: Encodable {
            let document: String, cli: String, sourceKB: Int, contextKB: Int, packetOnly: Bool, samples: Set<String>
            let unreadPending: Bool, excluded: Set<String>, retryUnfinished: Bool, maxSources: Int?, admitImages: Bool
            enum CodingKeys: String, CodingKey {
                case document, cli, sourceKB = "source_kb", contextKB = "context_kb", packetOnly = "packet_only", samples
                case unreadPending = "unread_pending", excluded, retryUnfinished = "retry_unfinished", maxSources = "max_sources"
                case admitImages = "admit_images"
            }
        }
        let op = "session_prepare"
        let `private` = PrivateMode.isEnabled
        let prepare: Prepare
        let utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, prepare, utcOffset = "utc_offset" }
    }

    private struct ReadQuestion: RustCoreRequest {
        let op = "session_read"
        let `private` = PrivateMode.isEnabled
        let run: String, operation: String, query: String, offset: Int, limit: Int, refresh: Bool, tail: Bool
    }

    private struct ApplyQuestion: RustCoreRequest {
        struct Apply: Encodable {
            let run: String, response: String, dryRun: Bool
            enum CodingKeys: String, CodingKey { case run, response, dryRun = "dry_run" }
        }
        let op = "session_apply"
        let `private` = PrivateMode.isEnabled
        let apply: Apply
        let utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, apply, utcOffset = "utc_offset" }
    }

    private struct SnapshotQuestion: RustCoreRequest {
        let op = "session_snapshot"
        let `private` = PrivateMode.isEnabled
        let run: String?, checkpoint: String?
    }

    private struct CollectQuestion: RustCoreRequest {
        let op = "session_collect"
        let `private` = PrivateMode.isEnabled
    }
}
