//! Codex: a row holds its `payload`, and the first one describes the session.

use super::{date, Step, Talk, SECRETARY};
use crate::evidence::{object, raw, Object};

pub(super) fn line(row: &Object, talk: &mut Talk) -> Step {
    let none = Object::new();
    let payload = object(row, "payload").unwrap_or(&none);
    if raw(payload, "cwd").is_some_and(|folder| format!("{folder}/").contains(SECRETARY)) {
        return Step::NoChat;
    }
    match raw(row, "type") {
        Some("session_meta") => {
            if object(payload, "source").is_some_and(|source| source.get("subagent").is_some()) {
                return Step::NoChat;
            }
            talk.date = date(payload);
            Step::On
        }
        Some("response_item") if raw(payload, "type") == Some("message") => talk.message(payload, date(row)),
        _ => Step::On,
    }
}
