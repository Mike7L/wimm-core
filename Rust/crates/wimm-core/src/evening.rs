//! The evening journal: one `.md` note per evening, found again by `journal.date` in its sidecar.
//! The window holds the page and sends it whole; what stands on a page, what the digest says and what becomes
//! of the note is decided here. Dates are computed in the system's time zone, which knows its clock changes.

mod digest;
mod page;

use std::collections::BTreeSet;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use chrono::{DateTime, Datelike, Days, Local, NaiveDate, NaiveTime, TimeDelta, TimeZone};
use serde::Deserialize;
use serde_json::{json, Value};

use self::digest::DayNote;
use self::page::{same, Page, DIGEST};
use crate::costs::first_moment;
use crate::evidence::{object, parse_whole, raw};
use crate::family::Fault;
use crate::history::{self, Origin};
use crate::identity::{date_from_file_name, RecordingIdentity, FILE_EXTENSION_KEY, RECORDING_ID_KEY};
use crate::journals_ops::{is_image, meta_of, names, plain_name};
use crate::letters::{nfc, without_bom};
use crate::note_change;
use crate::sidecar::{self, write_atomically, Refusal, Sidecar};
use crate::status_lines::MONTHS;
use crate::store::{file_base, sidecar_base, sidecar_path, strip_derived_audio_suffix, AUDIO_EXTENSIONS};
use crate::Store;

/// A note at half past midnight belongs to the evening before.
const DAY_STARTS: TimeDelta = TimeDelta::hours(4);
/// The name of the list below; another list needs another one.
const PROMPTS_NAME: &str = "fixed-v1";
const PROMPTS: [&str; 12] = [
    "Что сегодня было главным?",
    "Что осталось недоделанным?",
    "За что сегодня спасибо?",
    "Что удивило?",
    "Что было трудно?",
    "Что хочется запомнить из этого дня?",
    "С кем сегодня был хороший разговор?",
    "Что бы ты сделал иначе?",
    "Что дало энергию, а что забрало?",
    "Что завтра важнее всего?",
    "Чему научился сегодня?",
    "Где сегодня был собой?",
];

// MARK: - Days

fn day_of<Tz: TimeZone>(at: DateTime<Tz>) -> NaiveDate {
    (at - DAY_STARTS).naive_local().date()
}

/// From four in the morning to where the next evening begins, both included. In the nights when the clock changes that
/// is three or five o'clock, as in `day_of`: a note between two evenings would be found in neither.
fn evening<Tz: TimeZone>(day: NaiveDate, zone: &Tz) -> (DateTime<Tz>, DateTime<Tz>) {
    let begins = |day: NaiveDate| (first_moment(day.and_time(NaiveTime::MIN), zone) + DAY_STARTS).with_timezone(zone);
    (begins(day), begins(day + Days::new(1)))
}

fn title(day: NaiveDate) -> String {
    format!("Вечер, {} {}", day.day(), MONTHS[day.month0() as usize])
}

/// Two a day, so that evenings in a row ask different things.
fn prompts(day: NaiveDate) -> [&'static str; 2] {
    // Swift counts the days from the first one of the old calendar.
    let first = (i64::from(day.num_days_from_ce()) + 5) * 2;
    [0, 1].map(|next| PROMPTS[(first + next).rem_euclid(12) as usize])
}

fn parsed(day: &str) -> Result<NaiveDate, Fault> {
    NaiveDate::parse_from_str(day, "%Y-%m-%d").ok().filter(|day| is_usual(day.year())).ok_or(Fault::Invalid)
}

/// At the ends of its calendar chrono panics when it is asked for the day after.
fn is_usual(year: i32) -> bool {
    (1..=9999).contains(&year)
}

// MARK: - Opening

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Open {
    /// `2026-12-24`. None: the evening that it is now.
    day: Option<String>,
}

/// An evening without a note has no `file`: opening the window writes nothing.
pub(crate) fn open(store: &Store, asked: Open, now: DateTime<Local>) -> Result<Value, Fault> {
    let day = asked.day.as_deref().map_or_else(|| Ok(day_of(now)), parsed)?;
    let (from, until) = evening(day, &Local);
    let mut answer = json!({
        "day":day.to_string(), "since":from.timestamp_millis(), "until":until.timestamp_millis(), "file":null, "body":"",
        "document":Page { title: title(day), sections: Vec::new() }, "digest":null, "prompts":prompts(day), "closed_at":null, "answers":[],
    });
    let Some((name, meta)) = find(store, day)? else { return Ok(answer) };
    let texts = Texts::read(&store.recordings_dir().join(&name), &meta).map_err(Fault::Note)?;
    let body = texts.shown();
    let mut page = Page::parse(body);
    if page.title.is_empty() {
        page.title = title(day);
    }
    if let Some(journal) = object(&meta, "journal") {
        let asked = journal.get("prompts").and_then(Value::as_array).filter(|asked| !asked.is_empty() && asked.iter().all(Value::is_string));
        if let Some(asked) = asked {
            answer["prompts"] = json!(asked);
        }
        answer["digest"] = json!(made(&meta));
        answer["closed_at"] = json!(raw(journal, "closedAt").and_then(parse_whole).map(|closed| closed.timestamp_millis()));
    }
    answer["answers"] = answers(store, &page);
    answer["file"] = json!(name);
    answer["body"] = json!(body);
    answer["document"] = json!(page);
    Ok(answer)
}

/// The names of the notes and other files that are dated within an evening.
fn dated(store: &Store, day: NaiveDate) -> Result<Vec<String>, Fault> {
    let (from, until) = evening(day, &Local);
    let is_within = |date: DateTime<Local>| from <= date && date <= until;
    let mut names = names(store)?;
    names.retain(|name| name.starts_with("Wimm_") && date_from_file_name(Path::new(name)).is_some_and(is_within));
    names.sort();
    Ok(names)
}

fn find(store: &Store, day: NaiveDate) -> Result<Option<(String, Sidecar)>, Fault> {
    let key = day.to_string();
    let mut unreadable = None;
    for name in dated(store, day)?.into_iter().filter(|name| name.ends_with(".md")) {
        match meta_of(&store.recordings_dir().join(&name)) {
            Ok(meta) if object(&meta, "journal").and_then(|journal| raw(journal, "date")) == Some(&key) => return Ok(Some((name, meta))),
            Ok(_) => {}
            Err(refusal) => unreadable = Some(refusal),
        }
    }
    // It may be the one that is looked for: a second note would hide it.
    unreadable.map_or(Ok(None), |refusal| Err(Fault::Note(refusal)))
}

/// The digest as it was last made.
fn made(meta: &Sidecar) -> Option<&str> {
    object(object(meta, "journal")?, "digest").and_then(|digest| raw(digest, "text"))
}

/// The text in the card, which readers put first, and that of the file.
struct Texts {
    refined: Option<String>,
    typed: String,
}

impl Texts {
    fn read(file: &Path, meta: &Sidecar) -> Result<Texts, Refusal> {
        let bytes = fs::read(file).map_err(|error| if error.kind() == ErrorKind::NotFound { Refusal::Missing } else { Refusal::Unreadable })?;
        let typed = String::from_utf8(bytes).map_err(|_| Refusal::Unreadable)?;
        let refined = object(meta, "noteCard").and_then(|card| raw(card, "refined_text"));
        Ok(Texts { refined: refined.map(Into::into), typed: without_bom(&typed).into() })
    }

    fn shown(&self) -> &str {
        self.refined.as_ref().unwrap_or(&self.typed)
    }
}

/// The recordings under the questions and thoughts, in the order of the page.
fn answers(store: &Store, page: &Page) -> Value {
    let mut extensions = AUDIO_EXTENSIONS.to_vec();
    extensions.sort_unstable();
    let recording = |sidecar: &String| {
        let base = sidecar.strip_suffix(".meta.json").filter(|base| strip_derived_audio_suffix(base) == *base)?;
        extensions.iter().map(|extension| format!("{base}.{extension}")).find(|name| store.recordings_dir().join(name).exists())
    };
    let sections = page.sections.iter().filter(|section| !section.heading.is_empty() && !same(&section.heading, DIGEST));
    let found = sections.flat_map(|section| {
        let recordings = digest::linked(&section.body).iter().filter_map(&recording).collect::<Vec<_>>();
        recordings.into_iter().map(|file| json!({"file":file, "prompt":section.heading}))
    });
    found.collect()
}

// MARK: - The digest

#[derive(Default, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum How {
    /// A digest that nobody has edited follows the library.
    #[default]
    Follow,
    /// The lines that an edited one lacks.
    AddMissing,
    /// All of it anew, in place of what the user made of it.
    Rebuild,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Digest {
    day: String,
    /// The evening note, which is none of the day's.
    file: Option<String>,
    document: Page,
    /// The digest as it was last made. The same on the page: nobody has edited it.
    digest: Option<String>,
    /// More than the day's do no harm.
    notes: Vec<DayNote>,
    #[serde(default)]
    how: How,
}

/// `is_to_save`: the page changed, and it is one that is written down already or that the user changed.
pub(crate) fn digest(asked: Digest) -> Result<Value, Fault> {
    let Digest { day, file, document: mut page, digest: mut made, mut notes, how } = asked;
    let (from, until) = evening(parsed(&day)?, &Local);
    let own = file.as_deref().map(|file| file_base(Path::new(file)));
    let cited = digest::cited(&page);
    notes.retain(|note| {
        (from.timestamp_millis()..=until.timestamp_millis()).contains(&note.date)
            && !own.as_ref().is_some_and(|own| sidecar_base(Path::new(&note.sidecar)).is_some_and(|base| same(&base, own)))
            && !cited.contains(nfc(&note.sidecar).as_ref())
    });
    notes.sort_by_key(|note| note.date);

    let is_untouched = |page: &Page, made: &Option<String>| {
        page.body(DIGEST).is_none_or(|body| body.is_empty() || made.as_ref().is_some_and(|made| same(made, body)))
    };
    let missing = |page: &Page, made: &Option<String>| {
        if is_untouched(page, made) {
            return Vec::new();
        }
        let linked: Vec<String> = digest::linked(page.body(DIGEST).unwrap_or_default());
        let missing: Vec<DayNote> = notes.iter().filter(|note| !linked.iter().any(|name| same(name, &note.sidecar))).cloned().collect();
        digest::lines(&missing, &Local)
    };
    let mut is_to_save = false;
    if how == How::AddMissing {
        let lines = missing(&page, &made);
        if !lines.is_empty() {
            let body = format!("{}\n{}", page.body(DIGEST).unwrap_or_default(), lines.join("\n"));
            page.set(DIGEST, &body);
            is_to_save = true;
        }
    }
    if how == How::Rebuild || is_untouched(&page, &made) {
        let fresh = digest::lines(&notes, &Local).join("\n");
        if how == How::Rebuild || !page.body(DIGEST).is_some_and(|body| same(body, &fresh)) {
            page.set(DIGEST, &fresh);
            made = Some(fresh);
            is_to_save = how == How::Rebuild || file.is_some();
        }
    }
    let missing = missing(&page, &made);
    Ok(json!({"notes":notes, "document":page, "digest":made, "missing":missing, "is_to_save":is_to_save}))
}

// MARK: - Saving

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Save {
    day: String,
    /// None: the evening has no note yet.
    file: Option<String>,
    /// The note's text as the window last read or saved it.
    body: String,
    document: Page,
    digest: Option<String>,
}

/// Another device's text may have come while the window was open. The window wins, the other text stays in the history.
/// Without a `file` the window has never seen the evening's note, so one that has come meanwhile is joined with the page.
/// `is_new`: a note was made, in place of one that is gone too, so that nothing written in the window is lost.
/// `is_merged`: the note says more than the window. `opened` is then what `evening_open` answers for it.
pub(crate) fn save(store: &Store, asked: Save, now: DateTime<Local>) -> Result<Value, Fault> {
    let day = parsed(&asked.day)?;
    let Save { file, body: was, digest, .. } = asked;
    let body = asked.document.without_skipped().markdown();
    if let Some(name) = &file {
        plain_name(name)?;
    }
    let path = |name: &str| store.recordings_dir().join(name);
    let note_digest = |file: &str, text: &str| {
        let notes: BTreeSet<String> = digest::linked(text).into_iter().collect();
        change(store, file, json!({"kind":"journal", "digest":{"text":text, "notes":notes}}), now).is_ok()
    };
    if let Some(file) = file.as_ref().filter(|_| same(&body, &was)) {
        let is_noted = |text: &str| meta_of(&path(file)).is_ok_and(|meta| made(&meta) == Some(text));
        let is_digest_saved = digest.is_none_or(|text| is_noted(&text) || (path(file).is_file() && note_digest(file, &text)));
        return Ok(json!({"file":file, "body":body, "is_new":false, "is_written":false, "is_merged":false, "is_digest_saved":is_digest_saved}));
    }
    let (mut is_new, mut is_digest_there) = (false, false);
    let (file, (written, is_written)) = if let Some(file) = file.filter(|name| path(name).is_file()) {
        let done = write(store, &file, now, |_, _| (was, body.clone()))?;
        (file, done)
    } else if let Some((file, _)) = find(store, day)? {
        let done = write(store, &file, now, |meta, there| {
            let joined;
            (joined, is_digest_there) = joined_with(there, made(meta), &body, digest.as_deref());
            (there.into(), joined)
        })?;
        (file, done)
    } else {
        is_new = true;
        let (file, bare) = create(store, day, now)?;
        let done = write(store, &file, now, |_, _| (bare, body.clone()))?;
        (file, done)
    };
    // The page is written by now, and the window has to learn where.
    let is_digest_saved = is_digest_there || digest.is_none_or(|text| note_digest(&file, &text));
    let is_merged = !same(&written, &body);
    let mut answer = json!({
        "file":file, "body":written, "is_new":is_new, "is_written":is_new || is_written, "is_merged":is_merged, "is_digest_saved":is_digest_saved,
    });
    if is_merged {
        answer["opened"] = open(store, Open { day: Some(day.to_string()) }, now).unwrap_or_default();
    }
    Ok(answer)
}

/// The note's text with what the window's has more, and whether its digest stays, by which it is known as made or edited.
fn joined_with(there: &str, made_there: Option<&str>, here: &str, made: Option<&str>) -> (String, bool) {
    let page = Page::parse(there);
    let joined = Page::parse(here).joined(page.clone(), made, made_there);
    let is_digest_there = page.body(DIGEST).is_some_and(|day| !day.is_empty() && joined.body(DIGEST) == Some(day));
    // Its own way of writing stays where the window adds nothing.
    (if joined == page { there.into() } else { joined.markdown() }, is_digest_there)
}

/// The note with its title alone. Answers its name and its text.
fn create(store: &Store, day: NaiveDate, now: DateTime<Local>) -> Result<(String, String), Fault> {
    let not_saved = || Fault::Note(Refusal::NotSaved);
    store.ensure_dirs().map_err(|_| not_saved())?;
    let identity = RecordingIdentity::at(now);
    let file = identity.new_file_path(&store.recordings_dir(), "md");
    let name = file.file_name().and_then(|name| name.to_str()).ok_or_else(not_saved)?.to_string();
    let body = Page { title: title(day), sections: Vec::new() }.markdown();
    let fields = json!({
        RECORDING_ID_KEY: identity.uuid_string(), FILE_EXTENSION_KEY: "md", "title": title(day),
        "origin": {"source":"studio-evening-journal"},
        "journal": {"date":day.to_string(), "prompts":prompts(day), "source":PROMPTS_NAME},
    });
    let Value::Object(fields) = fields else { return Err(not_saved()) };
    write_atomically(&file, body.as_bytes(), None).map_err(|_| not_saved())?;
    if sidecar::upsert(&sidecar_path(&file), fields).is_err() {
        // Without its date it would never be found again, and there is nothing of the user's in it.
        let _ = fs::remove_file(&file);
        return Err(not_saved());
    }
    Ok((name, body))
}

/// `texts` gets the sidecar and the text that readers show, and gives the text that the window knew and the new one.
/// Every text that is replaced is in the history before anything is written. Answers the new text and whether it was written.
fn write(
    store: &Store, name: &str, now: DateTime<Local>, texts: impl FnOnce(&Sidecar, &str) -> (String, String),
) -> Result<(String, bool), Fault> {
    let file = store.recordings_dir().join(name);
    let path = sidecar_path(&file);
    let locked = sidecar::lock_existing(&file, &path).map_err(Fault::Note)?;
    let there = Texts::read(&file, &locked.fields).map_err(Fault::Note)?;
    let (was, body) = texts(&locked.fields, there.shown());
    if same(&was, &body) {
        return Ok((body, false));
    }
    let Texts { refined, typed } = there;
    let not_saved = |_| Fault::Note(Refusal::NotSaved);
    for text in [refined.as_ref(), Some(&typed)].into_iter().flatten().filter(|text| !same(text, &was) && !same(text, &body)) {
        history::keep(store, name, text, now).map_err(not_saved)?;
    }
    history::record(store, name, &was, &body, Origin::Manual, now).map_err(not_saved)?;
    let mode = fs::metadata(&file).ok().map(|now| now.permissions());
    write_atomically(&file, body.as_bytes(), mode).map_err(not_saved)?;
    let mut meta = locked.fields.clone();
    if let Some(card) = meta.get_mut("noteCard").and_then(Value::as_object_mut).filter(|_| refined.is_some()) {
        card.insert("refined_text".into(), json!(body));
        // As Swift writes a date into a card.
        card.insert("refined_edited_at".into(), json!(now.timestamp_micros() as f64 / 1e6 - 978_307_200.0));
        locked.store(meta).map_err(Fault::Note)?;
    }
    Ok((body, true))
}

fn change(store: &Store, file: &str, change: Value, now: DateTime<Local>) -> Result<Value, Fault> {
    let asked = serde_json::from_value(json!({"file":file, "change":change})).map_err(|_| Fault::Invalid)?;
    note_change::change(store, asked, now).map_err(Fault::Note)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Answer {
    day: String,
    /// The recording, a note of its own.
    file: String,
    /// As it was heard while recording.
    text: String,
    prompt: String,
    document: Page,
}

/// The answer goes under its question, also when its own note could not be told what it answers: then `is_signed` is false.
pub(crate) fn answer(store: &Store, asked: Answer, now: DateTime<Local>) -> Result<Value, Fault> {
    let day = parsed(&asked.day)?;
    plain_name(&asked.file)?;
    let origin = json!({"source":"studio-evening-answer", "journalDate":day.to_string(), "journalPrompt":asked.prompt});
    // The words first.
    let heard = change(store, &asked.file, json!({"kind":"answer", "text":asked.text}), now);
    let signed = change(store, &asked.file, json!({"kind":"fields", "merge":{"origin":origin}}), now);
    let sidecar = sidecar_path(&store.recordings_dir().join(&asked.file));
    let line = digest::answer(&asked.text, &sidecar.file_name().unwrap_or_default().to_string_lossy());
    let mut page = asked.document;
    let body = match page.body(&asked.prompt).unwrap_or_default() {
        "" => line,
        before => format!("{before}\n\n{line}"),
    };
    page.set(&asked.prompt, &body);
    let answers = answers(store, &page);
    Ok(json!({"document":page, "answers":answers, "is_signed":heard.is_ok() && signed.is_ok()}))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Close {
    file: String,
}

pub(crate) fn close(store: &Store, asked: Close, now: DateTime<Local>) -> Result<Value, Fault> {
    change(store, &asked.file, json!({"kind":"journal", "is_closed":true}), now)?;
    Ok(json!({"closed_at":now.timestamp() * 1000}))
}

// MARK: - Photos

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Photos {
    /// A moment of the evening, in milliseconds.
    at: i64,
}

/// The photos that were put on an evening already, by the photo library's id and by content.
pub(crate) fn photos(store: &Store, asked: Photos) -> Result<Value, Fault> {
    let at = DateTime::from_timestamp_millis(asked.at).filter(|at| is_usual(at.year())).ok_or(Fault::Invalid)?;
    let day = day_of(at.with_timezone(&Local));
    let (from, until) = evening(day, &Local);
    let (mut assets, mut hashes) = (BTreeSet::new(), BTreeSet::new());
    for name in dated(store, day)?.iter().filter(|name| is_image(Path::new(name))) {
        let meta = meta_of(&store.recordings_dir().join(name)).unwrap_or_default();
        let origin = object(&meta, "origin").filter(|origin| raw(origin, "source") == Some("studio-evening-photo"));
        let of = |key| origin.and_then(|origin| raw(origin, key)).map(String::from);
        assets.extend(of("assetId"));
        hashes.extend(of("sha256"));
    }
    Ok(json!({"day":day.to_string(), "since":from.timestamp_millis(), "until":until.timestamp_millis(), "assets":assets, "hashes":hashes}))
}

#[cfg(test)]
mod tests;
