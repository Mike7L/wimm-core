import Foundation
import WimmInfrastructure

/// What a model's reply would do, worked out by the Rust core: the sections it still needs
/// (`src/section_round.rs`), and which of its edits stand (`src/reply_check.rs`). Nothing is written here
/// (`SecretaryPacketApply.swift`).
extension SecretaryPacket {
    /// The packet as the core takes it. `input` is what the model was shown.
    struct Sent: Encodable {
        struct Digests: Encodable { let document: String, registry: String, queue: String }
        struct Version: Encodable {
            let id: String, file: String, sha256: String, text: String, analysis: String
            init(_ id: String, _ receipt: SecretaryReadReceipt) {
                self.id = id; file = receipt.file; sha256 = receipt.sha256; text = receipt.text; analysis = receipt.analysis
            }
        }
        let document: String, sha256: Digests, input: String, newSources: String
        let sources: [Version], previews: [Version], created: Int64, utcOffset: Int

        enum CodingKeys: String, CodingKey {
            case document, sha256, input, newSources = "new_sources", sources, previews, created, utcOffset = "utc_offset"
        }

        init(_ packet: SecretaryPacket, input: String) throws {
            guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
            guard packet.receipts.allSatisfy(\.allAvailableTextSupplied) else {
                throw Failure("Packet has incomplete text coverage; nothing applied.")
            }
            document = packet.task.workspace.document.path
            sha256 = Digests(document: SecretaryBookkeeping.digest(packet.documentData), registry: SecretaryBookkeeping.digest(packet.registryData),
                             queue: SecretaryBookkeeping.digest(packet.queueData))
            self.input = input
            newSources = String(decoding: try JSONSerialization.data(withJSONObject: packet.newSources), as: UTF8.self)
            sources = zip(packet.selected, packet.receipts).map(Version.init)
            previews = packet.previewReceipts.sorted { $0.key < $1.key }.map(Version.init)
            created = Int64((packet.task.createdAt.timeIntervalSince1970 * 1000).rounded(.down))
            utcOffset = TimeZone.current.secondsFromGMT(for: packet.task.createdAt)
        }
    }

    // MARK: - Sections

    enum Wanted: Encodable {
        /// What this reply asks for or could not reach.
        case reply(String)
        case sections([String])

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .reply(let text): try value.encode(["reply": text])
            case .sections(let ids): try value.encode(["sections": ids])
            }
        }
    }

    struct MoreSections: Decodable {
        /// The whole packet with the new sections.
        let input: String
        /// Only what is new, for a session that has the packet.
        let continuation: String?
        /// What the model is told of it. It stands in `input` too.
        let note: String?
        /// The sections the round was made for, and whether the reply asked for them by name.
        let sections: [String], isAsked: Bool
        /// Whole or in part.
        let supplied: [String]
        let partial: [String], notSupplied: [String]
        let blocks: [[String: String]]
        /// Bytes that the packet grew by.
        let growth: Int

        enum CodingKeys: String, CodingKey {
            case input, continuation, note, sections, isAsked = "is_asked", supplied, partial, notSupplied = "not_supplied", blocks, growth
        }
    }

    private struct SectionsQuestion: RustCoreRequest {
        let op = "secretary_sections"
        let `private` = PrivateMode.isEnabled
        let packet: Sent, want: Wanted
    }

    private struct SectionsAnswer: Decodable { let read: MoreSections?, refused: String? }

    /// One more read before the final answer. nil: the reply needs none, or what it could not reach does not fit.
    func moreSections(for want: Wanted, input: String, core: RustCore) throws -> MoreSections? {
        let answer: SectionsAnswer = try core.call(SectionsQuestion(packet: Sent(self, input: input), want: want))
        if let refused = answer.refused { throw Failure(refused) }
        return answer.read
    }

    // MARK: - Check

    /// What the model answered about the sources that its first reply had left undecided.
    struct Completion: Encodable {
        let reply: String, undecided: [String]
        /// The first reply's outcomes, by source: none of them may change. nil: checked before.
        var before: [String: String]? = nil
    }

    /// The packet and everything the model answered.
    struct Asked: Encodable {
        let packet: Sent, reply: String, completion: Completion?, status: String?, lazyCheck: Bool
        enum CodingKeys: String, CodingKey { case packet, reply, completion, status, lazyCheck = "lazy_check" }
    }

    private struct CheckQuestion: RustCoreRequest {
        let op = "secretary_check"
        let asked: Asked
        private enum CodingKeys: String, CodingKey { case op, `private` }

        func encode(to encoder: Encoder) throws {
            try asked.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(op, forKey: .op)
            try values.encode(PrivateMode.isEnabled, forKey: .private)
        }
    }

    private struct CheckAnswer: Decodable {
        struct Plan: Decodable {
            let summary: String, decisions: [SecretaryResult.SourceDecision], edits: [Edit], questions: [String], closings: [Closing]
        }
        struct Check: Decodable {
            let report: EditsReport, plan: Plan
            let asksToRead: Bool, sectionsNeeded: [String]
            let undecided: [String]?, completionPrompt: String?, statusPrompt: String?
            enum CodingKeys: String, CodingKey {
                case report, plan, undecided
                case asksToRead = "asks_to_read", sectionsNeeded = "sections_needed", completionPrompt = "completion_prompt"
                case statusPrompt = "status_prompt"
            }
        }
        let check: Check?, refused: String?
    }

    struct ReplyCheck {
        /// For `apply`, which checks the reply again.
        let asked: Asked
        let plan: Plan
        let report: EditsReport
        /// The reply asks for sections and is no answer yet.
        let asksToRead: Bool
        /// Sections that a refused edit needs.
        let sectionsNeeded: [String]
        /// Sources that the reply names nowhere, and the message that asks the model about them.
        let undecided: [String], completionPrompt: String?
        /// Asks for the status lines of the changed topics.
        let statusPrompt: String?
    }

    /// - Parameters:
    ///   - status: the model's answer to `statusPrompt`.
    ///   - lazy: do not trust a long list without reasons.
    func check(_ reply: String, completion: Completion? = nil, status: String? = nil, lazy: Bool = true,
               input: String, core: RustCore) throws -> ReplyCheck {
        let asked = Asked(packet: try Sent(self, input: input), reply: reply, completion: completion, status: status, lazyCheck: lazy)
        let answer: CheckAnswer = try core.call(CheckQuestion(asked: asked))
        guard let check = answer.check else { throw Failure(answer.refused ?? "The core did not check the reply.") }
        let plan = Plan(summary: check.plan.summary, sourceDecisions: check.plan.decisions, edits: check.plan.edits,
                        questions: check.plan.questions, closings: check.plan.closings)
        return ReplyCheck(asked: asked, plan: plan, report: check.report, asksToRead: check.asksToRead, sectionsNeeded: check.sectionsNeeded,
                          undecided: check.undecided ?? [], completionPrompt: check.completionPrompt, statusPrompt: check.statusPrompt)
    }
}
