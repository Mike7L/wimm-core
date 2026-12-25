//! How large the library is: its notes, how many of them have a card, how long the recordings are together, and the
//! size of the event log.

use std::fs;
use std::path::Path;

use serde::Deserialize;
use serde_json::Value;

use crate::costs::{grouped, log_files, log_folder};
use crate::library::{files_with_media, NoteFile, NoteKind, SnapshotError};
use crate::store::{file_base, strip_derived_audio_suffix};
use crate::Store;

pub(crate) enum Refusal {
    Library(SnapshotError),
    Because(String),
}

/// All that is counted of a sidecar.
#[derive(Default, Deserialize)]
#[serde(default)]
struct Head {
    duration: Value,
    #[serde(rename = "noteCard")]
    card: Value,
}

/// `None` for a sidecar that is there and says nothing that can be read.
fn head(file: &NoteFile) -> Option<Head> {
    let Some(path) = file.sidecar() else { return Some(Head::default()) };
    let bytes = fs::read(path).ok()?;
    if bytes.is_empty() { Some(Head::default()) } else { serde_json::from_slice(&bytes).ok() }
}

/// Whether the apps can read it: one field of another type, and they show the note as if it had no card.
fn is_card(card: &Value) -> bool {
    let all = |keys: &[&str], fits: fn(&Value) -> bool| keys.iter().all(|key| card.get(key).is_none_or(|value| value.is_null() || fits(value)));
    let is_list = |value: &Value| value.as_array().is_some_and(|items| items.iter().all(Value::is_string));
    ["schema", "note_file", "title", "summary"].iter().all(|key| card.get(key).is_some_and(Value::is_string))
        && all(&["lang", "refined_text", "agent_recommendation", "agent_reason"], Value::is_string)
        && all(&["is_artifact", "is_liked", "is_insight", "is_draft"], Value::is_boolean)
        && all(&["refined_edited_at", "processed_at"], Value::is_number)
        && (card.get("processed_at").is_some() || all(&["is_unprocessed"], Value::is_boolean))
        && all(&["connected_note_ids"], is_list)
}

/// A copy of a recording that was made to be sent.
fn is_derived(path: &Path) -> bool {
    let base = file_base(path);
    NoteKind::of(path) == NoteKind::Audio && strip_derived_audio_suffix(&base) != base
}

pub(crate) fn report(store: &Store) -> Result<String, Refusal> {
    let files = files_with_media(store).map_err(Refusal::Library)?;
    let (mut notes, mut carded, mut unreadable, mut seconds) = (0, 0, 0, 0.0);
    for (_, file) in files.iter().filter(|(path, _)| !is_derived(path)) {
        notes += 1;
        let Some(head) = head(file) else {
            unreadable += 1;
            continue;
        };
        if let Some(duration) = head.duration.as_f64() {
            seconds += duration;
            carded += usize::from(is_card(&head.card));
        }
    }
    let logs = log_files(store).map_err(Refusal::Because)?;
    let bytes: u64 = logs.iter().filter_map(|file| fs::metadata(file).ok()).filter(fs::Metadata::is_file).map(|file| file.len()).sum();
    let broken = if unreadable == 0 { String::new() } else { format!("\n  ⚠️  Unreadable sidecars:    {unreadable}") };
    Ok(format!(
        "📊 WIMM Statistics\n\n\
         Files:\n  Total Recordings: {notes}\n\n\
         Processing Status:\n  ✅ Processed (NoteCards): {carded}\n  ⏳ Pending/Raw:           {}{broken}\n\n\
         Volume:\n  ⏱️ Total Duration:        {}\n  🗓️ Average/Day (Est):     Too complex for quick stats\n\n\
         System:\n  🗂️ Unified Event Logs:    {} files ({:.1} MB)\n  📁 Path:                  {}",
        notes - carded, length(seconds), logs.len(), bytes as f64 / 1024.0 / 1024.0, log_folder(store).display(),
    ))
}

/// `1h 2m 3s`, without the parts that are zero.
fn length(seconds: f64) -> String {
    let seconds = seconds as i64;
    let parts = [(seconds / 3600, "h"), (seconds / 60 % 60, "m"), (seconds % 60, "s")];
    let parts: Vec<String> = parts.iter().filter(|(count, _)| *count != 0).map(|(count, unit)| format!("{}{unit}", grouped(*count))).collect();
    if parts.is_empty() { "0s".into() } else { parts.join(" ") }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_length_says_only_what_is_not_zero() {
        for (seconds, text) in [(0.4, "0s"), (59.99, "59s"), (60.0, "1m"), (3605.0, "1h 5s"), (3661.7, "1h 1m 1s"), (3_600_000.0, "1 000h")] {
            assert_eq!(length(seconds), text);
        }
    }

    #[test]
    fn a_card_that_the_apps_cannot_read_is_none() {
        let card = json!({"schema":"NoteCard@v1", "note_file":"a.m4a", "title":"", "summary":"Ёлка", "processed_at":null});
        assert!(is_card(&card));
        for (key, value) in [("title", Value::Null), ("is_liked", json!(1)), ("processed_at", json!("2026-12-01")), ("connected_note_ids", json!([1]))] {
            let mut other = card.clone();
            other[key] = value;
            assert!(!is_card(&other), "{key}");
        }
        assert!(!is_card(&Value::Null));
    }

    #[test]
    fn notes_are_counted_and_broken_sidecars_are_said() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        assert!(matches!(report(&store), Err(Refusal::Library(SnapshotError::Missing))));
        store.ensure_dirs().unwrap();
        let write = |name: &str, text: &str| fs::write(store.recordings_dir().join(name), text).unwrap();
        let card = r#"{"schema":"NoteCard@v1","note_file":"a.m4a","title":"","summary":"Ёлка"}"#;
        write("a.m4a", "");
        write("a_micro.m4a", "");
        write("a_screen1.png", "");
        write("a.meta.json", &format!(r#"{{"duration":61.5,"noteCard":{card}}}"#));
        write("b.m4a", "");
        write("b.meta.json", r#"{"duration":3600}"#);
        write("c.md", "текст");
        write("c.meta.json", &format!(r#"{{"noteCard":{card}}}"#));
        write("d_mini.m4a", "");
        let text = report(&store).unwrap_or_default();
        for line in ["Total Recordings: 3\n", "(NoteCards): 1\n", "Pending/Raw:           2\n", "Duration:        1h 1m 1s\n", "0 files (0.0 MB)"] {
            assert!(text.contains(line), "{line} in {text}");
        }
        write("b.meta.json", "{");
        fs::create_dir_all(log_folder(&store)).unwrap();
        fs::write(log_folder(&store).join("events_2026-12-01.jsonl"), vec![b' '; 104_858]).unwrap();
        let text = report(&store).unwrap_or_default();
        for line in ["Pending/Raw:           2\n  ⚠️  Unreadable sidecars:    1\n", "Duration:        1m 1s\n", "1 files (0.1 MB)"] {
            assert!(text.contains(line), "{line} in {text}");
        }
    }
}
