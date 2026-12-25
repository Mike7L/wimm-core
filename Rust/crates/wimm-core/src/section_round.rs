//! One more read before the final answer: the sections that a reply needs and the model did not have.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::document::sorted;
use crate::packet;
use crate::prepare::QUESTION_BYTES;
use crate::reply::Reply;
use crate::sent_packet::{blocks, Given, Packet};
use crate::sidecar::same_value;

/// In one round.
const SECTIONS: usize = 3;
/// Of the document's text, in one round.
const SECTION_BYTES: usize = 24_000;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub(crate) packet: Given,
    pub(crate) want: Want,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Want {
    /// What this reply asks for or could not reach.
    Reply(String),
    Sections(Vec<String>),
}

#[derive(Debug, Serialize)]
pub struct Read {
    /// The whole packet, now with these sections.
    pub input: String,
    /// Only what is new, for a session that has the packet.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub continuation: Option<String>,
    /// What the model is told of it. It stands in the packet too.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// The sections the round was made for.
    pub sections: Vec<String>,
    /// The reply asked for sections itself.
    pub is_asked: bool,
    /// Whole or in part.
    pub supplied: Vec<String>,
    pub partial: Vec<String>,
    pub not_supplied: Vec<String>,
    /// The new blocks.
    pub blocks: Value,
    /// Bytes that the packet grew by.
    pub growth: usize,
}

/// `None` when the reply needs nothing more, or when what it could not reach does not fit.
pub fn read(asked: Request) -> Result<Option<Read>, String> {
    let packet = Packet::open(asked.packet)?;
    let reply = match asked.want {
        Want::Sections(sections) => return expanded(&packet, sections, None).map(Some),
        Want::Reply(reply) => Reply::decode(&reply)?,
    };
    let is_asked = !reply.read_sections.is_empty();
    let sections = needed(&packet, &reply);
    if sections.is_empty() {
        return reply.read_sections.first().map_or(Ok(None), |id| Err(unknown(id)));
    }
    let note = format!(
        "Sections your answer needed were not supplied ({}). They are included now. Return your complete answer again; no further reads.",
        sections.join(", ")
    );
    match expanded(&packet, sections, Some(note)) {
        Ok(read) => Ok(Some(Read { is_asked, ..read })),
        Err(_) if !is_asked => Ok(None),
        Err(reason) => Err(reason),
    }
}

/// A section that the reply asks for is read even when the model has it: it waits for an answer.
fn needed(packet: &Packet, reply: &Reply) -> Vec<String> {
    let asked = reply.read_sections.iter().filter(|id| packet.heading(id).is_some()).cloned();
    let unfinished = reply.unfinished.iter().filter_map(|entry| entry.section.clone());
    let unreached = out_of_reach(packet, reply, |_| true).into_iter().chain(unfinished);
    let unreached = unreached.filter(|id| packet.heading(id).is_some_and(|heading| !packet.is_whole(heading)));
    distinct(asked.chain(unreached))
}

/// Sections with a place that these edits name and the model did not have. An edit beside a block needs
/// that block alone; one under a heading needs all of the section's own text.
pub(crate) fn out_of_reach(packet: &Packet, reply: &Reply, is_wanted: impl Fn(usize) -> bool) -> Vec<String> {
    let sections = reply.edits.iter().enumerate().filter(|(index, _)| is_wanted(*index)).filter_map(|(_, edit)| {
        let target = if edit.is_under_heading() { &edit.section } else { &edit.block };
        let at = packet.document.place(target.as_ref()?)?;
        if !edit.is_under_heading() && packet.supplied.contains(&at) {
            return None;
        }
        let heading = (0..=at).rev().find(|at| packet.document.parsed[*at].is_some())?;
        (!packet.is_whole(heading)).then(|| packet.document.all[heading].id.clone())
    });
    distinct(sections)
}

/// The first of them, each once.
fn distinct(ids: impl Iterator<Item = String>) -> Vec<String> {
    let mut seen = HashSet::new();
    ids.filter(|id| seen.insert(id.clone())).take(SECTIONS).collect()
}

fn unknown(id: &str) -> String {
    format!("{id} is not a section heading in the outline.")
}

/// A section that does not fit comes in part: its heading and its last blocks, where new entries go. The
/// blocks before them stay unknown to the model, so nothing can be placed beside those.
fn expanded(packet: &Packet, sections: Vec<String>, note: Option<String>) -> Result<Read, String> {
    if sections.is_empty() || sections.len() > SECTIONS {
        return Err(format!("Ask for one to {SECTIONS} sections."));
    }
    let size = |at: &usize| packet.document.all[*at].text.len();
    let mut has = packet.supplied.clone();
    let (mut added, mut room) = (Vec::new(), SECTION_BYTES);
    let (mut supplied, mut partial, mut parts, mut skipped) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for id in &sections {
        let heading = packet.heading(id).ok_or_else(|| unknown(id))?;
        let needed: Vec<usize> = packet.document.own_text(heading).filter(|at| !has.contains(at)).collect();
        let bytes: usize = needed.iter().map(size).sum();
        let part = if bytes <= room {
            needed
        } else {
            let (head, body): (Vec<usize>, Vec<usize>) = needed.iter().partition(|at| **at == heading);
            let mut left = room.checked_sub(head.iter().map(size).sum());
            let fits = |at: &&usize| {
                left = left.and_then(|left| left.checked_sub(size(at)));
                left.is_some()
            };
            let last = body.iter().rev().take_while(fits).count();
            if last == 0 {
                skipped.push(id.clone());
                continue;
            }
            partial.push(id.clone());
            parts.push(json!({"section":id, "supplied_blocks":last, "omitted_blocks":body.len() - last}));
            [head, body[body.len() - last..].to_vec()].concat()
        };
        room -= part.iter().map(size).sum::<usize>();
        has.extend(&part);
        added.extend(part);
        supplied.push(id.clone());
    }
    if added.is_empty() && !skipped.is_empty() {
        return Err(format!("Requested sections exceed {SECTION_BYTES} bytes even in part."));
    }

    let mut notes = Vec::from_iter(note);
    if !partial.is_empty() {
        notes.push(format!(
            "Too long to supply whole: {}. Only the heading and the last blocks are included; earlier blocks were omitted and may \
             already hold related facts. Place new text with insert_after on a supplied block; insert_under_heading is refused for \
             these sections.",
            partial.join(", ")
        ));
    }
    if !skipped.is_empty() {
        notes.push(format!("Not supplied (over the read budget): {}.", skipped.join(", ")));
    }
    let note = (!notes.is_empty()).then(|| notes.join(" "));

    let new = packet::blocks(&packet.document, &added);
    let mut input = packet.input.clone();
    // What an earlier round said of itself.
    for key in ["host_note", "read_sections_partial", "read_sections_not_supplied"] {
        input.remove(key);
    }
    let all = blocks(&input).iter().chain(new.as_array().into_iter().flatten()).cloned().collect();
    input.insert("document_blocks".into(), all);
    if input.contains_key("review_queue") {
        let has: Vec<usize> = has.into_iter().collect();
        let texts: Vec<&str> = packet.input.get("sources").and_then(Value::as_array).into_iter().flatten().filter_map(|source| source["full_text"].as_str()).collect();
        // A question comes with its paragraph.
        input.insert("review_queue".into(), json!(packet::questions(&packet.queue, &packet.document, &has, &texts, QUESTION_BYTES)));
    }
    input.insert("read_sections_supplied".into(), json!(supplied));
    if !parts.is_empty() {
        input.insert("read_sections_partial".into(), json!(parts));
    }
    if !skipped.is_empty() {
        input.insert("read_sections_not_supplied".into(), json!(skipped));
    }
    if let Some(note) = &note {
        input.insert("host_note".into(), json!(note));
    }
    let continuation = continuation(&packet.input, &input, &new);
    let before = sorted(&Value::Object(packet.input.clone())).len();
    let input = sorted(&Value::Object(input));
    let growth = input.len().saturating_sub(before);
    Ok(Read { input, continuation, note, sections, is_asked: false, supplied, partial, not_supplied: skipped, blocks: new, growth })
}

/// The packet itself stays as it was sent, so a provider can take it from its cache.
fn continuation(before: &Map<String, Value>, now: &Map<String, Value>, new: &Value) -> Option<String> {
    let is_new = |key: &str, value: &Value| !before.get(key).is_some_and(|before| same_value(before, value));
    let changed = now.iter().filter(|(key, value)| *key != "document_blocks" && is_new(key, value));
    let mut added: Map<String, Value> = changed.map(|(key, value)| (key.clone(), value.clone())).collect();
    if added.is_empty() && new.as_array().is_none_or(Vec::is_empty) {
        return None;
    }
    added.insert("document_blocks".into(), new.clone());
    let told = "Host reply to your previous message. These document_blocks are added to the ones in the packet above; everything not \
                listed here is unchanged. Answer again with the complete JSON result for the whole packet, repeating any earlier edit \
                that still applies.";
    added.insert("continuation".into(), json!(told));
    Some(sorted(&Value::Object(added)))
}
