//! How the record's version of a note and the one here become one: the texts, the sidecar's keys, the names of the
//! files. Nothing here reads or writes a note, except `hand_edit`, which looks at one.
//!
//! The record wins key by key, and what only this device wrote stays. Of two texts written by hand the later is
//! shown; the other is handed back as `lost`, for the note's history.

use std::collections::HashSet;
use std::path::Path;

use chrono::{DateTime, Utc};
use serde_json::{json, Value};

use super::{is_newer, Listed, Manifest, Role, Time};
use crate::evidence::{raw, text, Object};
use crate::identity::{iso8601, RECORDING_ID_KEY};
use crate::letters::{nfc, swift_trim};
use crate::library::NoteKind;
use crate::runs::{self, NotAList, PREVIOUS};
use crate::store::{file_base, sidecar_path};

/// Seconds from 1970 to 2001, where the apps' card times begin.
const REFERENCE: i64 = 978_307_200;
const TRANSCRIPTION: &str = "transcription";
const CARD: &str = "noteCard";
const REFINED: &str = "refined_text";
const EDITED: &str = "refined_edited_at";

// MARK: - The card

/// Seconds since 2001, or a date as text. Anything else is no date.
pub(crate) fn card_date(value: Option<&Value>) -> Option<Time> {
    match value? {
        Value::String(text) if !text.contains([' ', 't', 'z']) => {
            // Swift reads a zone without its colon too: `+0200`.
            let date = DateTime::parse_from_rfc3339(text).or_else(|_| DateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S%.f%z"));
            date.ok().map(|date| date.with_timezone(&Utc))
        }
        // Swift reads `true` as 1.
        Value::Bool(flag) => DateTime::from_timestamp(REFERENCE + i64::from(*flag), 0),
        value => {
            let seconds = value.as_f64().filter(|seconds| seconds.abs() < 1e11)?;
            let whole = seconds.floor();
            let nanos = ((seconds - whole) * 1e9) as u32;
            DateTime::from_timestamp(REFERENCE + whole as i64, nanos.min(999_999_999))
        }
    }
}

fn card_seconds(time: Time) -> Value {
    json!((time.timestamp() - REFERENCE) as f64 + f64::from(time.timestamp_subsec_nanos()) / 1e9)
}

/// Any date is later than none.
fn is_later(one: Option<Time>, than: Option<Time>) -> bool {
    match (one, than) {
        (Some(one), Some(than)) => is_newer(one, than),
        (one, _) => one.is_some(),
    }
}

pub(crate) struct MergedCard {
    pub(crate) card: Object,
    /// The text of this device is the one shown.
    pub(crate) keeps_text: bool,
}

/// The record's card wins, except a later analysis made in an edit of this device. The text written by hand and its
/// time go as a pair: the later one wins on every device, a tie goes to the record. A typed note's title and summary
/// were written for its text, so they follow it.
pub(crate) fn card(mine: &Object, theirs: &Object, is_edited: bool, is_typed: bool) -> MergedCard {
    let date = |card: &Object, key: &str| card_date(card.get(key));
    let has_newer_analysis = is_edited && is_later(date(mine, "processed_at"), date(theirs, "processed_at"));
    let (my_edit, their_edit) = (date(mine, EDITED), date(theirs, EDITED));
    let keeps_text = if my_edit == their_edit { has_newer_analysis } else { is_later(my_edit, their_edit) };
    let mut card = if has_newer_analysis { mine.clone() } else { theirs.clone() };
    let mut keys = vec![REFINED, EDITED];
    if is_typed && raw(mine, REFINED).map(nfc) != raw(theirs, REFINED).map(nfc) {
        keys.extend(["title", "summary"]);
    }
    let winner = if keeps_text { mine } else { theirs };
    for key in keys {
        match winner.get(key) {
            Some(value) => card.insert(key.into(), value.clone()),
            None => card.remove(key),
        };
    }
    MergedCard { card, keeps_text }
}

/// When the note's text was last written by hand; `None` if never, or if its file is gone.
pub(crate) fn hand_edit(file: &Path) -> Option<Time> {
    let modified = std::fs::metadata(file).ok()?.modified().ok().map(Time::from);
    let meta = crate::sidecar::read(&sidecar_path(file));
    let card = meta.as_ref().and_then(|meta| meta.get(CARD)).and_then(Value::as_object);
    let edited = card.and_then(|card| card_date(card.get(EDITED)));
    edited.max(modified.filter(|_| NoteKind::of(file) == NoteKind::Text))
}

// MARK: - The transcript

fn not_a_list(_: NotAList) -> String {
    format!("{PREVIOUS} is not a list of earlier texts")
}

/// The words of an earlier run. Pictures and documents name them `text`.
fn words(run: &Value) -> Option<String> {
    let run = run.as_object();
    text(run, "transcript").or(text(run, "text")).map(|words| nfc(words).into_owned())
}

/// The iPhone keeps a plain text: what it heard, or the user's own edit. Words that the record here already holds are
/// an echo and change nothing. The earlier runs count too: a phone that still holds an edit which was taken in here
/// and since transcribed anew must not bring it back.
pub(crate) fn phone_text(record: &Object, text: &str, now: Time) -> Result<Object, String> {
    let new = swift_trim(text);
    if new.is_empty() || holds(record, new) {
        return Ok(record.clone());
    }
    let mut merged = record.clone();
    runs::archive(&mut merged, new, &iso8601(now)).map_err(not_a_list)?;
    merged.insert("transcript".into(), json!(new));
    // No model's run any more: the old names would mislabel it.
    merged.remove("provider");
    merged.remove("model");
    Ok(merged)
}

fn holds(record: &Object, new: &str) -> bool {
    let current = ["transcript", "localTranscript"].into_iter().filter_map(|key| text(Some(record), key));
    let new = nfc(new);
    current.into_iter().any(|known| nfc(known) == new)
        || runs::earlier(record, PREVIOUS).unwrap_or_default().iter().any(|run| words(run).is_some_and(|known| known == new))
}

/// Both devices hold a full record. The other one wins, but a different transcript of this device joins its earlier
/// runs, and one without words (no speech, not yet run) never replaces words.
pub(crate) fn transcripts(mine: &Object, theirs: &Object, now: Time) -> Result<Object, String> {
    let Some(new) = text(Some(theirs), "transcript") else {
        return Ok(if text(Some(mine), "transcript").is_some() { mine } else { theirs }.clone());
    };
    // What was heard while recording never replaces a run on the file.
    if runs::is_realtime_copy(theirs) && raw(mine, "provider").is_some() {
        let mut merged = mine.clone();
        merged.insert("localTranscript".into(), json!(new));
        return Ok(merged);
    }
    let mut archive = mine.clone();
    runs::archive(&mut archive, new, &iso8601(now)).map_err(not_a_list)?;
    let mut earlier = runs::earlier(theirs, PREVIOUS).map_err(not_a_list)?;
    let mut seen: HashSet<String> = earlier.iter().filter_map(words).chain([nfc(new).into_owned()]).collect();
    for run in runs::earlier(&archive, PREVIOUS).map_err(not_a_list)? {
        let is_new = words(&run).map_or_else(|| !earlier.contains(&run), |words| seen.insert(words));
        if is_new {
            earlier.push(run);
        }
    }
    let mut merged = theirs.clone();
    if !earlier.is_empty() {
        runs::trim(&mut earlier);
        merged.insert(PREVIOUS.into(), Value::Array(earlier));
    }
    Ok(merged)
}

/// A record takes the place of the plain text that an old build kept here: the text becomes one of its earlier runs.
fn over_plain_text(mine: &str, theirs: &Object, now: Time) -> Result<Object, String> {
    let mut merged = theirs.clone();
    let mine = swift_trim(mine);
    if !mine.is_empty() && !holds(theirs, mine) {
        let mut earlier = runs::earlier(theirs, PREVIOUS).map_err(not_a_list)?;
        earlier.push(json!({"transcript":mine, "replacedAt":iso8601(now)}));
        runs::trim(&mut earlier);
        merged.insert(PREVIOUS.into(), Value::Array(earlier));
    }
    Ok(merged)
}

/// What the note has under `transcription` afterwards. Only words or a record can replace what is here.
fn transcription(mine: Option<&Value>, theirs: Option<&Value>, now: Time) -> Result<Option<Value>, String> {
    let merged = match (mine, theirs) {
        (Some(Value::Object(mine)), Some(Value::String(theirs))) => phone_text(mine, theirs, now)?.into(),
        (Some(Value::Object(mine)), Some(Value::Object(theirs))) => transcripts(mine, theirs, now)?.into(),
        (Some(Value::String(mine)), Some(Value::Object(theirs))) => over_plain_text(mine, theirs, now)?.into(),
        (Some(mine @ Value::String(_)), Some(Value::String(theirs))) if swift_trim(theirs).is_empty() => mine.clone(),
        (_, Some(theirs @ (Value::Object(_) | Value::String(_)))) => theirs.clone(),
        (Some(mine), _) => mine.clone(),
        (None, theirs) => return Ok(theirs.cloned()),
    };
    Ok(Some(merged))
}

// MARK: - The whole sidecar

/// The file of a typed note, here and in the record.
pub(crate) struct Typed<'a> {
    pub(crate) mine: &'a [u8],
    pub(crate) my_time: Time,
    pub(crate) theirs: &'a [u8],
    pub(crate) their_time: Time,
}

pub(crate) struct Merged {
    pub(crate) sidecar: Object,
    /// Texts that are shown nowhere any more. They are kept before anything is replaced.
    pub(crate) lost: Vec<String>,
    /// The typed note's file stays as it is here.
    pub(crate) keeps_file: bool,
    /// A text of this device won, so the note must go up again.
    pub(crate) kept_local: bool,
}

/// `typed` is given when a typed note's file is here already and another came.
pub(crate) fn note(
    mine: &Object, theirs: &Object, typed: Option<Typed>, is_typed: bool, is_edited: bool, now: Time,
) -> Result<Merged, String> {
    let mut sidecar = mine.clone();
    sidecar.extend(theirs.clone());
    let (mut lost, mut shown): (Vec<String>, Vec<String>) = (Vec::new(), Vec::new());
    let (mut keeps_file, mut kept_local) = (false, false);

    if let Some(merged) = transcription(mine.get(TRANSCRIPTION), theirs.get(TRANSCRIPTION), now)? {
        sidecar.insert(TRANSCRIPTION.into(), merged);
    }

    let card_of = |meta: &Object| meta.get(CARD).and_then(Value::as_object).cloned();
    let (mut my_card, mut their_card) = (card_of(mine), card_of(theirs));
    if let Some(typed) = typed.filter(|typed| typed.mine != typed.theirs) {
        let [my_text, their_text] = [typed.mine, typed.theirs].map(|bytes| String::from_utf8_lossy(bytes).into_owned());
        keeps_file = is_newer(typed.my_time, typed.their_time);
        if keeps_file {
            kept_local = true;
            if let Some(copy) = mine.get(TRANSCRIPTION) {
                sidecar.insert(TRANSCRIPTION.into(), copy.clone());
            }
            // An evening note's text is in its file only: an older card must not hide it.
            let theirs = their_card.as_ref().filter(|card| raw(card, REFINED).is_some());
            if let (true, Some(theirs)) = (refined(my_card.as_ref()).is_empty(), theirs) {
                my_card = Some(with_text(my_card, theirs, &my_text, typed.my_time));
            }
        } else if let Some(mine) = my_card.as_ref().filter(|mine| !refined(Some(mine)).is_empty()) {
            // The other way round: the record's text is in its file only.
            if refined(their_card.as_ref()).is_empty() {
                their_card = Some(with_text(their_card, mine, &their_text, typed.their_time));
            }
        }
        let (winner, loser) = if keeps_file { (my_text, their_text) } else { (their_text, my_text) };
        shown.push(winner);
        lost.push(loser);
    }
    // One plain text over another has no list of earlier runs to go to.
    let plain_text = |meta: &Object| raw(meta, TRANSCRIPTION).map(String::from);
    if let (Some(mine), Some(theirs), Some(kept)) = (plain_text(mine), plain_text(theirs), plain_text(&sidecar)) {
        shown.push(kept);
        lost.extend([mine, theirs]);
    }

    if let Some(mine) = my_card {
        let merged = match &their_card {
            Some(theirs) => {
                let merged = card(&mine, theirs, is_edited, is_typed);
                let (my_text, their_text) = (refined(Some(&mine)), refined(Some(theirs)));
                if nfc(my_text) != nfc(their_text) {
                    kept_local |= merged.keeps_text;
                    let (winner, loser, card) =
                        if merged.keeps_text { (my_text, their_text, theirs) } else { (their_text, my_text, &mine) };
                    shown.push(winner.into());
                    // A model's text can be made again, one written by hand cannot, even if its time cannot be read.
                    if card.get(EDITED).is_some_and(|edited| !edited.is_null()) {
                        lost.push(loser.into());
                    }
                }
                merged.card
            }
            None => mine,
        };
        sidecar.insert(CARD.into(), Value::Object(merged));
    }

    let plain = |text: &String| nfc(swift_trim(text)).into_owned();
    let shown: HashSet<String> = shown.iter().map(plain).chain([String::new()]).collect();
    lost.retain(|text| !shown.contains(&plain(text)));
    Ok(Merged { sidecar, lost, keeps_file, kept_local })
}

fn refined(card: Option<&Object>) -> &str {
    card.and_then(|card| raw(card, REFINED)).unwrap_or("")
}

/// `card` with a text that was only in the note's file. A card needs a title too: without one, it is made from `other`.
fn with_text(card: Option<Object>, other: &Object, text: &str, edited: Time) -> Object {
    let mut card = card.unwrap_or_else(|| {
        let mut card = other.clone();
        card.insert("summary".into(), json!(text));
        card
    });
    card.insert(REFINED.into(), json!(text));
    card.insert(EDITED.into(), card_seconds(edited));
    card
}

// MARK: - Names

/// The name that the record's files share. Empty when it has none.
pub(crate) fn remote_base(manifest: &Manifest) -> String {
    if !manifest.filename_prefix.is_empty() {
        return manifest.filename_prefix.clone();
    }
    let primary = manifest.files.iter().find(|file| file.role == Role::Primary);
    primary.map(|file| file_base(Path::new(&file.file_name))).unwrap_or_default()
}

/// Of one file inside the folder, and of no other place.
pub(crate) fn is_plain_name(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && !name.contains(['/', '\0'])
}

/// What a file of the record is called here; `None` when its name could lead out of the folder.
pub(crate) fn local_name(file: &Listed, remote_base: &str, local_base: &str) -> Option<String> {
    let name = file.file_name.as_str();
    if !is_plain_name(name) {
        return None;
    }
    // The base comes from the ledger and the name from the disk: an accent can be spelled in two ways.
    let composed = nfc(name);
    let rest = name.strip_prefix(remote_base).or_else(|| composed.strip_prefix(nfc(remote_base).as_ref()));
    let rest = rest.filter(|rest| rest.is_empty() || rest.starts_with(['.', '_']));
    let local = match (rest, file.role) {
        (Some(rest), _) => format!("{local_base}{rest}"),
        (None, Role::Primary) => match Path::new(name).extension() {
            Some(extension) => format!("{local_base}.{}", extension.to_string_lossy()),
            None => local_base.into(),
        },
        (None, Role::Metadata) => format!("{local_base}.meta.json"),
        (None, Role::Attachment) => format!("{local_base}_Attach_{name}"),
        (None, Role::Screenshot) => format!("{local_base}_screen_{name}"),
        (None, Role::Mini | Role::Other) => format!("{local_base}_{name}"),
    };
    is_plain_name(&local).then_some(local)
}

/// `recording_2026-07-23T08:47:17Z…`, as an old iPhone named its files, with `-` for the colons. Any other name stays.
pub(crate) fn portable_name(name: &str) -> String {
    const SHAPE: &[u8] = b"recording_0000-00-00T00:00:00Z";
    let bytes = name.as_bytes();
    let is_old = bytes.len() >= SHAPE.len()
        && bytes.iter().zip(SHAPE).all(|(byte, shape)| if *shape == b'0' { byte.is_ascii_digit() } else { byte == shape })
        && matches!(bytes.get(SHAPE.len()), None | Some(b'.' | b'_'));
    if !is_old {
        return name.into();
    }
    let (stamp, rest) = name.split_at(SHAPE.len());
    format!("{}{rest}", stamp.replace(':', "-"))
}

/// The record's sidecar with the names that its files have here, and with the note's id. `names` are pairs of the name
/// in the record and the one here.
pub(crate) fn remap(sidecar: Object, names: &[(String, String)], id: &str) -> Object {
    // The longest first: one name can be a part of another.
    let mut names: Vec<&(String, String)> = names.iter().collect();
    names.sort_by_key(|(remote, _)| std::cmp::Reverse(remote.chars().count()));
    let mut sidecar: Object = sidecar.into_iter().map(|(key, value)| renamed(key, value, &names)).collect();
    sidecar.insert("syncId".into(), json!(id));
    if is_uuid(id) {
        sidecar.insert(RECORDING_ID_KEY.into(), json!(id));
    }
    sidecar
}

fn renamed(key: String, value: Value, names: &[&(String, String)]) -> (String, Value) {
    let is_path = matches!(key.as_str(), "recordingURL" | "note_file" | "url" | "audioPath");
    let value = match value {
        Value::String(path) if is_path => {
            json!(names.iter().fold(path, |path, (remote, local)| path.replace(remote.as_str(), local)))
        }
        value => renamed_within(value, names),
    };
    (key, value)
}

fn renamed_within(value: Value, names: &[&(String, String)]) -> Value {
    match value {
        Value::Object(fields) => fields.into_iter().map(|(key, value)| renamed(key, value, names)).collect::<Object>().into(),
        Value::Array(items) => items.into_iter().map(|item| renamed_within(item, names)).collect(),
        value => value,
    }
}

/// As Foundation reads one: with its four hyphens.
pub(crate) fn is_uuid(id: &str) -> bool {
    id.len() == 36 && uuid::Uuid::parse_str(id).is_ok()
}

#[cfg(test)]
pub(super) mod parity;
#[cfg(test)]
mod tests;
