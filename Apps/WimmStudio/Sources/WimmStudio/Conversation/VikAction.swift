import Foundation
import WimmInfrastructure

/// The things the model may do on the user's request in free wording
/// (user's decision 2026-11-22): the fixed phrases stay and need no model call.
/// Two more since 2026-12-02 start and end a work session (`VikWorkSession`).
/// None of them starts paid or irreversible work by itself: the secretary tool
/// only shows the question with its buttons, the code tool only opens a draft
/// the user sends with Enter, and closing a recording saves it like Stop.
/// Offered in a spoken and in a typed exchange alike (user's decision 2026-12-02);
/// a work-session check-in, which nobody asked for, gets none.
enum VikAction: String, CaseIterable, Sendable {
    case offerSecretaryPass = "offer_secretary_pass"
    case openCodeDraft = "open_code_draft"
    case finishRecording = "finish_recording"
    case startWorkSession = "start_work_session"
    case finishWorkSession = "finish_work_session"

    var summary: String {
        switch self {
        case .offerSecretaryPass:
            return "ACTION. The user asks in their own words to run the secretary pass over new notes («сделай секретарский проход», «пусть секретарь разберёт заметки»). This does NOT start a pass: it shows the question with «Запустить» / «Не сейчас» buttons. The pass starts only when the user presses the button or says «Алёна, да». Call only on a direct request in <question>; then tell the user to confirm."
        case .openCodeDraft:
            return "ACTION. The user asks to hand a task to the coding agent («скажи коду…», «задача для клода», «пусть код сделает…») or to work through an idea there («проработай эту идею в клод-код»: kind idea). Opens a draft in Claude Code; nothing is sent until the user presses Enter there. `task` is the user's request in their own words, complete, in Russian, with no additions of yours and no personal data they did not say. If <question> is only the command or a yes with no task, and your last reply in <recent_exchanges> offered a draft and said what it would hold, that offered task is the task: open it at once, do not ask again. At most once per exchange. Call only on a direct request in <question>."
        case .finishRecording:
            return "ACTION. The user asks to end the recording («закончи запись», «останови запись», «на этом всё, выключай»). A spoken request is already saved as a note and the microphone stays off after your reply; a typed one closes and saves the recording under way. Call only on a direct request in <question>."
        case .startWorkSession:
            return "ACTION. Starts working together on one task. Call when the user, speaking to you in <question>, says what they are going to do now and wants you with them («я сейчас сяду за налоги, побудь со мной», «работаем вместе», «веди меня», «последи, чтобы я не отвлёкся»), or takes your advice as the thing to do now («хорошо, делаю это»). Not for plans for later («потом сделаю…»). From now on the notes they dictate are the task's log: you get it with every question, and after five minutes of silence you are asked once whether to say a line. `task` is the task in the user's own words, one short phrase in Russian. Calling it during a session replaces the task."
        case .finishWorkSession:
            return "ACTION. Ends working together. Call when the user says in <question> that the task is done or that they stop («готово», «закончил», «хватит на сегодня», «отбой»). Never call it because the log looks finished: ask instead."
        }
    }

    var parametersJSON: String {
        switch self {
        case .startWorkSession:
            return #"{"type":"object","properties":{"task":{"type":"string"}},"required":["task"]}"#
        case .offerSecretaryPass, .finishRecording, .finishWorkSession:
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

    /// The task for `start_work_session`; nil when the arguments carry none.
    static func workTask(arguments: String) -> String? {
        guard let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
              let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty
        else { return nil }
        return String(task.prefix(300))
    }
}
