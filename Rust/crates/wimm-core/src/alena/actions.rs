//! What the model may do on the user's request in free wording. None of it starts paid or irreversible work: the secretary's pass and
//! Antigravity wait for the user's own yes, a draft for his Enter. The app does it and says how it went; what the model is told of
//! that, and what it sent, is here.

use serde::Deserialize;
use serde_json::{json, Map, Value};
use unicode_segmentation::UnicodeSegmentation;

use super::commands::{code_link, code_prompt, typed_code_prompt};
use crate::letters::swift_trim;

const ENDED: &str = "error: the exchange ended; nothing was done";
/// Of a work session's task: it goes out with every question.
const WORK_TASK: usize = 300;

/// In the order in which they are declared.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Action {
    OfferSecretaryPass,
    OpenCodeDraft,
    FinishRecording,
    StartWorkSession,
    FinishWorkSession,
    DelegateTask,
}

impl Action {
    pub(crate) const ALL: [Action; 6] = [
        Action::OfferSecretaryPass, Action::OpenCodeDraft, Action::FinishRecording, Action::StartWorkSession, Action::FinishWorkSession, Action::DelegateTask,
    ];

    pub(crate) fn name(self) -> &'static str {
        match self {
            Action::OfferSecretaryPass => "offer_secretary_pass",
            Action::OpenCodeDraft => "open_code_draft",
            Action::FinishRecording => "finish_recording",
            Action::StartWorkSession => "start_work_session",
            Action::FinishWorkSession => "finish_work_session",
            Action::DelegateTask => "delegate_task",
        }
    }

    pub(crate) fn description(self) -> &'static str {
        match self {
            Action::OfferSecretaryPass => "ACTION. The user asks in their own words to run the secretary pass over new notes («сделай секретарский проход», «пусть секретарь разберёт заметки»). This does NOT start a pass: it shows the question with «Запустить» / «Не сейчас» buttons. The pass starts only when the user presses the button or says «Алёна, да». Call only on a direct request in <question>; then tell the user to confirm.",
            Action::OpenCodeDraft => "ACTION. The user asks to hand a task to the coding agent («скажи коду…», «задача для клода», «пусть код сделает…») or to work through an idea there («проработай эту идею в клод-код»: kind idea). Opens a draft in Claude Code; nothing is sent until the user presses Enter there. `task` is the user's request in their own words, complete, in Russian, with no additions of yours and no personal data they did not say. If <question> is only the command or a yes with no task, and your last reply in <recent_exchanges> offered a draft and said what it would hold, that offered task is the task: open it at once, do not ask again. At most once per exchange. Call only on a direct request in <question>.",
            Action::FinishRecording => "ACTION. The user asks to end the recording («закончи запись», «останови запись», «на этом всё, выключай»). A spoken request is already saved as a note and the microphone stays off after your reply; a typed one closes and saves the recording under way. Call only on a direct request in <question>.",
            Action::StartWorkSession => "ACTION. Starts working together on one task. Call when the user, speaking to you in <question>, says what they are going to do now and wants you with them («я сейчас сяду за налоги, побудь со мной», «работаем вместе», «веди меня», «последи, чтобы я не отвлёкся»), or takes your advice as the thing to do now («хорошо, делаю это»). Not for plans for later («потом сделаю…»). From now on the notes they dictate are the task's log: you get it with every question, and after five minutes of silence you are asked once whether to say a line. `task` is the task in the user's own words, one short phrase in Russian. Calling it during a session replaces the task.",
            Action::FinishWorkSession => "ACTION. Ends working together. Call when the user says in <question> that the task is done or that they stop («готово», «закончил», «хватит на сегодня», «отбой»). Never call it because the log looks finished: ask instead.",
            Action::DelegateTask => "ACTION. The user asks to hand a task to Antigravity, the agent that works on this Mac («сделай это в антигравити», «поручи это агенту», «пусть антигравити проверит…»). This does NOT start it: it prepares the task and shows it in your panel with «Запустить» / «Отменить» buttons. It starts only when the user presses «Запустить» or says «Алёна, да» within five minutes. `task` is a complete instruction in Russian for an agent that has not heard this conversation: what to do and what result to report, from the user's words and what they referred to; no personal data they did not say. `continue`: true only when they ask to go on with Antigravity's last answer. The agent works in one project folder chosen in settings; the result names it. Call only on a direct request in <question>; then say in one phrase what you prepared and in which folder, and that it waits for «Алёна, да» or the button.",
        }
    }

    /// The form of its arguments, a JSON schema.
    pub(crate) fn parameters(self) -> &'static str {
        match self {
            Action::StartWorkSession => r#"{"type":"object","properties":{"task":{"type":"string"}},"required":["task"]}"#,
            Action::OfferSecretaryPass | Action::FinishRecording | Action::FinishWorkSession => r#"{"type":"object","properties":{},"required":[]}"#,
            Action::DelegateTask => r#"{"type":"object","properties":{"task":{"type":"string"},"continue":{"type":"boolean"}},"required":["task"]}"#,
            Action::OpenCodeDraft => r#"{"type":"object","properties":{"task":{"type":"string"},"kind":{"type":"string","enum":["task","idea"]}},"required":["task"]}"#,
        }
    }
}

/// Asked twice for one call: without `outcome`, what is to be done or why nothing is; then with it, what the model is told.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Request {
    action: Action,
    /// As the model wrote them.
    arguments: String,
    /// Where a code draft comes from. None: the request was typed, so there is no note behind it.
    note: Option<Source>,
    /// The folder a code draft opens in.
    folder: Option<String>,
    outcome: Option<Outcome>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Source {
    pub(crate) text: String,
    /// The note's path in the library.
    pub(crate) path: String,
}

/// What the app did.
#[derive(Clone, PartialEq, Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Outcome {
    /// Any action: the exchange was over, or private mode began.
    Ended,
    /// The secretary's question is on the screen.
    Shown,
    /// A code draft.
    Opened,
    NotOpened,
    AlreadyOpen,
    /// A recording: closed now, could not be closed, there was none, or stays closed after the reply.
    Closed,
    NotClosed,
    NotRecording,
    ClosedAfterReply,
    /// Working together.
    Started,
    Finished,
    NotRunning,
    /// A task for Antigravity, with what the user was told.
    Prepared(String),
    NotPrepared(String),
}

/// None: the outcome is not one of this action.
pub(crate) fn answer(request: &Request) -> Option<Value> {
    let Request { action, arguments, note, folder, outcome } = request;
    let result = |text: &str| json!({"result":text});
    if let Some(outcome) = outcome {
        return told(*action, outcome).map(|text| result(&text));
    }
    let arguments = Arguments::read(arguments);
    Some(match action {
        Action::OfferSecretaryPass | Action::FinishRecording | Action::FinishWorkSession => json!({}),
        Action::OpenCodeDraft => match arguments.task {
            Some(task) => draft(&if arguments.is_idea { format!("Проработай идею: {task}") } else { task }, note.as_ref(), folder.as_deref()),
            None => result("error: task required (the user's request in their words)"),
        },
        Action::StartWorkSession => match arguments.task {
            Some(task) => json!({"task":task.graphemes(true).take(WORK_TASK).collect::<String>()}),
            None => result("error: task required (what the user is going to do, in their words)"),
        },
        Action::DelegateTask => match arguments.task {
            Some(task) => json!({"task":task, "continue":arguments.goes_on}),
            None => result("error: task required (a complete instruction for the agent)"),
        },
    })
}

#[derive(Default)]
struct Arguments {
    /// Not empty.
    task: Option<String>,
    is_idea: bool,
    goes_on: bool,
}

impl Arguments {
    fn read(text: &str) -> Arguments {
        let Ok(given) = serde_json::from_str::<Map<String, Value>>(text) else { return Arguments::default() };
        let task = given.get("task").and_then(Value::as_str).map(swift_trim).filter(|task| !task.is_empty());
        Arguments {
            task: task.map(str::to_string),
            is_idea: given.get("kind").and_then(Value::as_str) == Some("idea"),
            // Models write 1 for true, too. A task not continued would start without what was done before.
            goes_on: given.get("continue").is_some_and(|value| value == true || value.as_f64() == Some(1.0)),
        }
    }
}

/// The one place where a draft for Claude Code is written: `{prompt, link}`, or why there is none.
pub(crate) fn draft(task: &str, note: Option<&Source>, folder: Option<&str>) -> Value {
    let prompt = match note {
        Some(Source { text, path }) => code_prompt(task, text, path),
        None => typed_code_prompt(task),
    };
    match code_link(&prompt, folder.map(swift_trim).filter(|folder| !folder.is_empty())) {
        Some(link) => json!({"prompt":prompt, "link":link}),
        None => json!({"result":"Задача слишком длинная для черновика. Она осталась в заметке."}),
    }
}

/// What the model hears of an action that was done or refused.
fn told(action: Action, outcome: &Outcome) -> Option<String> {
    let text = match (action, outcome) {
        (_, Outcome::Ended) => ENDED,
        (Action::OfferSecretaryPass, Outcome::Shown) =>
            "shown: the pass has NOT started. Buttons «Запустить» / «Не сейчас» are on screen after your reply; \
             it starts when the user presses «Запустить» or says «Алёна, да». Tell the user exactly that.",
        (Action::OpenCodeDraft, Outcome::Opened) => "Открыла черновик в Claude Code. Проверь текст и нажми Enter.",
        (Action::OpenCodeDraft, Outcome::NotOpened) => "Не удалось открыть Claude Code. Задача осталась в заметке.",
        (Action::OpenCodeDraft, Outcome::AlreadyOpen) => "error: a draft is already open for this request; do not open another",
        (Action::FinishRecording, Outcome::Closed) => "done: the recording is closed and saved; the microphone is off",
        (Action::FinishRecording, Outcome::NotClosed) => "error: the recording could not be closed right now; the user can press Stop",
        (Action::FinishRecording, Outcome::NotRecording) => "done: nothing is being recorded; the microphone is off",
        (Action::FinishRecording, Outcome::ClosedAfterReply) => "done: the recording is closed and saved; the microphone stays off after your reply",
        (Action::StartWorkSession, Outcome::Started) =>
            "started: you are working together on this task. The notes the user dictates from now on are its log; \
             you read it when they call you by name, and after five quiet minutes you may say one line. Tell them you are with them; \
             if the task does not show when it is done and they have not said, ask that one short question instead.",
        (Action::FinishWorkSession, Outcome::Finished) =>
            "done: working together is over; there will be no more check-ins. \
             Say in one phrase, from the log, what is done and what is left, if anything",
        (Action::FinishWorkSession, Outcome::NotRunning) => "error: no work together is running; nothing to end",
        (Action::DelegateTask, Outcome::NotPrepared(message)) => return Some(format!("error: nothing was prepared. {message}")),
        (Action::DelegateTask, Outcome::Prepared(message)) => return Some(format!(
            "prepared: NOT started. {message} It starts only when the user presses «Запустить» or says «Алёна, да» \
             within five minutes; «Алёна, нет» drops it. Tell the user exactly that, with the folder name, and do not end with a question.")),
        _ => return None,
    };
    Some(text.into())
}

/// What was done, for the saved exchange.
pub(crate) fn log_line(name: &str, arguments: &str, result: &str) -> String {
    format!("### {name} {arguments}\n\n{result}")
}

/// What the provider searched the web for: the user can read afterwards what left his Mac. One line for each query, since the audit
/// takes the lines one by one and would miss the rest of a longer one.
pub(crate) fn searches(queries: &[String]) -> String {
    let is_break = |c: char| matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    let line = |query: &String| format!("- {}", query.split(is_break).filter(|part| !part.is_empty()).collect::<Vec<_>>().join(" "));
    format!("### web_search\n\n{}", queries.iter().map(line).collect::<Vec<_>>().join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ask(more: Value) -> Option<Value> {
        let mut request = json!({"arguments":"{}"});
        request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        answer(&serde_json::from_value(request).unwrap())
    }

    #[test]
    fn a_draft_is_opened_from_the_arguments_and_told_by_its_outcome() {
        let open = |arguments: Value, note: Value| ask(json!({"action":"open_code_draft", "arguments":arguments.to_string(), "note":note, "folder":" "})).unwrap();
        let note = json!({"text":"Маяк мигает. Алёна, скажи коду починить маяк", "path":"Recordings/a.m4a"});
        let drafted = open(json!({"task":" почини маяк\n"}), note.clone());
        let prompt = drafted["prompt"].as_str().unwrap();
        assert!(prompt.contains("\n\nпочини маяк\n\n") && prompt.contains("Маяк мигает.") && prompt.ends_with("Источник: Recordings/a.m4a"), "{prompt}");
        assert!(drafted["link"].as_str().unwrap().starts_with("claude://code/new?q="), "no folder was set");
        let typed = open(json!({"task":"маяк", "kind":"idea"}), Value::Null);
        assert!(typed["prompt"].as_str().unwrap().ends_with("\n\nПроработай идею: маяк"));
        assert_eq!(open(json!({"task":"м".repeat(4_001)}), note)["result"], "Задача слишком длинная для черновика. Она осталась в заметке.");
        for wrong in [json!({}), json!({"task":" "}), json!({"task":1}), json!(["task"])] {
            assert_eq!(open(wrong, Value::Null)["result"], "error: task required (the user's request in their words)");
        }
        let told = |outcome: &str| ask(json!({"action":"open_code_draft", "outcome":outcome}));
        assert_eq!(told("opened"), Some(json!({"result":"Открыла черновик в Claude Code. Проверь текст и нажми Enter."})));
        assert_eq!(told("ended"), Some(json!({"result":ENDED})));
        assert_eq!(told("closed"), None, "an outcome of another action");
    }

    #[test]
    fn tasks_are_read_from_the_arguments() {
        let work = |arguments: Value| ask(json!({"action":"start_work_session", "arguments":arguments.to_string()})).unwrap();
        assert_eq!(work(json!({"task":"й".repeat(301)})), json!({"task":"й".repeat(300)}));
        assert_eq!(work(json!({})), json!({"result":"error: task required (what the user is going to do, in their words)"}));
        let hand_over = |arguments: &str| ask(json!({"action":"delegate_task", "arguments":arguments})).unwrap();
        assert_eq!(hand_over(r#"{"task":"проверь порт","continue":true}"#), json!({"task":"проверь порт", "continue":true}));
        assert_eq!(hand_over(r#"{"task":"проверь порт","continue":"true"}"#), json!({"task":"проверь порт", "continue":false}));
        assert_eq!(hand_over("{"), json!({"result":"error: task required (a complete instruction for the agent)"}));
        let told = ask(json!({"action":"delegate_task", "outcome":{"prepared":"Папка: маяк."}})).unwrap();
        assert!(told["result"].as_str().unwrap().starts_with("prepared: NOT started. Папка: маяк. It starts only when"));
        assert_eq!(ask(json!({"action":"finish_recording"})), Some(json!({})));
    }

    #[test]
    fn every_action_is_declared_under_the_name_it_is_asked_by() {
        for action in Action::ALL {
            assert_eq!(serde_json::from_value::<Action>(json!(action.name())).unwrap(), action);
            assert!(action.description().starts_with("ACTION. ") && serde_json::from_str::<Value>(action.parameters()).unwrap()["type"] == "object");
        }
    }

    #[test]
    fn a_query_is_one_line_in_the_saved_exchange() {
        let queries = ["цена\r\nпарома".to_string(), "маяк\u{2028}\n высота".to_string()];
        assert_eq!(searches(&queries), "### web_search\n\n- цена парома\n- маяк  высота");
    }
}
