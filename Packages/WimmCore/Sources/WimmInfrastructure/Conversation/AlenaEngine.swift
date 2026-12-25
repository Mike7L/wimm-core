import Foundation
import os
import WimmDomain

/// Where Alyona is asked: the core tells and lets her do what fits the place.
public enum AlenaSurface: String, Encodable, Sendable { case studio, phone }

/// What one question may read. Everything she reads is read in the Rust core
/// (`Rust/crates/wimm-core/src/alena`), from the first read on one frozen copy of the
/// notes. Closed with its last owner; `close()` also drops what is being read or asked.
public final class AlenaReader: Sendable {
    /// A file, or a text the app holds.
    public enum Source: Encodable, Sendable {
        case path(URL), text(String)

        private enum Key: String, CodingKey { case path, text }
        public func encode(to encoder: Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            switch self {
            case .path(let file): try box.encode(file.path, forKey: .path)
            case .text(let text): try box.encode(text, forKey: .text)
            }
        }
    }

    /// How the notes were listed: numbers for the event log, or why they could not be.
    public struct Notes: Decodable, Equatable, Sendable {
        public let count, failed, ms: Int?
        public let unread: String?
    }

    public struct Read: Decodable, Sendable {
        public let text: String
        public let ms, bytes: Int
    }

    private struct Open: RustCoreRequest {
        let op = "alena_open"
        let `private` = PrivateMode.isEnabled
        let surface: AlenaSurface
        let document: Source
        let queue: Source?
        let exclude: String?
        let source_date: Int64?
        let as_of: Int64
        let zone = TimeZone.current.identifier
        let actions: [String]
        let search: Bool
    }
    private struct Opened: Decodable { let reader: UInt64 }

    private struct Preload: RustCoreRequest {
        let op = "alena_preload"
        let `private` = PrivateMode.isEnabled
        let reader: UInt64
        let require_notes: Bool
    }
    private struct Preloaded: Decodable { let notes: Notes }

    private struct ReadRequest: RustCoreRequest {
        let op = "alena_read"
        let `private` = PrivateMode.isEnabled
        let reader: UInt64
        let name, arguments: String
    }

    private struct Close: RustCoreRequest {
        let op = "alena_close"
        let reader: UInt64
    }

    public let core: RustCore
    public let number: UInt64
    private let logged = OSAllocatedUnfairLock<Notes?>(initialState: nil)

    /// Reads nothing yet. `note` is the file of the recording that asks: she does not find
    /// it, and nothing after its beginning. `queue` is the secretary's `review_queue.md`.
    public init(core: RustCore?, surface: AlenaSurface, document: Source, queue: Source? = nil, note: URL? = nil,
                asOf: Date = Date(), actions: [String] = [], search: Bool) throws {
        guard let core else { throw NoteReadError(code: "no_core") }
        self.core = core
        let opened: Opened = try core.call(Open(
            surface: surface, document: document, queue: queue, exclude: note?.lastPathComponent,
            source_date: note.flatMap(FileStore.recordingDateFromFileName).map(\.alenaMilliseconds),
            as_of: asOf.alenaMilliseconds, actions: actions, search: search))
        number = opened.reader
    }

    deinit { close() }

    public func close() {
        let _: AlenaNothing? = try? core.call(Close(reader: number))
    }

    /// Reads ahead what every question needs; the question then uses it or waits for it. With
    /// `requireNotes` notes that cannot be read are an error, and the question looks for them again.
    @discardableResult
    public func preload(requireNotes: Bool) throws -> Notes {
        let read: Preloaded = try core.call(Preload(reader: number, require_notes: requireNotes))
        listed(read.notes)
        return read.notes
    }

    /// One read as the model asks for it. A failed one is a text with `error:` or `not_found:`.
    public func read(_ name: String, arguments: String) throws -> Read {
        try core.call(ReadRequest(reader: number, name: name, arguments: arguments))
    }

    /// Each listing of the notes is logged once, whoever is told of it first.
    fileprivate func listed(_ notes: Notes) {
        let isNew = logged.withLock { known in
            defer { known = notes }
            return known != notes
        }
        guard isNew else { return }
        if let code = notes.unread { log("[Notes] rust_snapshot unread=\(code)") } else {
            log("[Notes] rust_snapshot notes=\(notes.count ?? 0) failed=\(notes.failed ?? 0) open_ms=\(notes.ms ?? 0)")
        }
    }
}

/// The iPhone's conversation: what was said in it is kept in the core until its last owner lets go.
public final class AlenaTalk: Sendable {
    private struct Open: RustCoreRequest {
        let op = "alena_talk"
        let `private` = PrivateMode.isEnabled
    }
    private struct Opened: Decodable { let talk: UInt64 }
    private struct Close: RustCoreRequest {
        let op = "alena_talk_close"
        let talk: UInt64
    }

    private let core: RustCore
    fileprivate let number: UInt64

    public init(core: RustCore) throws {
        self.core = core
        number = (try core.call(Open()) as Opened).talk
    }

    deinit { let _: AlenaNothing? = try? core.call(Close(talk: number)) }
}

/// Lets go of the notes that the core keeps for the next question once nobody has asked for a while.
public final class AlenaNotes: Sendable {
    private struct Evict: RustCoreRequest { let op = "notes_evict" }

    private let core: RustCore
    private let idleSeconds: TimeInterval
    private let timer = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    public init(core: RustCore, idleSeconds: TimeInterval) {
        self.core = core
        self.idleSeconds = idleSeconds
    }

    deinit { timer.withLock { $0?.cancel() } }

    /// The time runs from the last call.
    public func used() {
        let next = Task.detached(priority: .utility) { [weak self, idleSeconds] in
            do { try await Task.sleep(for: .seconds(idleSeconds)) } catch { return }
            self?.evict()
        }
        timer.withLock { timer in
            timer?.cancel()
            timer = next
        }
    }

    /// An open reader keeps what it holds. Blocks: the texts of a whole library may be freed.
    public func evict() {
        let _: AlenaNothing? = try? core.call(Evict())
    }
}

public struct AlenaQuestion: Sendable {
    public enum Input: Sendable {
        /// Asked in a recording: its whole text.
        case note(String)
        case typed
        /// Nobody asked: this much silence while working together. `query` is empty.
        case checkIn(quiet: TimeInterval)
        /// In a talk on the iPhone.
        case live
    }

    public struct Work: Encodable, Sendable {
        let task: String
        let started: Int64
        public init(task: String, started: Date) {
            self.task = task
            self.started = started.alenaMilliseconds
        }
    }

    public let query: String
    public let input: Input
    public let work: Work?
    public let talk: AlenaTalk?
    /// What he had heard of the answer that he stopped, "" for nothing; nil when he did not stop her.
    public let interrupted: String?
    /// How much the model may think, in the core's names (`ClaudeChatStream.Effort`,
    /// `GeminiChatStream.Thinking`); nil asks for the least.
    public let depth: String?

    public init(_ query: String, input: Input, work: Work? = nil, talk: AlenaTalk? = nil,
                interrupted: String? = nil, depth: String? = nil) {
        self.query = query
        self.input = input
        self.work = work
        self.talk = talk
        self.interrupted = interrupted
        self.depth = depth
    }
}

/// Why a question was not sent, in words for the user.
public struct AlenaRefusal: LocalizedError, Equatable {
    public let errorDescription: String?
}

/// Alyona's answer to one question. The core writes the message, runs the reads the model asks
/// for, keeps the limits and cuts the answer into sentences; the connection and the event log
/// are `ModelExchange`, and what only the app can do comes to `perform`.
public struct AlenaExchange: Sendable {
    public struct Action: Sendable {
        public let name, arguments: String
    }

    public enum Event: Equatable, Sendable {
        /// The question is ready to go out. `request` is what stands for a check-in on the screen.
        case asked(exchange: UInt64, request: String?, contextBytes: Int)
        /// For the screen, in order.
        case text(String)
        /// One sentence for the voice.
        case say(String)
        /// How many searches of the web a reply made.
        case queries(Int)
        /// A read the model asks for, and later how long it took.
        case called(String)
        case ran(String, milliseconds: Int)
        /// The model's side is closed. `asks`: she waits for his answer. `silent`: a check-in with nothing to say.
        case done(asks: Bool, silent: Bool)
    }

    private struct Ask: RustCoreRequest {
        let op = "alena_ask"
        let `private` = PrivateMode.isEnabled
        let reader: UInt64
        let talk: UInt64?
        let query, input: String
        let note: String?
        let quiet: Int64?
        let work: AlenaQuestion.Work?
        let interrupted: String?
        let provider: ModelExchange.Provider
        let model: String
        let depth: String?
        let log_text = UserDefaults.standard.bool(forKey: DefaultsKey.llmLoggingEnabled)

        init(_ question: AlenaQuestion, reader: UInt64, provider: ModelExchange.Provider, model: String) {
            self.reader = reader
            talk = question.talk?.number
            query = question.query
            (input, note, quiet) = switch question.input {
            case .note(let text): ("note", text, nil)
            case .typed: ("typed", nil, nil)
            case .checkIn(let quiet): ("check_in", nil, Int64(quiet * 1000))
            case .live: ("live", nil, nil)
            }
            work = question.work
            interrupted = question.interrupted
            depth = question.depth
            self.provider = provider
            self.model = model
        }
    }

    /// Either `refused` or the first request.
    private struct Asked: Decodable {
        let refused: String?
        let exchange: UInt64?
        let send: ModelExchange.Answer.Send?
        let context_bytes: Int?
        let notes: AlenaReader.Notes?
        let request, log_system: String?
    }

    private struct Tools: RustCoreRequest {
        let op = "alena_tools"
        let `private` = PrivateMode.isEnabled
        let exchange: UInt64
        let results: [String]
    }

    private let reader: AlenaReader
    private let exchange: ModelExchange

    /// The id of the model decides the provider.
    public init(reader: AlenaReader, model: String, origin: String, transport: LLMTransport = .shared, session: URLSession = .shared) {
        self.reader = reader
        exchange = ModelExchange(provider: ModelSelection.isClaudeModel(model) ? .claude : .gemini, model: model,
                                 operation: .conversation, origin: origin, transport: transport, session: session, core: reader.core)
    }

    /// Finishes after `.done`. `mayGoOn` is asked before anything is read and before every request; false
    /// ends the answer with `CancellationError`. `perform` gets the actions one by one and says how each went.
    public func stream(
        _ question: AlenaQuestion, timeout: TimeInterval = 90, mayGoOn: @escaping @Sendable () async -> Bool,
        perform: @escaping @Sendable (Action) async throws -> String = { _ in throw NoteReadError(code: "bad_reply") }
    ) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(question, timeout: timeout, mayGoOn: mayGoOn, perform: perform) { continuation.yield($0) }
                    continuation.finish()
                } catch let error as ModelCoreError where ["not_open", "unknown_exchange"].contains(error.code) {
                    // The app closed the reader meanwhile.
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ question: AlenaQuestion, timeout: TimeInterval, mayGoOn: @Sendable @escaping () async -> Bool,
                     perform: @escaping @Sendable (Action) async throws -> String, tell: @escaping (Event) -> Void) async throws {
        let check = {
            try Task.checkCancellation()
            try PrivateMode.checkCloudEgress(provider: exchange.provider.logName)
            guard await mayGoOn() else { throw CancellationError() }
        }
        try await check()
        let asked: Asked = try exchange.call(Ask(question, reader: reader.number, provider: exchange.provider, model: exchange.model))
        if let refused = asked.refused { throw AlenaRefusal(errorDescription: refused) }
        guard let number = asked.exchange, let send = asked.send else { throw ModelCoreError(code: "bad_reply") }
        if let notes = asked.notes { reader.listed(notes) }
        tell(.asked(exchange: number, request: asked.request, contextBytes: asked.context_bytes ?? 0))
        let end = try await exchange.run(
            .init(exchange: number, send: send), system: asked.log_system ?? "", until: Date().addingTimeInterval(timeout), .init(
                mayGoOn: check,
                read: { answer in
                    if let piece = answer.piece { tell(.text(piece)) }
                    answer.say?.forEach { tell(.say($0)) }
                    if let queries = answer.queries { tell(.queries(queries.count)) }
                },
                run: { calls in
                    for call in calls where call.action != true { tell(.called(call.name)) }
                    var results: [String] = []
                    for call in calls where call.action == true {
                        results.append(try await perform(Action(name: call.name, arguments: call.arguments)))
                        try Task.checkCancellation()
                    }
                    if !results.isEmpty { try await check() }
                    let next: ModelExchange.Answer = try exchange.call(Tools(exchange: number, results: results))
                    next.ran?.forEach { tell(.ran($0.name, milliseconds: $0.ms)) }
                    return next
                }))
        tell(.done(asks: end.asks == true, silent: end.silent == true))
    }
}

/// An answer that only says that it is done.
struct AlenaNothing: Decodable {}

extension Date {
    /// Rounded up, so that a moment a fraction later than a note still comes after it.
    var alenaMilliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.up)) }
}
