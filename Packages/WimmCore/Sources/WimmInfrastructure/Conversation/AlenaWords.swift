import Foundation
import WimmDomain

/// What was said to Alyona and how her words are spoken; the rules are the core's
/// (`Rust/crates/wimm-core/src/alena/text.rs`, `commands.rs`). Every question throws when the
/// core is missing or fails, so a failure is never taken for «not addressed».
public struct AlenaWords: Sendable {
    /// What a request asks for in fixed words (`Command.kind`), without a model.
    public struct Command: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Sendable {
            case secretaryRun = "secretary_run", secretaryDecline = "secretary_decline"
            case taskStart = "task_start", taskResume = "task_resume", taskStatus = "task_status"
            case taskCancel = "task_cancel", taskDraft = "task_draft", taskContinue = "task_continue"
            case code
        }
        public let kind: Kind
        /// The task.
        public let text: String?
        /// What she says of it.
        public let say: String?
        /// Said instead of doing it when nobody called her by name.
        public let say_unnamed: String?
    }

    /// What the microphone heard while she speaks.
    public struct BargeIn: Decodable, Equatable, Sendable {
        /// He is cutting in.
        public let `is`: Bool
        /// His own words, without the echo known before.
        public let own: String
        /// All words heard: how many to skip from now on when this was her echo.
        public let words: Int
    }

    /// An answer given without a model.
    public struct Spoken: Decodable, Equatable, Sendable {
        public let say: [String]
        public let asks: Bool
    }

    private struct Question: RustCoreRequest {
        let op = "alena_hear"
        let surface: AlenaSurface
        let ask, text: String
        var reply: String?
        var skip_words, utf16_offset: Int?
        var offered, task_waiting, typed: Bool?
    }
    private struct Request: Decodable { let request: String? }
    private struct Text: Decodable { let text: String }
    private struct Is: Decodable { let `is`: Bool }
    private struct Over: Decodable { let `is`: Bool; let text: String }
    private struct Found: Decodable { let command: Command? }

    private let core: RustCore?
    private let surface: AlenaSurface

    public init(core: RustCore?, surface: AlenaSurface) {
        self.core = core
        self.surface = surface
    }

    private func hear<Answer: Decodable>(_ ask: String, _ text: String, _ more: (inout Question) -> Void = { _ in }) throws -> Answer {
        guard let core else { throw NoteReadError(code: "no_core") }
        var question = Question(surface: surface, ask: ask, text: text)
        more(&question)
        return try core.call(question)
    }

    /// The request after her name, "" when she was only called; nil when nobody called her.
    public func extract(_ text: String) throws -> String? { (try hear("extract", text) as Request).request }

    /// A typed request without her name before it.
    public func typed(_ text: String) throws -> String { (try hear("typed", text) as Text).text }

    /// The request without the closing «приём»; nil when it does not end so.
    public func over(_ text: String) throws -> String? {
        let over: Over = try hear("over", text)
        return over.is ? over.text : nil
    }

    public func isStop(_ text: String) throws -> Bool { (try hear("stop", text) as Is).is }

    public func bargeIn(_ text: String, reply: String, skipping words: Int) throws -> BargeIn {
        try hear("barge_in", text) { $0.reply = reply; $0.skip_words = words }
    }

    /// What was heard of `reply` when the voice was stopped at `utf16Offset`.
    public func heard(of reply: String, utf16Offset: Int) throws -> String {
        (try hear("heard", reply) { $0.utf16_offset = max(0, utf16Offset) } as Text).text
    }

    /// For the screen of the phone, for notices and for Studio's voice.
    public func withoutCitations(_ text: String) throws -> String { (try hear("without_citations", text) as Text).text }

    public func sentences(_ text: String) throws -> Spoken { try hear("sentences", text) }

    /// Nil: the model is asked. `offered`: she asked about a pass a short while ago.
    public func command(_ text: String, offered: Bool, taskWaiting: Bool, typed: Bool) throws -> Command? {
        (try hear("command", text) { $0.offered = offered; $0.task_waiting = taskWaiting; $0.typed = typed } as Found).command
    }
}
