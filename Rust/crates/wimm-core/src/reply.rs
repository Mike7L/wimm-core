//! A secretary's reply as it is written: a JSON object with edits and lists of sources. A model wrote it, so a
//! field may be missing, null or unknown, and there may be a fence around it.

use std::collections::{HashMap, HashSet};

use serde::de::{DeserializeOwned, Error, IgnoredAny};
use serde::{Deserialize, Deserializer};
use serde_json::Value;

use crate::letters::{swift_trim, without_bom};
use crate::registry::whole;

#[derive(Default, Deserialize)]
#[serde(default)]
pub(crate) struct Reply {
    #[serde(deserialize_with = "or_empty")]
    pub(crate) summary: String,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) edits: Vec<Operation>,
    /// Read, and nothing of them is new.
    #[serde(rename = "done_no_additions", deserialize_with = "or_empty")]
    pub(crate) done: Vec<Reviewed>,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) unfinished: Vec<Unfinished>,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) not_a_note: Vec<Reviewed>,
    #[serde(deserialize_with = "questions")]
    pub(crate) questions: Vec<String>,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) read_sections: Vec<String>,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) status_updates: Vec<StatusUpdate>,
    #[serde(deserialize_with = "or_empty")]
    pub(crate) closed_items: Vec<ClosedItem>,
}

#[derive(Deserialize)]
pub(crate) struct Operation {
    pub(crate) operation: String,
    pub(crate) block: Option<String>,
    pub(crate) section: Option<String>,
    #[serde(rename = "match")]
    pub(crate) phrase: Option<String>,
    pub(crate) text: String,
    #[serde(default, deserialize_with = "or_empty")]
    pub(crate) sources: Vec<String>,
}

impl Operation {
    pub(crate) fn is_under_heading(&self) -> bool {
        self.operation == "insert_under_heading"
    }
}

#[derive(Deserialize)]
pub(crate) struct Reviewed {
    pub(crate) source: String,
    pub(crate) reason: Option<String>,
}

#[derive(Deserialize)]
pub(crate) struct Unfinished {
    pub(crate) source: String,
    pub(crate) obstacle: Option<String>,
    pub(crate) section: Option<String>,
}

/// The new text of a topic's status line.
#[derive(Deserialize)]
pub(crate) struct StatusUpdate {
    pub(crate) block: String,
    pub(crate) text: String,
}

/// An open matter that a source shows done. A value of another kind spoils only its own entry.
#[derive(Deserialize)]
pub(crate) struct ClosedItem {
    #[serde(default, deserialize_with = "item")]
    pub(crate) item: String,
    #[serde(default, deserialize_with = "text")]
    pub(crate) source: Option<String>,
}

fn or_empty<'de, D: Deserializer<'de>, T: Default + Deserialize<'de>>(field: D) -> Result<T, D::Error> {
    Ok(Option::deserialize(field)?.unwrap_or_default())
}

/// A bare number is read like `D12`.
fn item<'de, D: Deserializer<'de>>(field: D) -> Result<String, D::Error> {
    Ok(match Value::deserialize(field)? {
        Value::String(item) => item,
        number @ Value::Number(_) => whole(&number).map(|number| format!("D{number}")).unwrap_or_default(),
        _ => String::new(),
    })
}

fn text<'de, D: Deserializer<'de>>(field: D) -> Result<Option<String>, D::Error> {
    Ok(Value::deserialize(field)?.as_str().map(str::to_string))
}

/// Plain strings, which some models wrap in an object.
fn questions<'de, D: Deserializer<'de>>(field: D) -> Result<Vec<String>, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Question {
        Plain(String),
        Wrapped { q: Option<String>, question: Option<String>, text: Option<String> },
    }
    let questions: Vec<Question> = or_empty(field)?;
    let text = |question| match question {
        Question::Plain(text) => Some(text),
        Question::Wrapped { q, question, text } => q.or(question).or(text),
    };
    questions.into_iter().map(|question| text(question).ok_or_else(|| D::Error::custom("a question without text"))).collect()
}

impl Reply {
    pub(crate) fn decode(text: &str) -> Result<Reply, String> {
        let text = without_bom(swift_trim(text));
        let fenced = text.strip_prefix("```").and_then(|text| text.split_once('\n')?.1.rsplit_once("```"));
        let json = fenced.map_or(text, |(json, _)| json);
        // Its work would be lost in silence.
        let keys: HashMap<String, IgnoredAny> = parsed(json)?;
        if let Some(key) = ["tasks", "source_decisions", "needs_context", "nothing_to_add"].iter().find(|key| keys.contains_key(**key)) {
            return Err(format!("This run uses response format 2 (edits, done_no_additions, unfinished); {key} is not accepted."));
        }
        parsed(json)
    }

    /// Adds what a second reply says about the sources that this one left undecided, and nothing else of it.
    pub(crate) fn complete(&mut self, second: Reply, undecided: &HashSet<String>) {
        let is_undecided = |source: &String| undecided.contains(source);
        if !second.summary.is_empty() {
            let space = if self.summary.is_empty() { "" } else { " " };
            self.summary = format!("{}{space}{}", self.summary, second.summary);
        }
        self.edits.extend(second.edits.into_iter().filter(|edit| !edit.sources.is_empty() && edit.sources.iter().all(is_undecided)));
        self.done.extend(second.done.into_iter().filter(|entry| is_undecided(&entry.source)));
        self.unfinished.extend(second.unfinished.into_iter().filter(|entry| is_undecided(&entry.source)));
        self.closed_items.extend(second.closed_items.into_iter().filter(|item| item.source.as_ref().is_some_and(is_undecided)));
        let is_new = |question: &String| !self.questions.contains(question);
        let new: Vec<String> = second.questions.into_iter().filter(is_new).collect();
        self.questions.extend(new);
    }
}

/// An error says where it is and quotes nothing: the reply holds what the notes say.
fn parsed<T: DeserializeOwned>(json: &str) -> Result<T, String> {
    serde_json::from_str(json).or_else(|error| {
        let fault = if error.is_data() { "not in the agreed form" } else { "not valid JSON" };
        let place = format!("The reply is {fault} (line {}, column {}).", error.line(), error.column());
        serde_json::from_str(&without_last_commas(json)).map_err(|_| place)
    })
}

/// Models write a comma after the last element, and Swift's decoder let it stand.
fn without_last_commas(json: &str) -> String {
    let (mut kept, mut is_text, mut is_escaped) = (String::with_capacity(json.len()), false, false);
    for c in json.chars() {
        if !is_text && matches!(c, ']' | '}') {
            if let Some(end) = kept.trim_end().strip_suffix(',').map(str::len) {
                kept.truncate(end);
            }
        }
        is_text ^= c == '"' && !is_escaped;
        is_escaped = is_text && c == '\\' && !is_escaped;
        kept.push(c);
    }
    kept
}
