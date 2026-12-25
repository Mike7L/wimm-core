//! The card a model writes about a note.

use serde::Deserialize;
use serde_json::{json, Value};

use super::{Done, Outcome};
use crate::evidence::Object;
use crate::sidecar::{Refusal, Sidecar};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Card {
    /// Every field of the new card, null where it says nothing.
    card: Object,
    lang: Option<String>,
    /// The words that the model was given to spell by.
    glossary: Option<Value>,
    /// Only for a note that has none.
    #[serde(default)]
    is_fallback: bool,
}

impl Card {
    /// The model knows nothing of what the user has made of the card before. Read under the
    /// lock: the text may have been edited while the model was thinking.
    pub(super) fn apply(self, meta: &mut Sidecar) -> Outcome {
        let before = match meta.get("noteCard") {
            None | Some(Value::Null) => Object::new(),
            Some(Value::Object(_)) if self.is_fallback => return Ok(Done::Kept("card")),
            Some(Value::Object(before)) => before.clone(),
            Some(_) => return Err(Refusal::Unreadable),
        };
        let mut card = before.clone();
        // Of the model that wrote the last one.
        for key in ["provider", "model_used", "is_unprocessed"] {
            card.remove(key);
        }
        card.extend(self.card);
        let mut keep = |key: &str| {
            if let Some(value) = before.get(key).filter(|value| !value.is_null()) {
                card.insert(key.into(), value.clone());
            }
        };
        if before.get("refined_edited_at").is_some_and(|edited| !edited.is_null()) {
            keep("refined_text");
            keep("refined_edited_at");
        }
        for key in ["is_liked", "is_insight", "is_draft", "is_artifact", "connected_note_ids"] {
            keep(key);
        }
        meta.insert("schema".into(), json!("WimmMeta@v1"));
        meta.insert("lang".into(), json!(self.lang));
        meta.insert("noteCard".into(), Value::Object(card));
        if !self.is_fallback {
            meta.insert("analysisGlossary".into(), json!(self.glossary));
            meta.insert("analysisPseudonymization".into(), Value::Null);
        }
        Ok(Done::Changed)
    }
}

/// The note is to be analyzed once more: its card is as good as unfinished.
pub(super) fn again(meta: &mut Sidecar) -> Outcome {
    let Some(card) = meta.get_mut("noteCard").and_then(Value::as_object_mut) else { return Ok(Done::Kept("card")) };
    card.insert("processed_at".into(), Value::Null);
    Ok(Done::Changed)
}
