import Foundation
import WimmDomain

/// One saved exchange (`Conversation/vik/<UUID>.md`, written and read by the core) for the
/// panel's feed: display only, never sent to a model.
struct VikReply: Decodable, Identifiable, Equatable, Sendable {
    let file: String
    let date: Date
    let request, answer: String
    /// Asked in the panel's text field, not by voice.
    let typed: Bool
    var id: String { file }

    private struct Day: RustCoreRequest {
        let op = "alena_replies"
        let day: String
    }
    private struct Answer: Decodable { let replies: [VikReply] }

    /// The exchanges of this local day, oldest first; nil when they could not be read.
    static func saved(on day: Date) -> [VikReply]? {
        let name = Date.ISO8601FormatStyle(timeZone: .current).year().month().day().format(day)
        guard let core = RustCore.current, let answer: Answer = try? core.call(Day(day: name)) else { return nil }
        return answer.replies
    }
}
