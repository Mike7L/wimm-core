//! Her operations of the core, as the app asks for them. Dates are milliseconds.

use chrono::{DateTime, Datelike, Local, NaiveDate, TimeDelta, Utc};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Map, Value};

use super::commands::{Command, TaskCommand, IDEA_IN_NOTE};
use super::exchange::{all_aloud, Alena, Around, Ask, Fault, Save, Terms};
use super::message::{Input, Work};
use super::reader::{forget_document, Document, Open};
use super::{actions, audit, commands, log, text, Surface};
use crate::letters::swift_trim;
use crate::library::StudioLibrary;
use crate::model::{Depth, Provider};

/// They send nothing and give nothing of the notes to a model.
const WITHOUT_PRIVATE: [&str; 6] = ["alena_hear", "alena_offer", "alena_close", "alena_talk_close", "alena_replies", "notes_evict"];

/// A question about what was said or is to be said, and what it needs besides the text.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hear {
    surface: Surface,
    text: String,
    ask: Heard,
    /// Her words that are being spoken, and how many words of `text` are known to be their echo.
    reply: Option<String>,
    skip_words: Option<usize>,
    /// Where in `text` the voice was stopped.
    utf16_offset: Option<usize>,
    /// The question about a pass was asked a short while ago.
    #[serde(default)]
    offered: bool,
    /// A prepared task waits for a yes.
    #[serde(default)]
    task_waiting: bool,
    /// The command was typed: her name may stand before it, and there is no note with a thought before that.
    #[serde(default)]
    typed: bool,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Heard {
    Extract,
    Typed,
    Over,
    Stop,
    BargeIn,
    Heard,
    Spoken,
    WithoutCitations,
    Sentences,
    Command,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Offer {
    pending: u64,
    bytes: u64,
    packet_bytes: u64,
    last_offered: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OpenReader {
    surface: Surface,
    document: Document,
    queue: Option<Document>,
    /// File name of the note that is being recorded.
    exclude: Option<String>,
    source_date: Option<i64>,
    as_of: i64,
    /// The identifier of the time zone, as she is told it.
    zone: String,
    #[serde(default)]
    actions: Vec<actions::Action>,
    search: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Preload {
    reader: u64,
    require_notes: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Read {
    reader: u64,
    name: String,
    arguments: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Note,
    Typed,
    Live,
    CheckIn,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Session {
    task: String,
    started: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Question {
    reader: u64,
    talk: Option<u64>,
    /// Empty at a check-in.
    query: String,
    input: Kind,
    /// The whole note, when the question was asked in one.
    note: Option<String>,
    /// How long a check-in's silence is.
    quiet: Option<i64>,
    work: Option<Session>,
    interrupted: Option<String>,
    provider: Provider,
    model: String,
    depth: Option<Depth>,
    log_text: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Results {
    exchange: u64,
    /// Of the actions, in the order of the calls.
    results: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ToSave {
    reader: u64,
    exchange: Option<u64>,
    request: String,
    answer: String,
    source: Option<String>,
    note: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Replies {
    /// `YYYY-MM-DD`, a local day.
    day: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Leaks {
    since: Option<i64>,
    /// Also the queries without a word that she had read.
    all: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OneReader {
    reader: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OneTalk {
    talk: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Nothing {}

fn fields<T: DeserializeOwned>(request: Map<String, Value>) -> Result<T, Fault> {
    serde_json::from_value(Value::Object(request)).map_err(|_| Fault::Invalid)
}

fn date(ms: i64) -> Result<DateTime<Utc>, Fault> {
    // Hours and days are counted from it, which fails at the ends of what a date can hold.
    DateTime::from_timestamp_millis(ms).filter(|date| (1..=9999).contains(&date.year())).ok_or(Fault::Invalid)
}

impl Alena {
    pub(crate) fn answer(&self, around: &Around, op: &str, mut request: Map<String, Value>) -> Result<Value, Fault> {
        if !WITHOUT_PRIVATE.contains(&op) && request.remove("private") != Some(Value::Bool(false)) {
            return Err(Fault::PrivateMode);
        }
        let now = Utc::now();
        match op {
            "alena_hear" => hear(&fields(request)?),
            "alena_offer" => {
                let Offer { pending, bytes, packet_bytes, last_offered } = fields(request)?;
                let is_due = commands::should_offer(bytes, packet_bytes, last_offered);
                Ok(json!({"offer":is_due, "question":commands::offer_question(pending, bytes)}))
            }
            "alena_open" => {
                let OpenReader { surface, document, queue, exclude, source_date, as_of, zone, actions, search } = fields(request)?;
                let open = Open { document, queue, source_date: source_date.map(date).transpose()?, as_of: date(as_of)? };
                let reader = self.open(Terms { surface, open, exclude: exclude.unwrap_or_default(), zone, actions, search })?;
                Ok(json!({"reader":reader}))
            }
            "alena_preload" => {
                let Preload { reader, require_notes } = fields(request)?;
                self.preload(around, reader, require_notes)
            }
            "alena_read" => {
                let Read { reader, name, arguments } = fields(request)?;
                self.read(around, reader, &name, &arguments)
            }
            "alena_ask" => self.ask(around, question(fields(request)?)?, now),
            "alena_tools" => {
                let Results { exchange, results } = fields(request)?;
                self.tools(around, exchange, results, now)
            }
            "alena_action" => actions::answer(&fields(request)?).ok_or(Fault::Invalid),
            "alena_save" => {
                let ToSave { reader, exchange, request, answer, source, note } = fields(request)?;
                self.save(around.store, Save { reader, exchange, request, answer, source, note }, now)
            }
            "alena_replies" => {
                let Replies { day } = fields(request)?;
                let day: NaiveDate = day.parse().map_err(|_| Fault::Invalid)?;
                let told = |reply: log::Reply| json!({
                    "file":reply.file.to_string_lossy(), "date":reply.date.timestamp_millis(), "request":reply.request, "answer":reply.answer,
                    "typed":reply.is_typed, "check_in":reply.is_check_in,
                });
                Ok(json!({"replies":log::replies(around.store, day, Local).into_iter().map(told).collect::<Vec<_>>()}))
            }
            // It prints what he read and what was searched: for his own eyes, and never in private mode.
            "alena_leaks" => {
                let Leaks { since, all } = fields(request)?;
                let audit::Leaks { text, strong } = audit::leaks(around.store, since.map(date).transpose()?, all, Local);
                Ok(json!({"text":text, "strong":strong}))
            }
            "alena_talk" => {
                let Nothing {} = fields(request)?;
                Ok(json!({"talk":self.open_talk()}))
            }
            "alena_talk_close" => {
                let OneTalk { talk } = fields(request)?;
                self.close_talk(talk);
                Ok(json!({}))
            }
            "alena_close" => {
                let OneReader { reader } = fields(request)?;
                self.close(around.models, reader);
                Ok(json!({}))
            }
            // What an open reader holds stays until it is closed.
            "notes_evict" => {
                let Nothing {} = fields(request)?;
                let mut library = around.library.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                let old = std::mem::replace(&mut *library, StudioLibrary::new(around.store.clone()));
                drop(library);
                drop(old);
                forget_document();
                Ok(json!({}))
            }
            _ => Err(Fault::UnknownOp),
        }
    }
}

fn hear(asked: &Hear) -> Result<Value, Fault> {
    let Hear { surface, text, ask, reply, skip_words, utf16_offset, offered, task_waiting, typed } = asked;
    Ok(match ask {
        Heard::Extract => json!({"request":text::extract(text)}),
        Heard::Typed => json!({"text":text::typed(text)}),
        Heard::Over => {
            let is = text::is_over(text);
            let request = text.rfind(char::is_whitespace).filter(|_| is).map_or(text.as_str(), |end| &text[..end]);
            json!({"is":is, "text":swift_trim(request)})
        }
        Heard::Stop => json!({"is":text::is_stop(text, *surface)}),
        Heard::BargeIn => {
            let heard = text::is_barge_in(text, reply.as_deref().ok_or(Fault::Invalid)?, skip_words.unwrap_or(0));
            json!({"is":heard.is, "own":heard.own, "words":heard.words})
        }
        Heard::Heard => json!({"text":text::heard(text, utf16_offset.ok_or(Fault::Invalid)?)}),
        Heard::Spoken => json!({"text":text::spoken(text)}),
        Heard::WithoutCitations => json!({"text":text::without_citations(text)}),
        // An answer that is given without a model, cut and judged as `feed` does it.
        Heard::Sentences => json!({"say":all_aloud(*surface, &text::Sentences::default().append(text, true)), "asks":text::asks_the_user(text)}),
        Heard::Command => {
            let text = if *typed { text::typed(text) } else { text.clone() };
            json!({"command":commands::command(&text, *offered, *task_waiting).map(|command| told(&command, *typed))})
        }
    })
}

/// The command with what she says of it: `say` when it is done, or at once when there is nothing to do, and `say_unnamed` in
/// place of doing it when nobody said her name or typed it.
fn told(command: &Command, is_typed: bool) -> Value {
    let mut told = command.json();
    let (field, text) = match command {
        Command::Secretary { run: true } => ("say", "Запускаю секретаря."),
        Command::Secretary { run: false } => ("say", "Хорошо, не запускаю."),
        Command::Task(TaskCommand::Start | TaskCommand::Resume) =>
            ("say_unnamed", "Для запуска обратись ко мне по имени или нажми кнопку в панели."),
        Command::Code { task } if task.is_empty() => ("say", "После слов «задача для кода» нет самой задачи."),
        Command::Code { task } if is_typed && task == IDEA_IN_NOTE => ("say", "После слова «идея» нет самой идеи."),
        _ => return told,
    };
    told[field] = json!(text);
    told
}

fn question(asked: Question) -> Result<Ask, Fault> {
    let Question { reader, talk, query, input, note, quiet, work, interrupted, provider, model, depth, log_text } = asked;
    let input = match (input, note, quiet) {
        (Kind::Note, Some(note), None) => Input::Note(note),
        (Kind::Typed, None, None) => Input::Typed,
        (Kind::Live, None, None) => Input::Live,
        (Kind::CheckIn, None, Some(quiet)) => Input::CheckIn(TimeDelta::try_milliseconds(quiet).ok_or(Fault::Invalid)?),
        _ => return Err(Fault::Invalid),
    };
    let work = work.map(|Session { task, started }| date(started).map(|started| Work { task, started })).transpose()?;
    Ok(Ask { reader, talk, query, input, work, interrupted, provider, model, depth, log_text })
}
