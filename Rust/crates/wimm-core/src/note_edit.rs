//! The user's edit of a note's text, in Studio and on the iPhone.
//!
//! It goes into the card, whose text every reader puts before the note's own. The
//! file of a typed note is rewritten only when the editor showed all of it. An edit
//! that started from a text no longer there is refused: it would undo a change that
//! nobody saw.
use crate::letters::nfc;
use crate::sidecar::{self, Refusal, Sidecar};
use crate::store::sidecar_path;
use crate::Store;
use serde::Deserialize;
use serde_json::{json, Value};
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Edit {
    /// Its name in `Recordings/`.
    file: String,
    text: String,
    /// The card's text as the editor read it. None: it had none.
    refined_was: Option<String>,
    /// The file's text as the editor read it, if the file is to be rewritten too.
    typed_was: Option<String>,
    /// For a note without a card.
    title: String,
    summary: String,
    /// They also replace those of the card.
    retitle: bool,
    /// Seconds since 2001, as Swift writes a date into a card.
    edited_at: f64,
}

/// `is_file_behind`: the edit is in the card and could not be written to the file.
/// The next edit, from this text and the same `typed_was`, writes it.
pub(crate) fn edit(store: &Store, asked: Edit) -> Result<Value, Refusal> {
    let name = Path::new(&asked.file);
    if name.file_name() != Some(name.as_os_str()) {
        return Err(Refusal::Missing);
    }
    let file = store.recordings_dir().join(name);
    let path = sidecar_path(&file);
    let locked = sidecar::lock_existing(&file, &path)?;
    let mut meta = locked.fields.clone();
    let mut card = match meta.get("noteCard") {
        None | Some(Value::Null) => Sidecar::new(),
        Some(Value::Object(card)) => card.clone(),
        Some(_) => return Err(Refusal::Unreadable),
    };
    // The new text may be there already: an earlier try got that far.
    let refined = card.get("refined_text").and_then(Value::as_str).unwrap_or_default();
    if !same(refined, asked.refined_was.as_deref().unwrap_or_default()) && !same(refined, &asked.text) {
        return Err(Refusal::Changed);
    }
    if let Some(was) = &asked.typed_was {
        let typed = match fs::read(&file) {
            Ok(bytes) => String::from_utf8(bytes).map_err(|_| Refusal::Unreadable)?,
            Err(error) if error.kind() == ErrorKind::NotFound => return Err(Refusal::Changed),
            Err(_) => return Err(Refusal::Unreadable),
        };
        if !same(&typed, was) && !same(&typed, &asked.text) {
            return Err(Refusal::Changed);
        }
        // A copy of the file, which would become a second text of the note.
        if let Some(Value::String(copy)) = meta.get_mut("transcription") {
            copy.clone_from(&asked.text);
        }
    }
    let is_new = card.is_empty();
    if is_new {
        card.insert("schema".into(), json!("NoteCard@v1"));
        card.insert("note_file".into(), json!(asked.file));
        card.insert("processed_at".into(), Value::Null);
    }
    if is_new || asked.retitle {
        card.insert("title".into(), json!(asked.title));
        card.insert("summary".into(), json!(asked.summary));
    }
    card.insert("refined_text".into(), json!(asked.text));
    card.insert("refined_edited_at".into(), json!(asked.edited_at));
    meta.insert("noteCard".into(), Value::Object(card));
    locked.store(meta)?;
    let mut is_file_behind = false;
    if asked.typed_was.is_some() {
        let mode = fs::metadata(&file).ok().map(|now| now.permissions());
        is_file_behind = sidecar::write_atomically(&file, asked.text.as_bytes(), mode).is_err();
    }
    Ok(json!({"is_file_behind":is_file_behind}))
}

/// Swift's idea of equal texts. Every reader on the way to the editor drops a byte order mark, so none of them counts.
fn same(a: &str, b: &str) -> bool {
    let [a, b] = [a, b].map(|text| text.trim_start_matches('\u{FEFF}'));
    nfc(a) == nfc(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOTE: &str = "Wimm_2026-12-24_10-00-00_A1B2C3D4.md";

    fn note(text: &str, meta: Value) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        fs::write(store.recordings_dir().join(NOTE), text).unwrap();
        fs::write(sidecar_path(&store.recordings_dir().join(NOTE)), meta.to_string()).unwrap();
        (dir, store)
    }

    fn change(store: &Store, text: &str, more: Value) -> Result<Value, Refusal> {
        let mut asked = json!({"file":NOTE, "text":text, "title":"Имя", "summary":"Сводка", "retitle":false, "edited_at":788270400.5});
        asked.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        edit(store, serde_json::from_value(asked).unwrap())
    }

    fn meta(store: &Store) -> Sidecar {
        sidecar::read(&sidecar_path(&store.recordings_dir().join(NOTE))).unwrap()
    }

    fn typed(store: &Store) -> String {
        fs::read_to_string(store.recordings_dir().join(NOTE)).unwrap()
    }

    #[test]
    fn an_edit_changes_only_its_own_fields() {
        let (_dir, store) = note("Черновик", json!({"syncId":"keep", "transcription":"Черновик",
            "noteCard":{"title":"Т", "summary":"С", "refined_text":"До", "is_draft":true, "future":[42]}}));
        change(&store, "После", json!({"refined_was":"До"})).unwrap();
        assert_eq!(Value::Object(meta(&store)), json!({"syncId":"keep", "transcription":"Черновик",
            "noteCard":{"title":"Т", "summary":"С", "refined_text":"После", "refined_edited_at":788270400.5, "is_draft":true, "future":[42]}}));
        assert_eq!(typed(&store), "Черновик");
        // The next one goes on from there; the first editor may not.
        change(&store, "Ещё", json!({"refined_was":"После", "retitle":true})).unwrap();
        assert_eq!(meta(&store)["noteCard"]["title"], "Имя");
        assert_eq!(change(&store, "Старое", json!({"refined_was":"До"})), Err(Refusal::Changed));
        assert_eq!(change(&store, "Старое", json!({})), Err(Refusal::Changed));
        assert_eq!(meta(&store)["noteCard"]["refined_text"], "Ещё");
    }

    #[test]
    fn a_typed_note_is_rewritten_only_as_the_editor_saw_it() {
        let (_dir, store) = note("\u{feff}Чай", json!({"transcription":"Чай"}));
        // Both spellings of a letter are the same text, as in Swift.
        change(&store, "Чай и мёд", json!({"typed_was":"Чаи\u{306}"})).unwrap();
        assert_eq!(typed(&store), "Чай и мёд");
        assert_eq!(meta(&store)["transcription"], "Чай и мёд");
        assert_eq!(meta(&store)["noteCard"]["note_file"], NOTE);

        // The card was saved and the file was not: the same edit again.
        fs::write(store.recordings_dir().join(NOTE), "Чай").unwrap();
        change(&store, "Чай и мёд", json!({"typed_was":"Чай"})).unwrap();
        assert_eq!(typed(&store), "Чай и мёд");

        // The same with more typed since.
        fs::write(store.recordings_dir().join(NOTE), "Чай").unwrap();
        change(&store, "Чай и мёд!", json!({"typed_was":"Чай", "refined_was":"Чай и мёд"})).unwrap();
        assert_eq!(typed(&store), "Чай и мёд!");
        change(&store, "Чай и мёд", json!({"typed_was":"Чай и мёд!", "refined_was":"Чай и мёд!"})).unwrap();

        fs::write(store.recordings_dir().join(NOTE), "Чужое").unwrap();
        let before = meta(&store);
        let stale = json!({"typed_was":"Чай и мёд", "refined_was":"Чай и мёд"});
        assert_eq!(change(&store, "Моё", stale.clone()), Err(Refusal::Changed));
        fs::write(store.recordings_dir().join(NOTE), b"\xd0 \xff").unwrap();
        assert_eq!(change(&store, "Моё", stale), Err(Refusal::Unreadable));
        assert_eq!(meta(&store), before);
    }

    #[test]
    fn an_emptied_text_can_be_filled_again() {
        let (_dir, store) = note("Один", json!({"noteCard":{"refined_text":"Два"}}));
        change(&store, "", json!({"refined_was":"Два"})).unwrap();
        change(&store, "", json!({"refined_was":"Два"})).unwrap();
        change(&store, "Три", json!({"refined_was":""})).unwrap();
        assert_eq!(meta(&store)["noteCard"]["refined_text"], "Три");
    }

    #[test]
    fn a_transcript_with_its_history_stays() {
        let run = json!({"transcript":"Сырой", "previousRuns":[{"transcript":"Ранний"}]});
        let (_dir, store) = note("Сырой", json!({"transcription":run}));
        change(&store, "Чистый", json!({"typed_was":"Сырой"})).unwrap();
        assert_eq!(meta(&store)["transcription"], run);
    }

    #[test]
    fn nothing_is_made_or_replaced_where_the_note_is_not_clear() {
        let (_dir, store) = note("Один", json!({"noteCard":"?"}));
        assert_eq!(change(&store, "Два", json!({})), Err(Refusal::Unreadable));
        let sidecar = sidecar_path(&store.recordings_dir().join(NOTE));
        fs::write(&sidecar, "{").unwrap();
        assert_eq!(change(&store, "Два", json!({})), Err(Refusal::Unreadable));
        assert_eq!(fs::read_to_string(&sidecar).unwrap(), "{");
        for file in ["../Recordings/x.md", "x/y.md", "", "gone.md"] {
            assert_eq!(change(&store, "Два", json!({"file":file})), Err(Refusal::Missing), "{file}");
        }
        fs::remove_file(store.recordings_dir().join(NOTE)).unwrap();
        fs::remove_file(&sidecar).unwrap();
        assert_eq!(change(&store, "Два", json!({})), Err(Refusal::Missing));
        assert_eq!(fs::read_dir(store.recordings_dir()).unwrap().count(), 0);
    }
}
