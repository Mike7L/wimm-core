import Foundation
import WimmDomain

/// «Алёна» asks whether to start the secretary once the notes waiting for a pass
/// fill one packet (`Secretary.packetSourceKB`). When to ask and in what words is the
/// core's; a pass starts on the user's spoken yes (or an explicit «Алёна, запусти
/// секретаря»), never by itself. No model call for the question or the answer.
struct VikSecretaryOffer: Equatable {
    let pending: Int
    let bytes: Int
    let at: Date
    let question: String

    /// A yes long after the question is no longer an answer to it; the buttons go away then too.
    static let answerWindow: TimeInterval = 10 * 60
    /// Unprompted speech waits for at least this much quiet after the user's last word.
    static let quietBeforeSpeaking: Double = 5

    private struct Ask: RustCoreRequest {
        let op = "alena_offer"
        let pending, bytes, packet_bytes: Int
        var last_offered: Int?
    }

    private struct Answer: Decodable { let offer: Bool, question: String }

    private static func ask(_ request: Ask) throws -> Answer {
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        return try core.call(request)
    }

    /// `pending` 0: the user asked for a pass themself, so there is no backlog to name.
    init(pending: Int, bytes: Int, at: Date) throws {
        self.pending = pending
        self.bytes = bytes
        self.at = at
        question = try Self.ask(Ask(pending: pending, bytes: bytes, packet_bytes: 0)).question
    }

    func isFresh(now: Date = Date()) -> Bool { now.timeIntervalSince(at) <= Self.answerWindow }

    /// The backlog fills a packet, a whole one more than at the last question.
    static func isDue(pending: Int, bytes: Int, packetBytes: Int, lastOfferedBytes: Int?) throws -> Bool {
        try ask(Ask(pending: pending, bytes: bytes, packet_bytes: packetBytes, last_offered: lastOfferedBytes)).offer
    }
}
