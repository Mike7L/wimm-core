//! What stays open between two calls of the app: the readers of one question each, her exchanges with a model, and the talks of the
//! iPhone, which are kept nowhere else.
//!
//! An exchange is a model's exchange (`model.rs`) with the same number. The app performs the actions the model asks for; the reads run
//! here, in `tools` and never while a reply is fed, so that the app can look at its microphone, the user's stop and private mode
//! between the reply and the reads, and again before the next request goes out.

use std::collections::HashMap;
use std::mem;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use chrono::{DateTime, Local, TimeDelta, Utc};
use serde_json::{json, Value};

use super::actions::{self, Action};
use super::audit::{self, Audit};
use super::log::{self, Reply};
use super::message::{self, Asked, Input, Work};
use super::prompt::prompt;
use super::reader::{Notes, Open, Reader};
use super::text::{self, Sentences};
use super::Surface;
use crate::letters::swift_trim;
use crate::library::{SnapshotError, StudioLibrary};
use crate::model::{Depth, Feed, Message, ModelError, Models, Provider, Role, Start, Tool};
use crate::Store;

#[cfg(test)]
mod tests;

/// Exchanges of a talk that she remembers, as many as Studio takes from the saved ones.
const MEMORY: usize = 5;
/// Of a question or its note, in bytes.
const LONGEST: usize = 64_000;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Fault {
    /// It is on, or its state was not given.
    PrivateMode,
    UnknownOp,
    /// The request does not fit its operation or the state of its exchange.
    Invalid,
    /// The reader or the talk is closed or never was.
    NotOpen,
    UnknownExchange,
    LibraryMissing,
    LibraryUnreadable,
}

impl From<ModelError> for Fault {
    fn from(error: ModelError) -> Fault {
        match error {
            ModelError::Invalid => Fault::Invalid,
            ModelError::UnknownExchange => Fault::UnknownExchange,
        }
    }
}

/// What the module uses of the core.
pub(crate) struct Around<'a> {
    pub(crate) store: &'a Store,
    pub(crate) library: &'a Mutex<StudioLibrary>,
    pub(crate) models: &'a Models,
}

#[derive(Default)]
pub(crate) struct Alena {
    open: Mutex<Opened>,
}

/// Numbers are not reused within a core.
#[derive(Default)]
struct Opened {
    last: u64,
    readers: HashMap<u64, Arc<Reading>>,
    talks: HashMap<u64, Talk>,
    exchanges: HashMap<u64, Arc<Exchange>>,
}

/// Oldest first.
type Talk = Arc<Mutex<Vec<Reply>>>;

/// What a question may read and do.
pub(crate) struct Terms {
    pub(crate) surface: Surface,
    pub(crate) open: Open,
    /// File name of the note that is being recorded, "" for none.
    pub(crate) exclude: String,
    /// The name of the local time zone.
    pub(crate) zone: String,
    pub(crate) actions: Vec<Action>,
    pub(crate) search: bool,
}

/// The reader of one question. Nothing is read before it is asked for: a fixed phrase needs no notes.
struct Reading {
    terms: Terms,
    reader: Mutex<Option<Arc<Reader>>>,
    /// The first pages. Whoever needs them while they are being read waits for them.
    early: Mutex<Option<String>>,
    /// How the notes were listed, in numbers for the event log.
    listed: Mutex<Value>,
}

struct Exchange {
    /// The number of its reader.
    reading: u64,
    surface: Surface,
    reader: Arc<Reader>,
    talk: Option<Talk>,
    input: Input,
    /// The question in the user's own words.
    query: String,
    /// The same as it was sent: with what he had heard of a reply that he stopped.
    sent: String,
    /// Her memory as it was sent.
    recent: Option<String>,
    said: Mutex<Said>,
}

#[derive(Default)]
struct Said {
    answer: String,
    sentences: Sentences,
    /// The calls of the last reply that wait for their results.
    calls: Vec<Call>,
    /// Actions and web searches, for the saved exchange.
    done: Vec<String>,
    /// A whole answer that may be saved.
    is_whole: bool,
}

struct Call {
    name: String,
    arguments: String,
    is_action: bool,
}

/// A question, or the silence that stands for one.
pub(crate) struct Ask {
    pub(crate) reader: u64,
    pub(crate) talk: Option<u64>,
    pub(crate) query: String,
    pub(crate) input: Input,
    pub(crate) work: Option<Work>,
    /// She was stopped: what was heard of her last reply.
    pub(crate) interrupted: Option<String>,
    pub(crate) provider: Provider,
    pub(crate) model: String,
    pub(crate) depth: Option<Depth>,
    pub(crate) log_text: bool,
}

pub(crate) struct Save {
    pub(crate) reader: u64,
    /// None: a fixed phrase was answered without a model.
    pub(crate) exchange: Option<u64>,
    /// As the user sees it. A check-in has its own.
    pub(crate) request: String,
    pub(crate) answer: String,
    /// The path of the note in the library. None: there is no note.
    pub(crate) source: Option<String>,
    /// The note of a fixed phrase.
    pub(crate) note: Option<String>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Reading {
    /// Notes that could not be listed are looked for again each time.
    fn reader(&self, around: &Around) -> Arc<Reader> {
        let mut reader = lock(&self.reader);
        if let Some(reader) = &*reader {
            reader.look_again(|| self.list(around));
            return reader.clone();
        }
        reader.insert(Arc::new(Reader::open(around.store, self.list(around), &self.terms.open))).clone()
    }

    fn list(&self, around: &Around) -> Notes {
        let began = Instant::now();
        let notes = lock(around.library).snapshot(&self.terms.exclude).map(Arc::new).map_err(|error| match error {
            SnapshotError::Missing => "library_missing",
            SnapshotError::Unreadable => "library_unreadable",
        });
        *lock(&self.listed) = match &notes {
            Ok(notes) => json!({"count":notes.len(), "failed":notes.failed, "ms":began.elapsed().as_millis() as u64}),
            Err(code) => json!({"unread":code}),
        };
        notes
    }

    /// The first pages, read once. With `require_notes`, notes that cannot be read are a failure and are looked for again
    /// next time: a read made ahead of the question must not hand it a failure that may be over by then.
    fn preload(&self, around: &Around, require_notes: bool) -> Result<String, Fault> {
        let mut early = lock(&self.early);
        if let Some(text) = &*early {
            return Ok(text.clone());
        }
        let read = self.reader(around).preload(require_notes);
        match read {
            Ok(text) => Ok(early.insert(text).clone()),
            Err(code) => {
                *lock(&self.reader) = None;
                Err(if code == "library_missing" { Fault::LibraryMissing } else { Fault::LibraryUnreadable })
            }
        }
    }
}

impl Alena {
    pub(crate) fn open(&self, terms: Terms) -> Result<u64, Fault> {
        if terms.surface == Surface::Phone && !terms.actions.is_empty() {
            return Err(Fault::Invalid);
        }
        let mut open = lock(&self.open);
        open.last += 1;
        let number = open.last;
        open.readers.insert(number, Arc::new(Reading { terms, reader: Mutex::default(), early: Mutex::default(), listed: Mutex::default() }));
        Ok(number)
    }

    pub(crate) fn open_talk(&self) -> u64 {
        let mut open = lock(&self.open);
        open.last += 1;
        let number = open.last;
        open.talks.insert(number, Talk::default());
        number
    }

    pub(crate) fn close_talk(&self, talk: u64) {
        lock(&self.open).talks.remove(&talk);
    }

    /// With everything that was asked through it.
    pub(crate) fn close(&self, models: &Models, reader: u64) {
        let (reading, exchanges) = {
            let mut open = lock(&self.open);
            let numbers: Vec<u64> = open.exchanges.iter().filter(|(_, exchange)| exchange.reading == reader).map(|(number, _)| *number).collect();
            let exchanges: Vec<_> = numbers.iter().filter_map(|number| open.exchanges.remove_entry(number)).collect();
            (open.readers.remove(&reader), exchanges)
        };
        for (number, _) in &exchanges {
            models.close(*number);
        }
        // Freed after the lock: the notes of a whole library may go with it.
        drop((reading, exchanges));
    }

    /// The model's side of an exchange ends. A whole answer can still be saved, until its reader is closed; anything else is dropped,
    /// also what is being read for it now.
    pub(crate) fn end(&self, exchange: u64) {
        let mut open = lock(&self.open);
        let ended = open.exchanges.get(&exchange).is_some_and(|exchange| !lock(&exchange.said).is_whole);
        let dropped = if ended { open.exchanges.remove(&exchange) } else { None };
        drop(open);
        drop(dropped);
    }

    fn reading(&self, reader: u64) -> Result<Arc<Reading>, Fault> {
        lock(&self.open).readers.get(&reader).cloned().ok_or(Fault::NotOpen)
    }

    fn exchange(&self, number: u64) -> Result<Arc<Exchange>, Fault> {
        lock(&self.open).exchanges.get(&number).cloned().ok_or(Fault::UnknownExchange)
    }

    pub(crate) fn preload(&self, around: &Around, reader: u64, require_notes: bool) -> Result<Value, Fault> {
        let text = self.reading(reader)?.preload(around, require_notes)?;
        // Closed meanwhile: nobody waits for it.
        let notes = lock(&self.reading(reader)?.listed).clone();
        Ok(json!({"text":text, "notes":notes}))
    }

    pub(crate) fn read(&self, around: &Around, reader: u64, name: &str, arguments: &str) -> Result<Value, Fault> {
        let began = Instant::now();
        let text = self.reading(reader)?.reader(around).read(name, arguments);
        let mut told = ran(name, began, &text);
        self.reading(reader)?;
        told["text"] = json!(text);
        Ok(told)
    }

    /// The first request, or in words why there is none.
    pub(crate) fn ask(&self, around: &Around, ask: Ask, now: DateTime<Utc>) -> Result<Value, Fault> {
        let Ask { reader: reading_number, talk, query, input, work, interrupted, provider, model, depth, log_text } = ask;
        let reading = self.reading(reading_number)?;
        let Terms { surface, zone, actions, search, .. } = &reading.terms;
        let is_phone = *surface == Surface::Phone;
        if is_phone != (input == Input::Live) || (is_phone && work.is_some()) || (!is_phone && talk.is_some()) {
            return Err(Fault::Invalid);
        }
        let talk = talk.map(|talk| lock(&self.open).talks.get(&talk).cloned().ok_or(Fault::NotOpen)).transpose()?;
        if matches!(&input, Input::Note(note) if note.len() > LONGEST) {
            return Ok(json!({"refused":"Заметка слишком длинная для одного запроса. Она сохранена; задай вопрос отдельной записью."}));
        }
        if query.len() > LONGEST {
            return Ok(json!({"refused":"Вопрос слишком длинный для одного запроса."}));
        }
        let query = if is_phone { without_name(query) } else { query };
        let is_check_in = matches!(input, Input::CheckIn(_));

        let mut context = reading.preload(around, false)?;
        let reader = reading.reader(around);
        let asked = match &input {
            Input::Note(note) => Some(note),
            Input::Typed | Input::Live => Some(&query),
            Input::CheckIn(_) => None,
        };
        let now = now.with_timezone(&Local);
        if let Some(day) = asked.and_then(|asked| reader.past_day(asked, now.date_naive())) {
            context = format!("{context}\n\n{day}");
        }
        let session = work.as_ref().map(|work| work.block(&reader.session_log(work.started), &now));
        let recent = match &talk {
            _ if is_check_in => None,
            Some(talk) => remembered(&lock(talk), now),
            None if is_phone => None,
            None => reader.recent_exchanges(work.as_ref().map(|work| work.started)),
        };
        let sent = match interrupted {
            Some(heard) => format!("{}\n\n{query}", text::interruption_note(&heard)),
            None => query.clone(),
        };
        let text = Asked { input: &input, query: &sent, context: &context, session: session.as_deref(), recent: recent.as_deref() }.message(&now, zone);

        let reads = reader.tools().into_iter()
            .map(|tool| Tool { name: tool.name.into(), description: tool.description.into(), parameters: tool.parameters });
        // Nobody asked for anything at a check-in. The order never changes, so the provider keeps the declarations cached.
        let actions = Action::ALL.into_iter().filter(|action| !is_check_in && actions.contains(action))
            .map(|action| Tool { name: action.name().into(), description: action.description().into(), parameters: action.parameters().into() });
        let system = prompt(*surface);
        let start = Start {
            provider, model, system: system.clone(), messages: vec![Message { role: Role::User, text }], depth, temperature: None,
            tools: reads.chain(actions).collect(), search: *search, log_text,
        };
        let mut answer = around.models.start(start)?;
        let number = answer["exchange"].as_u64().ok_or(Fault::Invalid)?;
        answer["context_bytes"] = json!(context.len());
        answer["notes"] = lock(&reading.listed).clone();
        if log_text {
            answer["log_system"] = json!(system);
        }
        if let Input::CheckIn(quiet) = &input {
            answer["request"] = json!(message::check_in_request(*quiet));
        }
        let exchange = Exchange { reading: reading_number, surface: *surface, reader, talk, input, query, sent, recent, said: Mutex::default() };
        let mut open = lock(&self.open);
        if !open.readers.contains_key(&reading_number) {
            drop(open);
            around.models.close(number);
            return Err(Fault::NotOpen);
        }
        open.exchanges.insert(number, Arc::new(exchange));
        Ok(answer)
    }

    /// What arrived from a model, for any exchange of the core: one of hers is also told what to say and which calls are actions.
    pub(crate) fn feed(&self, models: &Models, feed: Feed, now: DateTime<Utc>) -> Result<Value, ModelError> {
        let Ok(exchange) = self.exchange(feed.exchange) else { return models.feed(feed) };
        // The app cannot run her reads: `tools` gives the results.
        if feed.results.is_some() {
            return Err(ModelError::Invalid);
        }
        models.feed(feed).map(|answer| exchange.told(answer, now))
    }

    /// Runs the reads of the last reply and returns their results with those of the actions, `results`, in the order of the calls.
    pub(crate) fn tools(&self, around: &Around, number: u64, results: Vec<String>, now: DateTime<Utc>) -> Result<Value, Fault> {
        let exchange = self.exchange(number)?;
        let calls = {
            let mut said = lock(&exchange.said);
            if said.calls.is_empty() || said.calls.iter().filter(|call| call.is_action).count() != results.len() {
                return Err(Fault::Invalid);
            }
            mem::take(&mut said.calls)
        };
        let mut results = results.into_iter();
        let (mut texts, mut done, mut reads) = (Vec::new(), Vec::new(), Vec::new());
        for Call { name, arguments, is_action } in &calls {
            if *is_action {
                let result = results.next().unwrap_or_default();
                done.push(actions::log_line(name, arguments, &result));
                texts.push(result);
                continue;
            }
            let began = Instant::now();
            let reading = self.reading(exchange.reading).map_err(|_| Fault::UnknownExchange)?;
            let text = reading.reader(around).read(name, arguments);
            // Closed meanwhile: what was read goes nowhere, and nothing more is read.
            self.exchange(number)?;
            reads.push(ran(name, began, &text));
            texts.push(text);
        }
        lock(&exchange.said).done.extend(done);
        let mut answer = exchange.told(around.models.feed(Feed::results(number, texts))?, now);
        answer["ran"] = json!(reads);
        Ok(answer)
    }

    /// The exchange as a file of the library, or in words why it is not saved.
    pub(crate) fn save(&self, store: &Store, save: Save, now: DateTime<Utc>) -> Result<Value, Fault> {
        let reading = self.reading(save.reader)?;
        if reading.terms.surface == Surface::Phone {
            return Ok(json!({"refused":"Разговор на iPhone не сохраняется."}));
        }
        let exchange = save.exchange.map(|number| self.exchange(number)).transpose()?;
        let mut request = save.request;
        let (input, context) = match &exchange {
            Some(exchange) => {
                if exchange.reading != save.reader || save.note.is_some() || !lock(&exchange.said).is_whole {
                    return Err(Fault::Invalid);
                }
                if let Input::CheckIn(quiet) = &exchange.input {
                    request = message::check_in_request(*quiet);
                }
                (exchange.input.clone(), exchange.context())
            }
            None => {
                let read = lock(&reading.reader).as_ref().map(|reader| reader.transcript()).unwrap_or_default();
                (save.note.map_or(Input::Typed, Input::Note), read)
            }
        };
        let (note, source) = match input {
            Input::Note(note) => (Some(note), save.source.ok_or(Fault::Invalid)?),
            Input::CheckIn(_) => (None, log::CHECK_IN.into()),
            Input::Typed | Input::Live => (None, log::TYPED.into()),
        };
        let audit = counts(&audit::exchange(&request, note.as_deref(), &context));
        let saved = log::save(store, &log::Exchange { request, answer: save.answer, note, context, source }, now);
        let mut answer = match saved {
            Ok(file) => json!({"file":file.to_string_lossy()}),
            Err(error) => json!({"refused":format!("Ответ не сохранён: {error}")}),
        };
        if let Some(audit) = audit {
            answer["audit"] = audit;
        }
        Ok(answer)
    }
}

/// Numbers for the event log, never a word of what was searched. None: nothing was.
fn counts(audit: &Audit) -> Option<Value> {
    (audit.queries > 0).then(|| json!({"queries":audit.queries, "suspect":audit.suspect, "strong":audit.strong}))
}

fn ran(name: &str, began: Instant, text: &str) -> Value {
    json!({"name":name, "ms":began.elapsed().as_millis() as u64, "bytes":text.len()})
}

/// A talk needs no name, but he says it. The name alone is still a question.
fn without_name(query: String) -> String {
    let rest = text::typed(&query);
    if rest.is_empty() { query } else { rest }
}

/// None: she has nothing to remember. The block is said to be of the last 24 hours, and a talk may stay open longer.
fn remembered(talk: &[Reply], now: DateTime<Local>) -> Option<String> {
    let recent: Vec<Reply> = talk.iter().filter(|reply| now.signed_duration_since(reply.date) <= TimeDelta::hours(24)).cloned().collect();
    (!recent.is_empty()).then(|| message::exchange_lines(&recent, &Local))
}

impl Exchange {
    /// All reads, then what was done: the audit takes a section after the first action for a forged one.
    fn context(&self) -> String {
        let read = self.reader.transcript();
        let said = lock(&self.said);
        let parts: Vec<&str> = [read.as_str()].into_iter().chain(said.done.iter().map(String::as_str)).filter(|part| !part.is_empty()).collect();
        parts.join("\n\n")
    }

    /// The model's answer with what the app does about it.
    fn told(&self, mut answer: Value, now: DateTime<Utc>) -> Value {
        let mut said = lock(&self.said);
        let is_check_in = matches!(self.input, Input::CheckIn(_));
        let mut say = Vec::new();
        if let Some(text) = answer["text"].as_str() {
            let piece = if answer["space"] == true { format!(" {text}") } else { text.to_string() };
            said.answer.push_str(&piece);
            // A check-in may be the one word for silence, so it is heard whole before any of it is spoken.
            if !is_check_in {
                say = said.sentences.append(&piece, false);
            }
        }
        if let Some(queries) = answer["queries"].as_array() {
            let queries: Vec<String> = queries.iter().filter_map(Value::as_str).map(str::to_string).collect();
            said.done.push(actions::searches(&queries));
        }
        if let Some(calls) = answer["calls"].as_array_mut() {
            for call in calls {
                let text = |field: &Value| field.as_str().unwrap_or_default().to_string();
                let (name, arguments) = (text(&call["name"]), text(&call["arguments"]));
                let is_action = Action::ALL.iter().any(|action| action.name() == name);
                call["action"] = json!(is_action);
                said.calls.push(Call { name, arguments, is_action });
            }
        }
        if answer["done"] == true {
            if is_check_in && text::is_silent(&said.answer) {
                answer["silent"] = json!(true);
            } else if swift_trim(&said.answer).is_empty() {
                answer["done"].take();
                answer["failed"] = json!({"status":false, "code":4, "message":"Модель вернула пустой ответ"});
            } else {
                if is_check_in {
                    let whole = said.answer.clone();
                    say = said.sentences.append(&whole, false);
                }
                say.extend(said.sentences.append("", true));
                said.is_whole = true;
                // A check-in is nobody's exchange: its question waits for no answer.
                if !is_check_in && text::asks_the_user(&said.answer) {
                    answer["asks"] = json!(true);
                }
                let text = swift_trim(&said.answer).to_string();
                drop(said);
                if self.surface == Surface::Phone {
                    answer["audit"] = json!(self.audit());
                    self.remember(text, now);
                }
            }
        }
        let say = all_aloud(self.surface, &say);
        if !say.is_empty() {
            answer["say"] = json!(say);
        }
        without_nulls(answer)
    }

    fn remember(&self, answer: String, now: DateTime<Utc>) {
        let Some(talk) = &self.talk else { return };
        let mut talk = lock(talk);
        talk.push(Reply { file: PathBuf::new(), date: now, request: self.sent.clone(), answer, is_typed: false, is_check_in: false });
        let extra = talk.len().saturating_sub(MEMORY);
        talk.drain(..extra);
    }

    /// The phone saves nothing, so what left it for the web is looked at while the exchange is still here.
    fn audit(&self) -> Option<Value> {
        let memory = self.recent.as_ref().map(|recent| format!("### recent_exchanges\n\n{recent}\n\n")).unwrap_or_default();
        counts(&audit::exchange(&self.query, None, &(memory + &self.context())))
    }
}

/// Sentences as the voice gets them: references are for the eye.
pub(super) fn all_aloud(surface: Surface, sentences: &[String]) -> Vec<String> {
    let aloud = |sentence: &String| match surface {
        Surface::Studio => text::without_citations(sentence),
        Surface::Phone => text::spoken(sentence),
    };
    sentences.iter().map(|sentence| swift_trim(&aloud(sentence)).to_string()).filter(|sentence| !sentence.is_empty()).collect()
}

/// Asking an object for a field that it does not have adds the field.
fn without_nulls(mut answer: Value) -> Value {
    if let Some(fields) = answer.as_object_mut() {
        fields.retain(|_, value| !value.is_null());
    }
    answer
}
