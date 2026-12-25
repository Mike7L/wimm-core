//! Claude Code: a row is a message with its circumstances, or a title.

use serde_json::Value;

use super::{date, Step, Talk, SECRETARY};
use crate::evidence::{object, raw, Object};

pub(super) fn line(row: &Object, talk: &mut Talk) -> Step {
    if raw(row, "cwd").is_some_and(|folder| format!("{folder}/").contains(SECRETARY)) {
        return Step::NoChat;
    }
    // The user's own title goes before a made one, whichever comes first.
    if let Some(title) = raw(row, "customTitle") {
        talk.title = Some(title.into());
    }
    if let Some(title) = raw(row, "aiTitle") {
        talk.title.get_or_insert_with(|| title.into());
    }
    let is = |key: &str| row.get(key).is_some_and(|value| *value == Value::Bool(true) || value.as_f64() == Some(1.0));
    if !matches!(raw(row, "type"), Some("user" | "assistant")) || is("isSidechain") || is("isMeta") || is("isApiErrorMessage") {
        return Step::On;
    }
    object(row, "message").map_or(Step::On, |message| talk.message(message, date(row)))
}
