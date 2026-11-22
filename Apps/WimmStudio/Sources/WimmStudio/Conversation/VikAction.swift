import Foundation
import WimmInfrastructure

/// The three things the model may do on the user's request in free wording
/// (user's decision 2026-11-22): the fixed phrases stay and need no model call.
/// None of them starts paid or irreversible work by itself: the secretary tool
/// only shows the question with its buttons, the code tool only opens a draft
/// the user sends with Enter, and closing a recording saves it like Stop.
/// Offered only in a spoken exchange; a typed question gets no action tools.
enum VikAction: String, CaseIterable, Sendable {
    case offerSecretaryPass = "offer_secretary_pass"
    case openCodeDraft = "open_code_draft"
    case finishRecording = "finish_recording"

    var summary: String {
        switch self {
        case .offerSecretaryPass:
            return "ACTION. The user asks in their own words to run the secretary pass over new notes («сделай секретарский проход», «пусть секретарь разберёт заметки»). This does NOT start a pass: it shows the question with «Запустить» / «Не сейчас» buttons. The pass starts only when the user presses the button or says «Алёна, да». Call only on a direct request in <question>; then tell the user to confirm."
        case .openCodeDraft:
            return "ACTION. The user asks to hand a task to the coding agent («скажи коду…», «задача для клода», «пусть код сделает…») or to work through an idea there («проработай эту идею в клод-код»: kind idea). Opens a draft in Claude Code; nothing is sent until the user presses Enter there. `task` is the user's request in their own words, complete, in Russian, with no additions of yours and no personal data they did not say. At most once per exchange. Call only on a direct request in <question>."
        case .finishRecording:
            return "ACTION. The user asks to end the recording («закончи запись», «останови запись», «на этом всё, выключай»). The note with the request is already saved; this keeps the microphone off after your reply. Call only on a direct request in <question>."
        }
    }

    var parametersJSON: String {
        switch self {
        case .offerSecretaryPass, .finishRecording:
            return #"{"type":"object","properties":{},"required":[]}"#
        case .openCodeDraft:
            return #"{"type":"object","properties":{"task":{"type":"string"},"kind":{"type":"string","enum":["task","idea"]}},"required":["task"]}"#
        }
    }

    /// The draft text for `open_code_draft`; nil when the arguments carry no task.
    static func draftTask(arguments: String) -> String? {
        guard let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
              let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty
        else { return nil }
        return args["kind"] as? String == "idea" ? "Проработай идею: \(task)" : task
    }
}
