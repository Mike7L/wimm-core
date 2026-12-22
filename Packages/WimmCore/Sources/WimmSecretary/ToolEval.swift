import Foundation
import WimmDomain
import WimmInfrastructure

/// The model-free eval of the read tools (`wimm-cli eval tools`): fixed calls on both
/// surfaces — Alyona's `VikContextTools` and the MCP server — and literal checks that
/// the expected notes and text come back. No model is called, nothing is written but the
/// run's own result files. Cases built from real usage hold personal text and live in
/// the library (`AgentState/ToolEval/`), never in the repository.
public enum ToolEval {
    public enum Surface: String, Codable, CaseIterable, Sendable { case vik, mcp }

    /// A JSON value, so a case can carry any tool arguments as written.
    public enum JSON: Codable, Sendable, Equatable {
        case null, bool(Bool), int(Int), double(Double), string(String), array([JSON]), object([String: JSON])

        public init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if box.decodeNil() { self = .null }
            else if let value = try? box.decode(Bool.self) { self = .bool(value) }
            else if let value = try? box.decode(Int.self) { self = .int(value) }
            else if let value = try? box.decode(Double.self) { self = .double(value) }
            else if let value = try? box.decode(String.self) { self = .string(value) }
            else if let value = try? box.decode([JSON].self) { self = .array(value) }
            else { self = .object(try box.decode([String: JSON].self)) }
        }

        public func encode(to encoder: Encoder) throws {
            var box = encoder.singleValueContainer()
            switch self {
            case .null: try box.encodeNil()
            case .bool(let value): try box.encode(value)
            case .int(let value): try box.encode(value)
            case .double(let value): try box.encode(value)
            case .string(let value): try box.encode(value)
            case .array(let value): try box.encode(value)
            case .object(let value): try box.encode(value)
            }
        }

        /// Compact JSON with sorted keys: the argument string a tool receives.
        public var text: String {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }

    public struct Call: Codable, Sendable, Equatable {
        public var tool: String
        public var args: JSON
        public init(tool: String, args: JSON = .object([:])) { self.tool = tool; self.args = args }
    }

    public struct Calls: Codable, Sendable, Equatable {
        public var vik: [Call]
        public var mcp: [Call]
        public init(vik: [Call] = [], mcp: [Call] = []) { self.vik = vik; self.mcp = mcp }
        public subscript(surface: Surface) -> [Call] { surface == .vik ? vik : mcp }
    }

    public struct Expect: Codable, Sendable, Equatable {
        /// Note IDs (or unique prefixes, case-insensitive) that must appear in the output.
        public var noteIds: [String]
        /// Literal text that must appear in the output (case-sensitive).
        public var text: [String]
        public init(noteIds: [String] = [], text: [String] = []) { self.noteIds = noteIds; self.text = text }
        public var isEmpty: Bool { noteIds.isEmpty && text.isEmpty }
    }

    public struct Case: Codable, Sendable, Equatable {
        public var id: String
        public var origin: String?
        public var kind: String?
        public var question: String?
        /// When the question was asked (ISO 8601): Alyona's windows and MCP's "now".
        public var asOf: String
        /// `Recordings/<file>` of the spoken question's note, relative to the library; nil when typed.
        public var currentNote: String?
        public var calls: Calls
        public var expect: Expect
        /// Why the calls are expected to miss today; a pass then reports the gap closed.
        public var knownGap: String?
        public var note: String?

        public init(id: String, origin: String? = nil, kind: String? = nil, question: String? = nil, asOf: String,
                    currentNote: String? = nil, calls: Calls, expect: Expect = Expect(), knownGap: String? = nil, note: String? = nil) {
            self.id = id; self.origin = origin; self.kind = kind; self.question = question; self.asOf = asOf
            self.currentNote = currentNote; self.calls = calls; self.expect = expect; self.knownGap = knownGap; self.note = note
        }

        public var date: Date? { ToolEval.date(asOf) }
    }

    public enum Status: String, Codable, Sendable, CaseIterable {
        /// Every expectation met.
        case pass
        /// An expectation missed on a case with no known gap.
        case fail
        /// Known gap, still missing.
        case gapOpen = "gap_open"
        /// Known gap, now found.
        case gapClosed = "gap_closed"
        /// No expectations (a replayed call): every call answered without an error.
        case ok
        /// A call returned an error or broke a limit.
        case error
        /// No calls for this surface.
        case skipped
    }

    public struct CallResult: Codable, Sendable, Equatable {
        public var tool: String
        public var args: String
        public var isError: Bool
        public var bytes: Int
        public var output: String
        public var milliseconds: Int

        public init(tool: String, args: String, isError: Bool, bytes: Int, output: String, milliseconds: Int) {
            self.tool = tool; self.args = args; self.isError = isError
            self.bytes = bytes; self.output = output; self.milliseconds = milliseconds
        }
    }

    public struct Outcome: Codable, Sendable, Equatable {
        public var caseId: String
        public var surface: Surface
        public var status: Status
        public var calls: [CallResult]
        public var missingNoteIds: [String]
        public var missingText: [String]
        public var problems: [String]
        public var knownGap: String?

        public init(caseId: String, surface: Surface, status: Status, calls: [CallResult], missingNoteIds: [String],
                    missingText: [String], problems: [String], knownGap: String?) {
            self.caseId = caseId; self.surface = surface; self.status = status; self.calls = calls
            self.missingNoteIds = missingNoteIds; self.missingText = missingText; self.problems = problems; self.knownGap = knownGap
        }
    }

    /// The largest result either surface may hand a model in one call.
    public static let resultByteLimit: [Surface: Int] = [.vik: 64_000, .mcp: 120_000]

    /// Grades one surface's call results against the case.
    public static func grade(_ testCase: Case, surface: Surface, results: [CallResult]) -> Outcome {
        var problems: [String] = []
        for (index, result) in results.enumerated() {
            if result.isError { problems.append("call \(index + 1) \(result.tool): \(result.output.prefix(160))") }
            if let limit = resultByteLimit[surface], result.bytes > limit {
                problems.append("call \(index + 1) \(result.tool): \(result.bytes) bytes > \(limit)")
            }
        }
        let output = results.map(searchable).joined(separator: "\n")
        let lowered = output.lowercased()
        let missingIds = testCase.expect.noteIds.filter { !lowered.contains($0.lowercased()) }
        let missingText = testCase.expect.text.filter { !output.contains($0) }
        let status: Status
        if results.isEmpty { status = .skipped }
        else if testCase.expect.isEmpty { status = problems.isEmpty ? .ok : .error }
        else {
            let found = missingIds.isEmpty && missingText.isEmpty
            switch (found, testCase.knownGap != nil) {
            case _ where !problems.isEmpty: status = .error
            case (true, false): status = .pass
            case (true, true): status = .gapClosed
            case (false, true): status = .gapOpen
            case (false, false): status = .fail
            }
        }
        return Outcome(caseId: testCase.id, surface: surface, status: status, calls: results,
                       missingNoteIds: missingIds, missingText: missingText, problems: problems, knownGap: testCase.knownGap)
    }

    /// Keys whose values only repeat what was asked (queries, unmatched words, missing IDs).
    static let echoKeys: Set<String> = ["query", "queries", "reports", "unmatchedTerms", "omittedForBudget", "missing"]

    /// The part of one result an expectation may match: no errors, no echo of the
    /// arguments, and JSON strings unescaped (Alyona's encoder writes `\/`), so the same
    /// literal grades alike on both surfaces.
    static func searchable(_ result: CallResult) -> String {
        guard !result.isError else { return "" }
        if let data = result.output.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) {
            var strings: [String] = []
            func collect(_ value: Any) {
                switch value {
                case let text as String: strings.append(text)
                case let list as [Any]: list.forEach(collect)
                case let map as [String: Any]: for (key, item) in map where !echoKeys.contains(key) { collect(item) }
                default: break
                }
            }
            collect(object)
            return strings.joined(separator: "\n")
        }
        // MCP search_notes heads its text with the query it was given.
        if result.tool == "search_notes" { return result.output.split(separator: "\n", maxSplits: 1).dropFirst().joined() }
        return result.output
    }

    // MARK: Cases on disk

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// JSON lines; blank lines and lines starting with `//` are skipped.
    public static func cases(jsonLines text: String) throws -> [Case] {
        let decoder = decoder()
        var cases: [Case] = []
        for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("//") else { continue }
            do { cases.append(try decoder.decode(Case.self, from: Data(trimmed.utf8))) }
            catch { throw CaseError(line: number + 1, reason: "\(error)") }
        }
        let ids = cases.map(\.id)
        if let duplicate = ids.first(where: { id in ids.filter { $0 == id }.count > 1 }) {
            throw CaseError(line: 0, reason: "duplicate case id \(duplicate)")
        }
        return cases
    }

    public struct CaseError: LocalizedError {
        public let line: Int
        public let reason: String
        public var errorDescription: String? { line > 0 ? "case line \(line): \(reason)" : reason }
    }

    /// `YYYY-MM-DD`, ISO 8601 with a zone, or local `YYYY-MM-DDTHH:MM[:SS]`.
    public static func date(_ text: String, timeZone: TimeZone = .current) -> Date? {
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let iso = ISO8601DateFormatter(); iso.formatOptions = options
            if let date = iso.date(from: text) { return date }
        }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX"); local.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
            local.dateFormat = format
            if let date = local.date(from: text) { return date }
        }
        return nil
    }

    // MARK: Replay of Alyona's saved reads

    /// The model's and code's reads that `VikContextTools.read` can run again.
    public static let vikReadTools: Set<String> = [
        "previous_note", "notes_today", "notes_last_hour", "search_notes", "read_note", "document_outline",
        "document_find", "document_section", "document_blocks", "open_items", "secretary_questions",
    ]

    /// Every read saved in one `Conversation/vik/<UUID>.md` as a case without
    /// expectations: replayed, it must still answer without an error and within the
    /// limit. Block IDs belong to the document of that day, so calls that name them
    /// are left out. Nil for a file of another shape or with no replayable read.
    public static func replayCase(fileName: String, text: String) -> Case? {
        guard let entry = VikReplyLog.parse(text) else { return nil }
        let source = VikReplyLog.source(of: text)
        let note = source.flatMap { $0.hasPrefix("Recordings/") ? $0 : nil }
        // A spoken question starts at its note; a typed one has no note, and its reply was
        // saved seconds after it: that bound can only add a note, never lose one it saw.
        let asOf = note.flatMap { FileStore.recordingDateFromFileName(URL(fileURLWithPath: $0)) } ?? entry.date
        var calls: [Call] = []
        if let context = text.range(of: "\n## Прочитанный контекст\n") {
            for line in text[context.upperBound...].split(separator: "\n") where line.hasPrefix("### ") {
                let header = line.dropFirst(4)
                let name = String(header.prefix { $0 != " " })
                guard vikReadTools.contains(name), !["document_section", "document_blocks"].contains(name) else { continue }
                let argsText = header.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
                guard let args = try? decoder().decode(JSON.self, from: Data((argsText.isEmpty ? "{}" : argsText).utf8)) else { continue }
                calls.append(Call(tool: name, args: args))
            }
        }
        guard !calls.isEmpty else { return nil }
        let stem = (fileName as NSString).deletingPathExtension
        return Case(id: "replay-\(stem.prefix(8).lowercased())", origin: "vik:\(stem.prefix(8))", kind: "replay",
                    asOf: iso(asOf), currentNote: note, calls: Calls(vik: calls))
    }

    public static func iso(_ date: Date, timeZone: TimeZone = .current) -> String {
        let format = ISO8601DateFormatter(); format.timeZone = timeZone
        format.formatOptions = [.withInternetDateTime]
        return format.string(from: date)
    }

    // MARK: Comparing two runs

    public struct Change: Codable, Sendable, Equatable {
        public var caseId: String
        public var surface: Surface
        public var before: Status?
        public var after: Status?
        /// Calls whose output differs, by index.
        public var changedCalls: [Int]
    }

    /// Status and output changes between two runs, case by case and surface by surface.
    public static func compare(_ before: [Outcome], _ after: [Outcome]) -> [Change] {
        func key(_ outcome: Outcome) -> String { "\(outcome.caseId)\u{1}\(outcome.surface.rawValue)" }
        let old = Dictionary(before.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(after.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var changes: [Change] = []
        for name in Set(old.keys).union(new.keys).sorted() {
            let a = old[name], b = new[name]
            // A case on one side only is listed by its status; its calls have nothing to differ from.
            let changed = a == nil || b == nil ? [] : (0..<max(a?.calls.count ?? 0, b?.calls.count ?? 0)).filter { index in
                let x = a.flatMap { index < $0.calls.count ? $0.calls[index] : nil }
                let y = b.flatMap { index < $0.calls.count ? $0.calls[index] : nil }
                return x?.output != y?.output || x?.isError != y?.isError
            }
            guard a?.status != b?.status || !changed.isEmpty else { continue }
            let sample = (a ?? b)!
            changes.append(Change(caseId: sample.caseId, surface: sample.surface, before: a?.status, after: b?.status, changedCalls: changed))
        }
        return changes
    }
}

/// Runs cases against the live library and document: Alyona's reads through
/// `VikContextTools`, the agents' through an in-process `MCPRecallServer` limited to
/// read tools. Refuses in private mode, like every reader.
public struct ToolEvalRunner: Sendable {
    /// The MCP tools an eval may call: reads only, so no mark, note or queue is ever written.
    public static let mcpReadTools: Set<String> = [
        "search_notes", "recent_notes", "get_note", "get_note_image", "document_outline", "document_section",
        "document_find", "document_blocks", "document_open_items",
    ]

    public let document: URL?
    public let reviewQueue: URL?
    public let library: @Sendable () async -> RecallLibrary
    public let files: VikContextTools.Files
    public let load: VikContextTools.Load
    /// The Rust reader for a question note, as Studio and the iPhone use it.
    /// `nil` reads through Swift.
    public let reader: (@Sendable (URL) -> VikContextTools.Reader)?
    public let baseDirectory: URL
    public let timeZone: TimeZone

    public init(document: URL?, reviewQueue: URL?, library: @escaping @Sendable () async -> RecallLibrary,
                files: @escaping VikContextTools.Files = { await FileRepository().recordings() },
                load: @escaping VikContextTools.Load = { await LibraryRecallSource.loadFiles($0) },
                reader: (@Sendable (URL) -> VikContextTools.Reader)? = nil,
                baseDirectory: URL = StoragePaths.baseDirectory(), timeZone: TimeZone = .current) {
        self.document = document; self.reviewQueue = reviewQueue; self.library = library
        self.files = files; self.load = load; self.reader = reader; self.baseDirectory = baseDirectory; self.timeZone = timeZone
    }

    public enum RunError: LocalizedError {
        case privateMode, badDate(String)
        public var errorDescription: String? {
            switch self {
            case .privateMode: "Wimm is in private mode: the tool eval reads note text and is refused."
            case .badDate(let text): "as_of is not a date: \(text)"
            }
        }
    }

    public func run(_ testCase: ToolEval.Case, surfaces: [ToolEval.Surface] = ToolEval.Surface.allCases,
                    documentText: String? = nil) async throws -> [ToolEval.Outcome] {
        if PrivateMode.isEnabled { throw RunError.privateMode }
        guard let asOf = testCase.date else { throw RunError.badDate(testCase.asOf) }
        let text = documentText ?? document.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        var outcomes: [ToolEval.Outcome] = []
        for surface in surfaces {
            let calls = testCase.calls[surface]
            var results: [ToolEval.CallResult] = []
            if !calls.isEmpty {
                switch surface {
                case .vik: results = try await runVik(testCase, calls: calls, asOf: asOf, document: text)
                case .mcp: results = await runMCP(calls, asOf: asOf)
                }
            }
            outcomes.append(ToolEval.grade(testCase, surface: surface, results: results))
        }
        return outcomes
    }

    private func runVik(_ testCase: ToolEval.Case, calls: [ToolEval.Call], asOf: Date, document: String) async throws -> [ToolEval.CallResult] {
        // A typed question has no note: Studio uses this placeholder, whose missing date makes asOf the bound.
        let source = testCase.currentNote.map { baseDirectory.appendingPathComponent($0) }
            ?? baseDirectory.appendingPathComponent("vik-typed-question")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let queue = reviewQueue
        let library = self.library
        let tools = VikContextTools(document: document, source: source, asOf: asOf, calendar: calendar,
                                    isAllowed: { true }, files: files, load: load,
                                    library: { await library() }, reader: reader?(source), replies: { _ in [] },
                                    reviewQueue: { queue.flatMap { try? String(contentsOf: $0, encoding: .utf8) } })
        var results: [ToolEval.CallResult] = []
        for call in calls {
            let args = call.args.text
            let started = Date()
            let output = try await tools.read(call.tool, arguments: args)
            // A case that expects evidence may well meet a read that finds nothing: that is
            // an answer, graded by the expectations. A replay counts it as an error.
            let isError = output.hasPrefix("error:") || (testCase.expect.isEmpty && output.hasPrefix("not_found:"))
            results.append(.init(tool: call.tool, args: args, isError: isError, bytes: output.utf8.count,
                                 output: output, milliseconds: Int(Date().timeIntervalSince(started) * 1000)))
        }
        return results
    }

    private func runMCP(_ calls: [ToolEval.Call], asOf: Date) async -> [ToolEval.CallResult] {
        let document = self.document
        let server = MCPRecallServer(now: { asOf }, timeZone: timeZone, allowedTools: Self.mcpReadTools,
                                     extraTools: SecretaryDocumentTools.mcpTools(document: { document }),
                                     extraInstructions: SecretaryDocumentTools.instructions, library: library)
        var results: [ToolEval.CallResult] = []
        for (index, call) in calls.enumerated() {
            let args = call.args.text
            let request = "{\"jsonrpc\":\"2.0\",\"id\":\(index + 1),\"method\":\"tools/call\",\"params\":{\"name\":\(ToolEval.JSON.string(call.tool).text),\"arguments\":\(args)}}"
            let started = Date()
            let reply = await server.handle(line: request) ?? ""
            let (output, isError) = Self.toolText(reply)
            results.append(.init(tool: call.tool, args: args, isError: isError, bytes: output.utf8.count,
                                 output: output, milliseconds: Int(Date().timeIntervalSince(started) * 1000)))
        }
        return results
    }

    /// The text content of a `tools/call` reply and its `isError` flag.
    static func toolText(_ reply: String) -> (String, Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            return ("invalid reply: \(reply.prefix(200))", true)
        }
        if let error = object["error"] as? [String: Any] { return ("rpc error: \(error["message"] ?? "")", true) }
        let result = object["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return (text, result["isError"] as? Bool ?? false)
    }
}
