//! What a secretary's reply would do: which edits stand, what becomes of every note, and the document
//! after it. Nothing is written here.
//!
//! An edit that breaks a rule takes with it every edit that shares a source with it, so that a new sentence
//! and its correction elsewhere stand or fall together. Their notes stay queued, and the rest applies. A
//! note that the reply names nowhere stays unread: a citation alone does not show that it was. Swift's
//! answers, recorded before this replaced `SecretaryPacket.resolveEdits`, are in `tests/swift_reply.json`.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::document::{citations, context_ids, is_definition, open_numbers, sorted};
use crate::earlier_passes::{heading_path, section_digest};
use crate::letters::{is_mark, nfc, swift_trim};
use crate::open_items::{number, placeholders, settle};
use crate::packet::{first, is_longer};
use crate::prepare::text;
use crate::receipts::digest;
use crate::reply::{Operation, Reply, Reviewed, Unfinished};
use crate::section_round::out_of_reach;
use crate::sent_packet::{Given, Packet, Version};
use crate::splice::{find, gap, rendered, splice, Edit, Kind};
use crate::status_lines::{self, is_edition, Accepted};

/// Of an inserted text.
const TEXT: usize = 4_000;
/// That one edit may take out. More is a rewrite, and those are not made in a pass.
const DELETED: usize = 300;
/// A reply without edits that settles more notes than this must say of each why.
const SETTLED: usize = 5;
const NOT_SUPPLIED: &str = "was not supplied";
const NO_REASON: &str = "причина не указана";

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub(crate) packet: Given,
    pub(crate) reply: String,
    /// What the model answered about the notes it had left undecided.
    pub(crate) completion: Option<Completion>,
    /// Its answer with the status lines.
    pub(crate) status: Option<String>,
    /// Do not trust long lists without reasons.
    pub(crate) lazy_check: bool,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Completion {
    pub(crate) reply: String,
    /// The sources it was asked about.
    pub(crate) undecided: HashSet<String>,
    /// The outcomes of the first reply, by source. Without them this completion was checked before.
    pub(crate) before: Option<HashMap<String, String>>,
}

#[derive(Debug, Serialize)]
pub struct Check {
    pub report: Report,
    pub plan: Plan,
    /// Blocks that the edits touch and the model did not have.
    pub anchors: Vec<String>,
    /// The reply asks for sections and is no answer yet.
    pub asks_to_read: bool,
    /// Sections that a refused edit needs.
    pub sections_needed: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub undecided: Option<Vec<String>>,
    /// Asks the model about those.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub completion_prompt: Option<String>,
    /// Asks for the status lines of the changed topics.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_prompt: Option<String>,
    /// Of the document after the edits.
    pub document_sha256: String,
    #[serde(skip)]
    pub(crate) texts: Texts,
}

/// The document after the edits.
#[derive(Debug, Default)]
pub(crate) struct Texts {
    /// With the closed markers still in it and no numbers for new ones.
    pub(crate) edited: String,
    pub(crate) document: String,
}

/// It stays in the run's folder, and later passes read it (`earlier_passes`).
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    format: u8,
    pub accepted: bool,
    /// Why nothing of the reply applies.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rejection: Option<String>,
    edits: Vec<AcceptedEdit>,
    #[serde(skip_serializing_if = "Option::is_none")]
    rejected_edits: Option<Vec<RejectedEdit>>,
    sources: Vec<SourceOutcome>,
    #[serde(skip_serializing_if = "Option::is_none")]
    previews: Option<Vec<PreviewOutcome>>,
    ignored_sources: BTreeSet<String>,
    pub(crate) lazy_reply: bool,
    pub(crate) summary: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    status_updates: Vec<status_lines::Outcome>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) status_needed: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    items_opened: Vec<i64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) items_closed: Vec<i64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(crate) items_vanished: Vec<i64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    items_rejected: Vec<RejectedItem>,
}

impl Report {
    pub(crate) fn is_accepted(&self) -> bool {
        self.accepted
    }

    /// The sources that the accepted edits name.
    pub(crate) fn used(&self) -> impl Iterator<Item = &str> {
        self.edits.iter().flat_map(|edit| edit.sources.iter().map(String::as_str))
    }

    /// Each source with what became of it.
    #[cfg(target_os = "macos")]
    pub(crate) fn outcomes(&self) -> impl Iterator<Item = (String, String)> + '_ {
        self.sources.iter().map(|source| (source.id.clone(), source.outcome.name().to_string()))
    }

    /// Why edits were dropped.
    #[cfg(target_os = "macos")]
    pub(crate) fn refused(&self) -> impl Iterator<Item = &str> {
        self.rejected_edits.iter().flatten().map(|edit| edit.reason.as_str())
    }

    /// Status lines that were answered but not taken, and why.
    #[cfg(target_os = "macos")]
    pub(crate) fn kept_lines(&self) -> impl Iterator<Item = (&str, &str)> {
        self.status_updates.iter().filter_map(status_lines::Outcome::kept)
    }
}

#[derive(Debug, Serialize)]
struct AcceptedEdit {
    /// Its place in the reply.
    index: usize,
    operation: String,
    target: String,
    sources: BTreeSet<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    deleted: Option<String>,
}

#[derive(Debug, Serialize)]
struct RejectedEdit {
    index: usize,
    operation: String,
    target: String,
    sources: Vec<String>,
    reason: String,
}

#[derive(Debug, Serialize)]
struct SourceOutcome {
    id: String,
    file: String,
    sha256: String,
    text: String,
    analysis: String,
    outcome: Outcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
    /// The section an unfinished note waits for: it comes back when this or the queue changes.
    #[serde(skip_serializing_if = "Option::is_none")]
    section: Option<String>,
    #[serde(rename = "sectionSHA256", skip_serializing_if = "Option::is_none")]
    section_sha256: Option<String>,
    #[serde(rename = "queueSHA256", skip_serializing_if = "Option::is_none")]
    queue_sha256: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Outcome {
    /// Named by an edit.
    Used,
    /// Nothing of it is new.
    Reviewed,
    Unfinished,
    Unmentioned,
    Rejected,
}

impl Outcome {
    fn name(self) -> &'static str {
        match self {
            Outcome::Used => "used",
            Outcome::Reviewed => "reviewed",
            Outcome::Unfinished => "unfinished",
            Outcome::Unmentioned => "unmentioned",
            Outcome::Rejected => "rejected",
        }
    }
}

#[derive(Debug, Serialize)]
struct PreviewOutcome {
    id: String,
    /// Its name alone.
    file: String,
    outcome: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

#[derive(Debug, Serialize)]
struct RejectedItem {
    item: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    source: Option<String>,
    reason: String,
}

/// What to apply.
#[derive(Debug, Default, Serialize)]
pub struct Plan {
    pub(crate) summary: String,
    pub(crate) decisions: Vec<Decision>,
    pub(crate) edits: Vec<PlannedEdit>,
    pub(crate) questions: Vec<String>,
    pub(crate) closings: Vec<Closing>,
}

#[derive(Debug, Serialize)]
pub struct Decision {
    pub(crate) source: String,
    pub(crate) status: &'static str,
    pub(crate) reason: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct PlannedEdit {
    block: String,
    operation: &'static str,
    #[serde(rename = "match", skip_serializing_if = "Option::is_none")]
    phrase: Option<String>,
    text: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct Closing {
    pub(crate) number: i64,
    pub(crate) source: String,
}

pub fn check(asked: Request) -> Result<Check, String> {
    decide(asked).map(|(_, check)| check)
}

pub(crate) fn decide(asked: Request) -> Result<(Packet, Check), String> {
    let packet = Packet::open(asked.packet)?;
    let mut reply = Reply::decode(&asked.reply)?;
    if let Some(completion) = &asked.completion {
        let second = Reply::decode(&completion.reply)?;
        if !second.read_sections.is_empty() {
            return Err("the completion asked to read sections".into());
        }
        reply.complete(second, &completion.undecided);
    }
    if let Some(status) = &asked.status {
        reply.status_updates = Reply::decode(status)?.status_updates;
    }
    let check = checked(&packet, &reply, asked.lazy_check);
    if let Some(before) = asked.completion.and_then(|completion| completion.before) {
        if let Some(rejection) = &check.report.rejection {
            return Err(format!("the merged reply was refused: {rejection}"));
        }
        let was = |source: &SourceOutcome| before.get(&source.id).map_or("unmentioned", String::as_str);
        let is_moved = |source: &&SourceOutcome| was(source) != "unmentioned" && was(source) != source.outcome.name();
        if let Some(moved) = check.report.sources.iter().find(is_moved) {
            return Err(format!("the completion would change {}, which the first reply had decided", moved.id));
        }
    }
    Ok((packet, check))
}

fn checked(packet: &Packet, reply: &Reply, lazy_check: bool) -> Check {
    let mut report = Report { format: 2, ..Report::default() };
    let done = resolve(packet, reply, lazy_check, &mut report);
    let Resolved { plan, anchors, accepted, texts } = done.unwrap_or_else(|reason| {
        let summary = format!("Ответ отклонён целиком: {reason}");
        report = Report {
            format: 2,
            sources: packet.sources.iter().map(|version| outcome(version, Outcome::Rejected, None)).collect(),
            previews: previews(packet, &BTreeMap::new()),
            ignored_sources: std::mem::take(&mut report.ignored_sources),
            lazy_reply: report.lazy_reply,
            rejection: Some(reason),
            summary: summary.clone(),
            ..Report::default()
        };
        Resolved { plan: Plan { summary, ..Plan::default() }, anchors: Vec::new(), accepted: Vec::new(), texts: Texts { edited: packet.text.clone(), document: packet.text.clone() } }
    });

    let is_unreached = |edit: &RejectedEdit| edit.reason.contains(NOT_SUPPLIED);
    let unreached = report.rejected_edits.iter().flatten().filter(|edit| is_unreached(edit)).map(|edit| edit.index);
    let unreached: HashSet<usize> = unreached.collect();
    let sections_needed = out_of_reach(packet, reply, |index| !report.accepted || unreached.contains(&index));

    let undecided = report.sources.iter().filter(|source| source.outcome == Outcome::Unmentioned).map(|source| source.id.clone());
    let undecided = Some(undecided.collect::<Vec<_>>()).filter(|ids| report.accepted && !report.lazy_reply && !ids.is_empty());
    let needed: Vec<usize> = report.status_needed.iter().filter_map(|id| packet.document.place(id)).collect();
    let asks_status = report.accepted && reply.status_updates.is_empty() && !needed.is_empty();
    let given: Vec<Accepted> = accepted.iter().map(|(target, index)| Accepted { target: *target, text: &reply.edits[*index].text }).collect();
    Check {
        plan,
        anchors,
        asks_to_read: !reply.read_sections.is_empty(),
        sections_needed,
        completion_prompt: undecided.as_deref().map(completion_prompt),
        undecided,
        status_prompt: asks_status.then(|| status_lines::prompt(packet, &needed, &given)),
        document_sha256: digest(texts.document.as_bytes()),
        texts,
        report,
    }
}

fn completion_prompt(undecided: &[String]) -> String {
    let told = "Host reply to your previous message. Your answer gave no decision for undecided_sources. The packet above is \
                unchanged and your earlier answer stands: do not repeat any of it. Return one JSON object in the same format covering \
                only these sources: for each one an edit on supplied blocks, done_no_additions or unfinished. No read_sections.";
    sorted(&json!({"undecided_sources":undecided, "continuation":told}))
}

struct Resolved {
    plan: Plan,
    anchors: Vec<String>,
    /// The place each accepted edit names, and its number in the reply.
    accepted: Vec<(usize, usize)>,
    texts: Texts,
}

/// An edit that breaks no rule by itself.
struct Checked<'a> {
    index: usize,
    target: usize,
    edit: Edit,
    deleted: Option<&'a str>,
    named: BTreeSet<String>,
}

struct Failed {
    index: usize,
    reason: String,
    /// The packet's sources that it names or cites.
    involved: BTreeSet<String>,
}

/// Refuses the reply as a whole, or fills in the report.
fn resolve(packet: &Packet, reply: &Reply, lazy_check: bool, report: &mut Report) -> Result<Resolved, String> {
    if !reply.read_sections.is_empty() {
        return Err("A second read request; sections can be read once per pass.".into());
    }
    let is_question = |text: &String| !text.is_empty() && !is_longer(text, 2_000);
    if reply.questions.len() > 20 || !reply.questions.iter().all(is_question) || is_longer(&reply.summary, 2_000) || reply.edits.len() > 60 {
        return Err("Invalid edits/questions/summary size.".into());
    }

    // A note written anew while the model worked: a transcript came, or its voices were told apart.
    let changed: BTreeSet<String> = packet.sources.iter().filter(|version| !version.is_current()).map(|version| version.id.clone()).collect();
    let rules = Rules::of(packet, reply, &changed);
    let (mut standing, mut failed) = (Vec::new(), Vec::new());
    for (index, operation) in reply.edits.iter().enumerate() {
        match rules.check(index, operation) {
            Ok(checked) => standing.push(checked),
            Err(reason) => {
                let target = target(operation).map(|target| format!(" [{target}]")).unwrap_or_default();
                let involved = operation.sources.iter().cloned().chain(citations(&operation.text)).filter(|id| packet.has(id)).collect();
                failed.push(Failed { index, reason: format!("Edit {index}:{target} {reason}"), involved });
            }
        }
    }

    let mut rejected: BTreeSet<String> = failed.iter().flat_map(|edit| &edit.involved).chain(&changed).cloned().collect();
    let mut reasons: BTreeMap<usize, String> = failed.iter().map(|edit| (edit.index, edit.reason.clone())).collect();
    loop {
        let before = standing.len();
        standing.retain(|edit: &Checked| {
            let shared: Vec<&str> = edit.named.intersection(&rejected).map(String::as_str).collect();
            if shared.is_empty() {
                return true;
            }
            reasons.insert(edit.index, format!("Edit {}: shares {} with a rejected edit", edit.index, shared.join(", ")));
            rejected.extend(edit.named.iter().cloned());
            false
        });
        if standing.len() == before {
            break;
        }
    }
    // Nothing is left of what it meant to do, so its lists are not trusted either.
    if let Some(first) = failed.iter().find(|edit| edit.involved.is_disjoint(&changed)).filter(|_| standing.is_empty()) {
        return Err(first.reason.clone());
    }
    let refused = reasons.iter().map(|(index, reason)| {
        let edit = &reply.edits[*index];
        let mut sources = edit.sources.clone();
        sources.sort();
        RejectedEdit {
            index: *index,
            operation: edit.operation.clone(),
            target: target(edit).unwrap_or_default().to_string(),
            sources,
            reason: first(reason, 500).to_string(),
        }
    });
    let refused: Vec<RejectedEdit> = refused.collect();
    let named: BTreeSet<String> = standing.iter().flat_map(|edit| edit.named.iter().cloned()).collect();

    report.edits = standing.iter().map(|edit| AcceptedEdit {
        index: edit.index,
        operation: reply.edits[edit.index].operation.clone(),
        target: target(&reply.edits[edit.index]).unwrap_or_default().to_string(),
        sources: edit.named.clone(),
        deleted: edit.deleted.map(str::to_string),
    }).collect();
    let accepted: Vec<(usize, usize)> = standing.iter().map(|edit| (edit.target, edit.index)).collect();
    let lines = {
        let given: Vec<Accepted> = standing.iter().map(|edit| Accepted { target: edit.target, text: &edit.edit.text }).collect();
        let rewritten = standing.iter().filter(|edit| edit.deleted.is_some()).map(|edit| edit.edit.block).collect();
        status_lines::resolve(packet, &reply.status_updates, &given, &named, &rewritten)
    };
    let mut edits = joined(standing.into_iter().map(|edit| edit.edit));
    let refreshed = lines.edits.len();
    edits.extend(lines.edits);
    report.status_updates = lines.outcomes;
    report.status_needed = lines.needed.iter().map(|at| packet.document.all[*at].id.clone()).collect();
    let spliced = splice(&packet.document, &edits)?;
    let anchors = packet.ids(edits.iter().map(|edit| edit.block).filter(|at| !packet.supplied.contains(at)));

    let is_open = |id: &str| packet.has(id) && !rejected.contains(id);
    let mut unfinished: BTreeMap<&str, &Unfinished> = BTreeMap::new();
    for entry in reply.unfinished.iter().filter(|entry| is_open(&entry.source)) {
        unfinished.entry(&entry.source).or_insert(entry);
    }
    // What a reply left unfinished or used in an edit is not also done with.
    let mut done: BTreeMap<&str, &Reviewed> = BTreeMap::new();
    for entry in reply.done.iter().filter(|entry| is_open(&entry.source) && !named.contains(&entry.source)) {
        if !unfinished.contains_key(entry.source.as_str()) {
            done.entry(&entry.source).or_insert(entry);
        }
    }
    let settled: BTreeSet<&String> = reply.done.iter().map(|entry| &entry.source).chain(reply.unfinished.iter().map(|entry| &entry.source)).collect();
    if let Some(preview) = settled.iter().find(|id| packet.has_preview(id)) {
        return Err(format!("{preview} is a partial preview; it allows only not_a_note, not done_no_additions or unfinished."));
    }
    let mut not_notes: BTreeMap<&str, &Reviewed> = BTreeMap::new();
    let (previewed, unknown): (Vec<_>, Vec<_>) = reply.not_a_note.iter().partition(|entry| packet.has_preview(&entry.source));
    for entry in previewed {
        not_notes.entry(&entry.source).or_insert(entry);
    }
    // One that changed was not seen as it is now.
    not_notes.retain(|id, _| packet.previews.iter().any(|version| version.id == *id && version.is_current()));
    let foreign = settled.into_iter().filter(|id| !packet.has(id));
    report.ignored_sources = foreign.chain(unknown.iter().map(|entry| &entry.source)).cloned().collect();

    let told = done.values().chain(not_notes.values()).map(|entry| entry.reason.as_deref());
    let told: Vec<&str> = told.chain(unfinished.values().map(|entry| entry.obstacle.as_deref())).map(Option::unwrap_or_default).collect();
    report.lazy_reply = lazy_check && edits.is_empty() && is_shortcut(&told);
    if report.lazy_reply {
        done.clear();
        unfinished.clear();
        not_notes.clear();
    }

    let mut decisions = Vec::new();
    for version in &packet.sources {
        let id = version.id.as_str();
        let decided = if rejected.contains(id) {
            let own = refused.iter().find(|edit| edit.sources.iter().any(|source| source == id)).map(|edit| edit.reason.as_str());
            let reason = own.or_else(|| failed.iter().find(|edit| edit.involved.contains(id)).map(|edit| edit.reason.as_str()));
            outcome(version, Outcome::Rejected, Some(reason.map_or_else(|| was_changed(id), str::to_string)))
        } else if let Some(entry) = unfinished.get(id) {
            let heading = entry.section.as_ref().and_then(|section| heading_path(&packet.document, packet.heading(section)?));
            SourceOutcome {
                section_sha256: heading.as_ref().and_then(|path| section_digest(&packet.document, path)),
                section: heading,
                queue_sha256: Some(packet.queue_sha256.clone()),
                ..outcome(version, Outcome::Unfinished, entry.obstacle.clone())
            }
        } else if named.contains(id) {
            decisions.push(Decision { source: id.into(), status: "applied", reason: "Внесён правкой; секретарь заявил полную обработку.".into() });
            outcome(version, Outcome::Used, None)
        } else if let Some(entry) = done.get(id) {
            let reason = reason(entry);
            // Only what the document already cites was applied. The rest gave it nothing.
            let status = if packet.text.contains(&format!("[{id}]")) { "applied" } else { "noise" };
            decisions.push(Decision { source: id.into(), status, reason: format!("Нечего добавить: {}", or_none(reason)) });
            outcome(version, Outcome::Reviewed, Some(reason.to_string()))
        } else {
            outcome(version, Outcome::Unmentioned, None)
        };
        report.sources.push(decided);
    }
    for (id, entry) in &not_notes {
        let reason = format!("partial view: не заметка (показаны только размер, начало и конец) — {}", or_none(reason(entry)));
        decisions.push(Decision { source: id.to_string(), status: "noise", reason });
    }
    report.previews = previews(packet, &not_notes);

    let (closings, items_rejected) = closings(packet, reply, &report.sources);
    let numbers: Vec<i64> = closings.iter().map(|closing| closing.number).collect();
    let edited = rendered(&packet.document, &spliced);
    let items = settle(&edited, &packet.text, &packet.queue, &numbers);
    check_registry(packet, &spliced, &decisions, &named)?;

    let count = |outcome| report.sources.iter().filter(|source| source.outcome == outcome).count();
    let mut summary = format!("Правок: {}", edits.len() - refreshed);
    if refreshed > 0 {
        summary += &format!(", строк состояния обновлено {refreshed}");
    }
    summary += &format!(
        "; источников внесено {}, нечего добавить {}, не доделано {}, не упомянуто {}",
        count(Outcome::Used), count(Outcome::Reviewed), count(Outcome::Unfinished), count(Outcome::Unmentioned)
    );
    if !refused.is_empty() {
        summary += &format!("; отклонено правок {}, их источников {} осталось в очереди", refused.len(), count(Outcome::Rejected));
    }
    if !items.opened.is_empty() || !items.closed.is_empty() {
        summary += &format!("; дел открыто {}, закрыто {}", items.opened.len(), items.closed.len());
    }
    summary += &format!(". {}", first(&reply.summary, 1_500));

    report.accepted = true;
    report.rejected_edits = Some(refused);
    report.items_opened = items.opened;
    report.items_closed = items.closed;
    report.items_vanished = items.vanished;
    report.items_rejected = items_rejected;
    report.summary = summary.clone();
    let edits = edits.into_iter().map(|edit| planned(packet, edit)).collect();
    let plan = Plan { summary, decisions, edits, questions: reply.questions.clone(), closings };
    Ok(Resolved { plan, anchors, accepted, texts: Texts { edited, document: items.document } })
}

// MARK: - One edit

/// What an edit is checked against.
struct Rules<'a> {
    packet: &'a Packet,
    known: HashSet<&'a str>,
    changed: &'a BTreeSet<String>,
    /// The source that closes each open matter.
    closing: HashMap<i64, &'a str>,
    unfinished: HashSet<&'a str>,
}

impl<'a> Rules<'a> {
    fn of(packet: &'a Packet, reply: &'a Reply, changed: &'a BTreeSet<String>) -> Rules<'a> {
        let mut closing = HashMap::new();
        for entry in &reply.closed_items {
            if let (Some(number), Some(source)) = (number(&entry.item), &entry.source) {
                closing.entry(number).or_insert(source.as_str());
            }
        }
        let unfinished = reply.unfinished.iter().map(|entry| entry.source.as_str()).collect();
        Rules { packet, known: packet.known(), changed, closing, unfinished }
    }

    fn check<'r>(&self, index: usize, operation: &'r Operation) -> Result<Checked<'r>, String> {
        let packet = self.packet;
        let named: BTreeSet<String> = operation.sources.iter().cloned().collect();
        let cited = citations(&operation.text);
        if let Some(id) = self.changed.iter().find(|id| named.contains(*id) || cited.contains(*id)) {
            return Err(was_changed(id));
        }
        if let Some(id) = named.iter().find(|id| packet.has_preview(id)) {
            return Err(format!("{id} is a partial preview; it allows only not_a_note"));
        }
        let block = operation.block.as_ref().and_then(|id| packet.document.place(id)).filter(|at| packet.supplied.contains(at));
        // It says what the last edit changed and claims nothing that needs a source.
        let edition = named.is_empty() && block.is_some_and(|at| is_edition(&packet.document.all[at].text));
        if named.is_empty() && !edition || !named.iter().all(|id| packet.has(id)) {
            return Err("must name its packet sources".into());
        }
        let (target, edit) = self.literal(operation, block, edition)?;
        self.check_markers(operation, &edit)?;

        let deleted = operation.phrase.as_deref();
        let was = deleted.map(citations).unwrap_or_default();
        let added: BTreeSet<&String> = cited.difference(&was).collect();
        if edition && !added.is_empty() {
            return Err("the edition line takes no new citations".into());
        }
        if let Some(id) = added.iter().find(|id| packet.has_preview(id)) {
            return Err(format!("cites {id}, a partial preview that allows only not_a_note"));
        }
        if let Some(id) = added.iter().find(|id| !self.known.contains(id.as_str())) {
            return Err(format!("unknown source citation {id}"));
        }
        if let Some(id) = added.iter().find(|id| packet.has(id) && !named.contains(**id)) {
            return Err(format!("cites {id} without naming it"));
        }
        if let Some(id) = named.difference(&cited).next() {
            return Err(format!("names {id} without citing it"));
        }
        Ok(Checked { index, target, edit, deleted, named })
    }

    /// The place that the operation names and what it does to a block. `block` is the one it names, if the model has it.
    fn literal(&self, operation: &Operation, block: Option<usize>, edition: bool) -> Result<(usize, Edit), String> {
        if operation.text.contains('\0') {
            return Err("Operation contains NUL.".into());
        }
        if is_definition(&operation.text) {
            return Err("Citation definitions cannot be written by the secretary.".into());
        }
        let supplied = |id: &str| block.ok_or_else(|| format!("Block {id} {NOT_SUPPLIED}."));
        let kind = operation.operation.as_str();
        match (kind, &operation.block, &operation.section, &operation.phrase) {
            ("insert_under_heading", None, Some(section), None) => {
                let heading = self.packet.heading(section).ok_or_else(|| format!("{section} is not a section heading."))?;
                if !self.packet.is_whole(heading) {
                    return Err(format!("Section {section} {NOT_SUPPLIED} in full; ask to read it first."));
                }
                let paragraph = swift_trim(&operation.text);
                if paragraph.is_empty() || is_longer(paragraph, TEXT) {
                    return Err("Inserted paragraph is empty or too long.".into());
                }
                let last = self.packet.document.own_text(heading).end - 1;
                Ok((heading, Edit { block: last, kind: Kind::After, text: paragraph.to_string() }))
            }
            ("insert_under_heading", ..) => Err("insert_under_heading takes section and text.".into()),
            ("insert_after" | "insert_before", Some(id), None, None) => {
                let at = supplied(id)?;
                if swift_trim(&operation.text).is_empty() || is_longer(&operation.text, TEXT) {
                    return Err("Inserted text is empty or too long.".into());
                }
                let kind = if kind == "insert_after" { Kind::After } else { Kind::Before };
                Ok((at, Edit { block: at, kind, text: operation.text.clone() }))
            }
            ("insert_after" | "insert_before", ..) => Err(format!("{kind} takes block and text.")),
            ("replace_text", Some(id), None, Some(phrase)) => {
                let at = supplied(id)?;
                if is_longer(phrase, DELETED) {
                    return Err(format!("replace_text deletes more than {DELETED} characters; rewriting belongs to a tidy pass."));
                }
                let kept = context_ids(&operation.text);
                let lost: BTreeSet<String> = context_ids(phrase).into_iter().filter(|id| !edition && !kept.contains(id)).collect();
                if !lost.is_empty() {
                    return Err(format!("replace_text drops references {}.", Vec::from_iter(lost).join(", ")));
                }
                find(phrase, &self.packet.document, at)?;
                Ok((at, Edit { block: at, kind: Kind::Phrase(phrase.clone()), text: operation.text.clone() }))
            }
            ("replace_text", ..) => Err("replace_text takes block, match and text.".into()),
            ("replace_block", ..) => Err("replace_block is reserved for a tidy pass; use insertions or a short replace_text.".into()),
            _ => Err(format!("Unknown document operation: {kind}.")),
        }
    }

    /// Numbers of open matters are given and taken out by Wimm. An edit may open one, and may drop a marker only
    /// when the reply closes that matter by a source this edit names: the two stand or fall together.
    fn check_markers(&self, operation: &Operation, edit: &Edit) -> Result<(), String> {
        if placeholders(&operation.text) > 1 {
            return Err("more than one **[D]** placeholder in one edit.".into());
        }
        let mut before = Vec::new();
        let mut after = open_numbers(&operation.text);
        if let Kind::Phrase(phrase) = &edit.kind {
            let old = &self.packet.document.all[edit.block].text;
            before = open_numbers(old);
            // The phrase stands there once.
            after = open_numbers(&old.replacen(phrase, &operation.text, 1));
        }
        if let Some(number) = after.iter().filter(|number| !before.contains(number)).min() {
            return Err(format!("writes item D{number}: item numbers are assigned by Wimm, use the **[D]** placeholder."));
        }
        let is_closed = |number: &i64| {
            let source = self.closing.get(number);
            source.is_some_and(|source| operation.sources.iter().any(|named| named == source) && !self.unfinished.contains(source))
        };
        match before.iter().filter(|number| !after.contains(number) && !is_closed(number)).min() {
            Some(number) => {
                Err(format!("replace_text drops item D{number}: keep its marker, or close it in closed_items with a source this edit names."))
            }
            None => Ok(()),
        }
    }
}

/// The block or the section, as the reply names it.
fn target(operation: &Operation) -> Option<&str> {
    operation.block.as_deref().or(operation.section.as_deref())
}

/// Two paragraphs for one place become one, in the reply's order.
fn joined(edits: impl Iterator<Item = Edit>) -> Vec<Edit> {
    let mut all: Vec<Edit> = Vec::new();
    for edit in edits {
        let is_insertion = matches!(edit.kind, Kind::Before | Kind::After);
        match all.iter_mut().find(|other| is_insertion && other.block == edit.block && other.kind == edit.kind) {
            Some(other) => other.text = format!("{}{}{}", other.text, gap(&other.text, &edit.text), edit.text),
            None => all.push(edit),
        }
    }
    all
}

fn planned(packet: &Packet, edit: Edit) -> PlannedEdit {
    let (operation, phrase) = match edit.kind {
        Kind::Before => ("insert_before", None),
        Kind::After => ("insert_after", None),
        Kind::Phrase(phrase) => ("replace_text", Some(phrase)),
        Kind::Whole => ("replace_block", None),
    };
    PlannedEdit { block: packet.document.all[edit.block].id.clone(), operation, phrase, text: edit.text }
}

// MARK: - The notes and the open matters

fn outcome(version: &Version, outcome: Outcome, reason: Option<String>) -> SourceOutcome {
    SourceOutcome {
        id: version.id.clone(),
        file: version.file.clone(),
        sha256: version.sha256.clone(),
        text: version.text.clone(),
        analysis: version.analysis.clone(),
        outcome,
        reason: reason.map(|reason| first(&reason, 300).to_string()),
        section: None,
        section_sha256: None,
        queue_sha256: None,
    }
}

fn was_changed(id: &str) -> String {
    format!("{id} changed while the model was working; it stays queued")
}

fn reason(entry: &Reviewed) -> &str {
    first(swift_trim(entry.reason.as_deref().unwrap_or_default()), 300)
}

fn or_none(reason: &str) -> &str {
    if reason.is_empty() { NO_REASON } else { reason }
}

fn previews(packet: &Packet, not_notes: &BTreeMap<&str, &Reviewed>) -> Option<Vec<PreviewOutcome>> {
    let versions: BTreeMap<&str, &Version> = packet.previews.iter().map(|version| (version.id.as_str(), version)).collect();
    let outcomes = versions.into_iter().map(|(id, version)| {
        let entry = not_notes.get(id);
        PreviewOutcome {
            id: id.into(),
            file: Path::new(&version.file).file_name().unwrap_or_default().to_string_lossy().into_owned(),
            outcome: if entry.is_some() { "not_a_note" } else { "left_blocked" },
            reason: entry.and_then(|entry| entry.reason.clone()),
        }
    });
    Some(outcomes.collect::<Vec<_>>()).filter(|outcomes| !outcomes.is_empty())
}

/// Whether fewer than half of the reasons are of their own: two words or more, said only once.
fn is_shortcut(reasons: &[&str]) -> bool {
    let mut said: HashMap<String, usize> = HashMap::new();
    for reason in reasons {
        let lowered = nfc(reason).to_lowercase();
        let words: Vec<&str> = lowered.split(|c: char| !c.is_alphanumeric() && !is_mark(c)).filter(|word| !word.is_empty()).collect();
        if words.len() >= 2 {
            *said.entry(words.join(" ")).or_default() += 1;
        }
    }
    reasons.len() > SETTLED && said.values().filter(|times| **times == 1).count() * 2 < reasons.len()
}

/// A matter is closed only by a marker that the model saw and a note that this reply settled.
fn closings(packet: &Packet, reply: &Reply, sources: &[SourceOutcome]) -> (Vec<Closing>, Vec<RejectedItem>) {
    let shown: HashSet<i64> = packet.supplied.iter().flat_map(|at| open_numbers(&packet.document.all[*at].text)).collect();
    let (mut closings, mut refused): (Vec<Closing>, _) = (Vec::new(), Vec::new());
    for entry in reply.closed_items.iter().take(200) {
        let number = number(&entry.item);
        if closings.iter().any(|closing| Some(closing.number) == number) {
            continue;
        }
        let source = entry.source.as_ref().and_then(|id| sources.iter().find(|source| source.id == *id));
        let reason = match (number, source) {
            (None, _) => "not an item number like D12".to_string(),
            (Some(number), _) if !shown.contains(&number) => format!("D{number} is not a marker in a supplied block"),
            (_, None) => "its source must be a source of this packet".to_string(),
            (Some(number), Some(source)) if !matches!(source.outcome, Outcome::Used | Outcome::Reviewed) => {
                let outcome = source.outcome.name();
                format!("{} is {outcome}, not used or reviewed; D{number} stays open until the source is settled", source.id)
            }
            (Some(number), Some(source)) => {
                closings.push(Closing { number, source: source.id.clone() });
                continue;
            }
        };
        let cut = |text: &str| first(text, 40).to_string();
        refused.push(RejectedItem { item: cut(&entry.item), source: entry.source.as_deref().map(cut), reason });
    }
    (closings, refused)
}

/// What the write itself will ask for: no block with a citation definition is touched, and every source
/// decided or cited in a touched block has its row.
fn check_registry(
    packet: &Packet, spliced: &BTreeMap<usize, String>, decisions: &[Decision], named: &BTreeSet<String>,
) -> Result<(), String> {
    if spliced.iter().any(|(at, text)| packet.document.definitions[*at] || is_definition(text)) {
        return Err("Citation definitions cannot be edited by packet output.".into());
    }
    let mut known: HashSet<&str> = packet.rows.iter().filter_map(|row| text(row, "source_id")).collect();
    let is_added = |id: &&str| named.contains(*id) || decisions.iter().any(|decision| decision.source == *id);
    let added = packet.new_sources.iter().filter_map(|row| text(row, "source_id")).filter(is_added);
    for (index, id) in added.enumerate() {
        if !known.insert(id) {
            return Err(format!("registry: sources[{}]: duplicate source_id {id}", packet.rows.len() + index));
        }
    }
    if spliced.values().flat_map(|text| citations(text)).any(|id| !known.contains(id.as_str())) {
        return Err("Packet edit invented an unknown S citation.".into());
    }
    let missing = decisions.iter().filter(|decision| !known.contains(decision.source.as_str()));
    let missing: Vec<String> = missing.map(|decision| format!("{}: not in registry.", decision.source)).collect();
    if missing.is_empty() { Ok(()) } else { Err(missing.join("\n")) }
}
