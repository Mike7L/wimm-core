import Foundation
import WimmDomain
import WimmInfrastructure

/// Who is asked, and what it may cost.
public struct SecretaryModel: Sendable, Encodable {
    public enum Executor: String, Sendable, Encodable {
        case claudeCode = "claude-code"
        /// Anthropic's Messages API with the owner's key, paid per token. It also works where no program can be run.
        case claudeAPI = "claude-api"
        /// On the ChatGPT plan: says how many tokens it took, not what they cost.
        case codex
    }

    /// Of the Messages API. Another one is the owner's choice.
    public static let defaultAPIModel = "claude-haiku-5-5"

    public let executor: Executor
    /// The executor's file, when it is a program.
    public let program: URL?
    public let model: String?
    public let effort: String?
    /// Dollars, for the whole conversation.
    public let budgetUSD: Double
    /// Another price list than the library's: a phone has the Mac's.
    public let prices: URL?

    public init(_ executor: Executor, program: URL? = nil, model: String? = nil, effort: String? = nil, budgetUSD: Double, prices: URL? = nil) {
        self.executor = executor; self.program = program; self.model = model
        self.effort = effort; self.budgetUSD = budgetUSD; self.prices = prices
    }

    private enum CodingKeys: String, CodingKey { case executor, program, model, effort, budget, prices }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(executor, forKey: .executor)
        try fields.encodeIfPresent(program?.path, forKey: .program)
        try fields.encodeIfPresent(model, forKey: .model)
        try fields.encodeIfPresent(effort, forKey: .effort)
        try fields.encode(budgetUSD, forKey: .budget)
        try fields.encodeIfPresent(prices?.path, forKey: .prices)
    }
}

/// A conversation with a model, or with an agent that has tools (`comments`). The Rust core (`src/conversation.rs`) decides what is asked, reads the
/// answers, counts the money and writes what follows. Here are the connection, the program, the key and the stop button.
public struct SecretaryAsk: Sendable {
    /// What goes out, once.
    enum Wire: Decodable, Sendable {
        /// `seconds`: then it is stopped.
        case process(program: String, cwd: String, arguments: [String], stdin: String, seconds: Double)
        /// `seconds`: the longest silence. `log`: what the event log says of the request.
        case http(provider: String, model: String, body: String, seconds: Double, log: String)
    }

    struct Attempt: Decodable, Sendable {
        /// Holds everything about it.
        let folder: String
        let wire: Wire
    }

    /// How an attempt ended.
    enum End: Encodable, Sendable, Equatable {
        /// The stream is over.
        case closed
        case exit(status: Int32, signaled: Bool, stderr: String, timedOut: Bool)
        /// An HTTP error.
        case refused(status: Int, body: String)
        /// It broke off; what it cost is unknown.
        case failed(String)
        /// Nothing went out, so nothing was paid.
        case notSent(String)

        private enum Kind: String, CodingKey { case exit, refused, failed, notSent = "not_sent" }
        private enum Field: String, CodingKey { case status, signaled, stderr, timedOut = "timed_out", body }

        func encode(to encoder: any Encoder) throws {
            if self == .closed {
                var plain = encoder.singleValueContainer()
                return try plain.encode("closed")
            }
            var kinds = encoder.container(keyedBy: Kind.self)
            switch self {
            case .closed: break
            case .exit(let status, let signaled, let stderr, let timedOut):
                var fields = kinds.nestedContainer(keyedBy: Field.self, forKey: .exit)
                try fields.encode(status, forKey: .status)
                try fields.encode(signaled, forKey: .signaled)
                try fields.encode(stderr, forKey: .stderr)
                try fields.encode(timedOut, forKey: .timedOut)
            case .refused(let status, let body):
                var fields = kinds.nestedContainer(keyedBy: Field.self, forKey: .refused)
                try fields.encode(status, forKey: .status)
                try fields.encode(body, forKey: .body)
            case .failed(let reason): try kinds.encode(reason, forKey: .failed)
            case .notSent(let reason): try kinds.encode(reason, forKey: .notSent)
            }
        }
    }

    typealias Tell = @Sendable (SecretaryEvent) -> Void
    /// Carries out an attempt and hands on each line of its answer.
    typealias Send = @Sendable (_ executor: SecretaryModel.Executor, _ attempt: Attempt, _ tell: Tell,
                                _ line: (String) throws -> Void) async -> End

    let core: RustCore
    public let model: SecretaryModel
    var send: Send = { await SecretaryAttempt.carryOut($0, $1, tell: $2, line: $3) }
    /// What a Wimm CLI lacks for a run with tools.
    var cliCheck: @Sendable (URL) async -> [String] = { await SecretaryCLICheck.missing(cli: $0, environment: SecretaryCLICheck.environment()) }

    public init(core: RustCore, model: SecretaryModel) {
        self.core = core; self.model = model
    }

    // MARK: - What is asked

    /// The task and the command of a run that would answer the comments.
    public struct CommentsPreview: Decodable, Sendable {
        public let task: String, root: String, command: [String]
    }

    #if os(macOS)
    /// An answer of a program may take this long.
    private static let answerSeconds = 60 * 60

    /// A full pass over the notes that wait. Throws when there was none; everything after its start is in the record.
    public func pass(document: URL, sourceKB: Int = SecretaryPacketSettings.preferredKB(),
                     onStart: @escaping @Sendable (_ run: String, _ folder: URL) -> Void = { _, _ in },
                     onEvent: @escaping @Sendable (SecretaryEvent) -> Void = { _ in }) async throws -> SecretaryRunRecord {
        let asked = About.Pass(document: document.path, source_kb: SecretaryPacketSettings.normalize(sourceKB), seconds: Self.answerSeconds, send: true, model: model)
        guard let record = try await talk(About(pass: asked), onStart: onStart, tell: onEvent).record else { throw NoteReadError(code: "bad_reply") }
        SecretaryRunRecord.log(record)
        if record.result != nil, let written = record.bookkeeping {
            onEvent(.init(.info, "Wimm bookkeeping: \(written.stored)/\(written.requested) sources marked; registry \(written.registryUpdated ?? 0), references \(written.referencesAdded ?? 0)"))
        }
        if record.outcome == .incomplete, let remaining = record.remainingNotes {
            onEvent(.init(.info, "Pass applied a batch; \(remaining) notes remain pending."))
        }
        record.tellEnd(onEvent)
        return record
    }

    /// What the next pass would send. Asks nobody and writes nothing.
    public func passPreview(document: URL, sourceKB: Int = SecretaryPacketSettings.preferredKB()) async throws -> String {
        let asked = About.Pass(document: document.path, source_kb: SecretaryPacketSettings.normalize(sourceKB), seconds: Self.answerSeconds, send: false, model: model)
        guard let preview = try await talk(About(pass: asked)).preview else { throw NoteReadError(code: "bad_reply") }
        return "Packet: \(preview.sources.count) complete sources (\(preview.sources.joined(separator: ", "))); "
            + "\(preview.input_bytes) input bytes (text) + \(preview.policy_bytes) policy bytes; \(preview.remaining.map(String.init) ?? "?") left."
            + (preview.solo_large_source ? " Solo packet for a complete long source." : "") + " No model call or workspace changes."
    }

    /// An agent with tools may take this long over all comments.
    private static let agentSeconds = 20 * 60

    /// An agent with tools answers the open comments of a document, in its workspace. Throws when it was not started;
    /// everything after that is in the record.
    /// - Parameter cli: The Wimm CLI that the agent calls (`SecretaryCLICheck.locate`).
    public func comments(document: URL, cli: URL, maxTurns: Int? = nil,
                         onStart: @escaping @Sendable (_ run: String, _ folder: URL) -> Void = { _, _ in },
                         onEvent: @escaping @Sendable (SecretaryEvent) -> Void = { _ in }) async throws -> SecretaryRunRecord {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let missing = await cliCheck(cli)
        guard missing.isEmpty else { throw SecretaryError.wimmCLIStale(cli.path, missing) }
        guard let record = try await talk(comments(document, cli, maxTurns, send: true), onStart: onStart, tell: onEvent).record else { throw NoteReadError(code: "bad_reply") }
        SecretaryRunRecord.log(record)
        record.tellEnd(onEvent)
        return record
    }

    /// Starts nobody and writes nothing.
    public func commentsPreview(document: URL, cli: URL, maxTurns: Int? = nil) async throws -> CommentsPreview {
        guard let preview = try await talk(comments(document, cli, maxTurns, send: false)).comments else { throw NoteReadError(code: "bad_reply") }
        return preview
    }

    private func comments(_ document: URL, _ cli: URL, _ turns: Int?, send: Bool) -> About {
        About(comments: .init(document: document.path, cli: cli.path, environment: SecretaryCLICheck.environment(), seconds: Self.agentSeconds,
                              turns: turns, send: send, model: model))
    }
    #endif

    /// The model answers the packet of a file session (`SecretaryPacketFiles.prepare`).
    /// - Parameters:
    ///   - send: `false` only says what would be sent.
    ///   - commit: `false` only checks the answer.
    /// - Returns: a report as JSON.
    public func session(_ run: String, send: Bool, commit: Bool) async throws -> Data {
        let done = try await talk(About(session: .init(run: run, send: send, commit: commit, model: model)))
        if let record = done.record { SecretaryRunRecord.log(record) }
        guard let report = done.report else { throw NoteReadError(code: "bad_reply") }
        return Data(report.utf8)
    }

    /// The model answers one packet from this library, which is written into the phone's copy of the workspace
    /// (`SecretaryPhoneWorkspace`). Returns a report as JSON.
    func copy(sourceKB: Int) async throws -> Data {
        let done = try await talk(About(copy: .init(source_kb: sourceKB, model: model)))
        if let record = done.record { SecretaryRunRecord.log(record) }
        guard let report = done.report else { throw NoteReadError(code: "bad_reply") }
        return Data(report.utf8)
    }

    /// Upper estimate in dollars of one packet with notes of `pendingBytes`. Nil when the price is unknown.
    public func estimate(pendingBytes: Int, sourceKB: Int) throws -> Double? {
        let asked = Estimate(executor: model.executor, model: model.model ?? "", pending_bytes: pendingBytes, source_kb: sourceKB, prices: model.prices?.path)
        return (try core.call(asked) as Estimated).usd
    }

    // MARK: - The conversation

    private func talk(_ about: About, onStart: (String, URL) -> Void = { _, _ in }, tell: @escaping Tell = { _ in }) async throws -> Answer.Done {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        var answer: Answer = try core.call(Start(about: about))
        // One that is over is not there any more.
        defer { if let ask = answer.ask { _ = try? core.call(Close(ask: ask)) as Closed } }
        while true {
            if let run = answer.run {
                tell(.init(.info, "run \(run.id)"))
                onStart(run.id, URL(fileURLWithPath: run.folder, isDirectory: true))
            }
            answer.events.forEach { tell($0.event) }
            guard let attempt = answer.attempt, let ask = answer.ask else { break }
            let log = SecretaryAttempt.Log(attempt)
            let end = await send(model.executor, attempt, tell) { line in
                let read: Read = try core.call(Feed(ask: ask, line: line))
                read.events.forEach { tell($0.event) }
            }
            do {
                var next: Answer = try core.call(Feed(ask: ask, cancelled: Task.isCancelled, end: end))
                next.ask = ask
                answer = next
            } catch {
                log?.finish(nil, error: error.localizedDescription)
                throw error
            }
            log?.finish(answer.log, error: nil)
        }
        if let reason = answer.refused {
            try Task.checkCancellation()
            throw SecretaryCore.Failure.refused(reason)
        }
        if answer.nothing == true { throw SecretaryError.nothingToDo }
        guard let done = answer.done else { throw NoteReadError(code: "bad_reply") }
        return done
    }

    private struct About: Encodable {
        struct Session: Encodable { let run: String, send, commit: Bool, model: SecretaryModel }
        struct Pass: Encodable { let document: String, source_kb, seconds: Int, send: Bool, model: SecretaryModel }
        struct Comments: Encodable {
            let document, cli: String, environment: [String: String], seconds: Int, turns: Int?, send: Bool, model: SecretaryModel
        }
        struct Copy: Encodable { let source_kb: Int, model: SecretaryModel }
        // Exactly one.
        var session: Session?
        var pass: Pass?
        var comments: Comments?
        var copy: Copy?
    }

    private struct Start: RustCoreRequest {
        let op = "ask_start"
        let `private` = PrivateMode.isEnabled
        let utc_offset = TimeZone.current.secondsFromGMT()
        let about: About
    }

    /// Exactly one of the last two.
    private struct Feed: RustCoreRequest {
        let op = "ask_feed"
        let ask: UInt64
        /// As of the moment it is sent. What has arrived is read in any case; only a stated `false` lets another request out.
        let `private` = PrivateMode.isEnabled
        var cancelled = false
        var line: String?
        var end: End?
    }

    private struct Close: RustCoreRequest {
        let op = "ask_close"
        let ask: UInt64
    }

    private struct Closed: Decodable {}

    private struct Estimate: RustCoreRequest {
        let op = "secretary_estimate"
        let executor: SecretaryModel.Executor, model: String, pending_bytes, source_kb: Int, prices: String?
    }

    private struct Estimated: Decodable { let usd: Double? }

    private struct Told: Decodable {
        let kind: SecretaryEvent.Kind, text: String
        var event: SecretaryEvent { .init(kind, text) }
    }

    private struct Read: Decodable { let events: [Told] }

    private struct Answer: Decodable {
        struct Run: Decodable { let id, folder: String }
        struct Done: Decodable {
            struct Preview: Decodable { let sources: [String], input_bytes, policy_bytes: Int, remaining: Int?, solo_large_source: Bool }
            let report: String?, record: SecretaryRunRecord?, preview: Preview?, comments: CommentsPreview?
        }
        let events: [Told]
        /// Only while it is open, and only from the start.
        var ask: UInt64?
        /// It has a folder now.
        let run: Run?
        let attempt: Attempt?
        /// What became of the last attempt.
        let log: SecretaryAttempt.Log.Outcome?
        // One of these is the last word.
        let done: Done?, refused: String?, nothing: Bool?
    }
}

/// One request to a model, over HTTP or as a program.
enum SecretaryAttempt {
    static func carryOut(_ executor: SecretaryModel.Executor, _ attempt: SecretaryAsk.Attempt, session: URLSession = .shared, apiKey: String? = nil,
                         tell: SecretaryAsk.Tell, line: (String) throws -> Void) async -> SecretaryAsk.End {
        switch attempt.wire {
        case .http(_, _, let body, let seconds, _):
            await request(body, silence: seconds, session: session, apiKey: apiKey, line: line)
        case .process(let program, let cwd, let arguments, let stdin, let seconds):
            await run(executor, .init(program: URL(fileURLWithPath: program), arguments: arguments,
                                      directory: URL(fileURLWithPath: cwd, isDirectory: true), scratch: URL(fileURLWithPath: attempt.folder, isDirectory: true),
                                      stdin: stdin, seconds: seconds), tell: tell, line: line)
        }
    }

    private static func run(_ executor: SecretaryModel.Executor, _ program: SecretaryProgram, tell: SecretaryAsk.Tell,
                            line: (String) throws -> Void) async -> SecretaryAsk.End {
        do {
            let environment = try executor == .codex ? SecretaryProgram.environment() : ClaudeCodeExecutor.environment(tell: tell)
            tell(.init(.info, "\(program.program.lastPathComponent) · \(program.directory.path)"))
            let outcome = try await program.run(environment: environment, line: line)
            if let reason = outcome.broken { return .failed(reason) }
            return .exit(status: outcome.status, signaled: outcome.isSignaled, stderr: outcome.stderr, timedOut: outcome.isTimedOut)
        } catch {
            return .notSent(error.localizedDescription)
        }
    }

    /// Errors with which no byte of the request has left.
    private static let unsent: Set<URLError.Code> = [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff]

    private static func request(_ body: String, silence: Double, session: URLSession, apiKey: String?, line: (String) throws -> Void) async -> SecretaryAsk.End {
        let lines: ByteLines<URLSession.AsyncBytes>, response: URLResponse
        do {
            var request = try LLMTransport.shared.makeAnthropicRequest(timeout: silence, apiKey: apiKey)
            request.httpBody = Data(body.utf8)
            try Task.checkCancellation()
            try PrivateMode.checkCloudEgress(provider: "anthropic")
            do {
                (lines, response) = try await LLMTransport.stream(request, provider: "anthropic", session: session)
            } catch let error as URLError where !unsent.contains(error.code) {
                return .failed(error.localizedDescription)
            }
        } catch {
            return .notSent(error is CancellationError ? "Cancelled" : error.localizedDescription)
        }
        do {
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var body = ""
                for try await line in lines { body += line + "\n" }
                return .refused(status: http.statusCode, body: body)
            }
            for try await text in lines {
                try Task.checkCancellation()
                try line(text)
            }
            return .closed
        } catch {
            return .failed(error is CancellationError ? "Cancelled" : error.localizedDescription)
        }
    }

    /// The event log's pair of entries about a request over HTTP. The packet itself stays in the run's files.
    struct Log {
        struct Outcome: Decodable { let attributes: [String: String], response: String?, error: String? }

        private static let origin = "secretary.packet"
        private static let operation = ["operation": LLMOperation.agent.rawValue]
        private let provider, model, user: String
        private let id: UUID
        private let started = Date()

        init?(_ attempt: SecretaryAsk.Attempt) {
            guard case .http(let provider, let model, _, _, let log) = attempt.wire else { return nil }
            (self.provider, self.model, user) = (provider, model, log)
            id = LLMLogger.shared.logRequest(model: model, provider: provider, origin: Self.origin, attributes: Self.operation,
                                             system: nil, user: log, isStreaming: true)
        }

        func finish(_ outcome: Outcome?, error: String?) {
            var attributes = Self.operation.merging(outcome?.attributes ?? [:]) { $1 }
            attributes["total_ms"] = String(Int(Date().timeIntervalSince(started) * 1000))
            LLMLogger.shared.logResponse(model: model, provider: provider, origin: Self.origin, attributes: attributes, system: nil, user: user,
                                         response: outcome?.response, error: outcome?.error ?? error, isStreaming: true, correlationId: id)
        }
    }
}
