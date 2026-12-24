//! Whether a note's content changed since a mark was set on it, and what kind of write changed it.
//!
//! A port of the Swift `NoteFingerprint` and `NoteChangeKind`, checked against their frozen
//! results in `tests/evidence_parity.rs`. The hashes are stored in the secretary's marks:
//! another byte here and thousands of processed notes would look changed.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use chrono::{DateTime, DurationRound, TimeDelta, Utc};
use serde_json::Value;
use sha2::{Digest, Sha256};
use unicode_properties::{GeneralCategoryGroup, UnicodeGeneralCategory};

use crate::evidence::{image_texts, object, objects, raw, text, trimmed, Object, Source};
use crate::letters::nfc;
use crate::library::{Note, NoteKind};
use crate::store::is_sidecar_name;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fingerprint {
    /// Every transcript, typed, extracted and recognized text, and the refined text once a
    /// person edited it.
    pub text: String,
    /// What the model wrote (title, summary, unedited refined text) and when.
    pub analysis: String,
    texts: Vec<String>,
}

impl Fingerprint {
    pub fn of(note: &Note) -> Fingerprint {
        Fingerprint::of_source(&Source::of(note))
    }

    pub(crate) fn of_source(source: &Source) -> Fingerprint {
        let meta = &source.meta;
        let (transcription, card) = (object(meta, "transcription"), object(meta, "noteCard"));
        let (document, ocr) = (object(meta, "document"), object(meta, "ocr"));
        let refined = text(card, "refined_text");
        // Only dates stored as text count, as in Swift. Wimm writes numbers, so for most cards
        // these two are absent; reading the numbers would change the hashes in the marks.
        let edited = text(card, "refined_edited_at").is_some();

        let images = image_texts(meta);
        let mut texts = vec![
            text(transcription, "transcript").or(trimmed(meta.get("transcription"))),
            text(transcription, "localTranscript"),
            source.typed.as_deref(),
            text(document, "text"),
            text(ocr, "text"),
        ];
        let replaced = objects(transcription, "previousRuns");
        texts.extend(replaced.into_iter().map(|run| text(Some(run), "transcript")).filter(Option::is_some));
        texts.extend(earlier_texts(document));
        texts.extend(earlier_texts(ocr));
        texts.extend(images.iter().map(|text| Some(text.as_str())));
        texts.push(refined.filter(|_| edited));
        let analysis =
            [text(card, "title"), text(card, "summary"), refined.filter(|_| !edited), text(card, "processed_at")];

        Fingerprint {
            text: hash(texts.iter().map(|text| text.unwrap_or_default())),
            analysis: hash(analysis.iter().map(|text| text.unwrap_or_default())),
            texts: texts.into_iter().flatten().map(String::from).collect(),
        }
    }

    /// The distinct texts without case, punctuation and spacing: a re-run that only moves a
    /// comma keeps it, because the old text stays among the earlier runs. Apart from the other
    /// two, because it takes most of the time and only a changed text needs it.
    pub fn wording(&self) -> String {
        // Swift counts texts with the same letters in another Unicode form as one, keeps the
        // first and sorts by the composed form.
        let mut wording = BTreeMap::new();
        for words in self.texts.iter().map(|text| normalized(text)).filter(|words| !words.is_empty()) {
            wording.entry(nfc(&words).into_owned()).or_insert(words);
        }
        hash(wording.values().map(String::as_str))
    }
}

/// Texts a later reading of the same picture or document replaced.
fn earlier_texts(of: Option<&Object>) -> impl Iterator<Item = Option<&str>> {
    let runs = objects(of, "previousRuns").into_iter().map(Some);
    runs.map(|run| text(run, "text").or(text(run, "transcript")))
        .filter(|text| text.is_some_and(|text| text != "[[NO_SPEECH]]"))
}

/// Lowercase words with one space between them. Letters, marks and numbers by Unicode category,
/// as in Swift's `CharacterSet.alphanumerics`; `char::is_alphanumeric` draws the line elsewhere.
/// `str::to_lowercase` would also turn a final `Σ` into `ς`.
fn normalized(text: &str) -> String {
    use GeneralCategoryGroup::{Letter, Mark, Number};
    let lower: String = text.chars().flat_map(char::to_lowercase).collect();
    let words = lower.split(|c: char| !matches!(c.general_category_group(), Letter | Mark | Number));
    words.filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ")
}

/// The first 12 bytes of SHA-256 over the parts, joined by a character no text holds.
fn hash<'a>(parts: impl Iterator<Item = &'a str>) -> String {
    let joined = parts.collect::<Vec<_>>().join("\u{1F}");
    Sha256::digest(joined).iter().take(12).map(|byte| format!("{byte:02x}")).collect()
}

/// What kind of write moved a note's change time, read from the dates in its sidecar. A hint,
/// not a diff: a transcript synced from the iPhone carries the phone's run time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChangeKind {
    /// A transcription or recognition run finished, or replaced an earlier one.
    Transcript,
    /// The model rewrote title, summary or refined text.
    Analysis,
    /// A person edited the refined text or a typed note.
    Edited,
    /// Sync wrote the sidecar.
    Sync,
    /// None of these: a status, a flag or another write.
    Metadata,
}

impl ChangeKind {
    pub fn parse(name: &str) -> Option<ChangeKind> {
        use ChangeKind::*;
        [Transcript, Analysis, Edited, Sync, Metadata].into_iter().find(|kind| kind.as_str() == name)
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ChangeKind::Transcript => "transcript",
            ChangeKind::Analysis => "analysis",
            ChangeKind::Edited => "edited",
            ChangeKind::Sync => "sync",
            ChangeKind::Metadata => "metadata",
        }
    }

    /// The kinds behind a change at or after `since`, in the order above.
    pub fn since(note: &Note, since: DateTime<Utc>) -> Vec<ChangeKind> {
        ChangeKind::of_source(&Source::of(note), &note.path, note.kind, since)
    }

    pub(crate) fn of_source(source: &Source, path: &Path, kind: NoteKind, since: DateTime<Utc>) -> Vec<ChangeKind> {
        let meta = &source.meta;
        let (transcription, card) = (object(meta, "transcription"), object(meta, "noteCard"));
        let recent = |date: Option<&str>| date.and_then(moment).is_some_and(|date| date >= since);

        let started = text(transcription, "startedAt").or(text(transcription, "transcribedAt"));
        let mut replaced = objects(transcription, "previousRuns")
            .into_iter()
            .filter(|run| text(Some(run), "transcript").is_some())
            .map(|run| text(Some(run), "replacedAt"));
        let transcript = recent(started)
            || replaced.any(recent)
            || extraction_dates(meta).into_iter().any(|date| recent(Some(date)));
        let kinds = [
            (ChangeKind::Transcript, transcript),
            (ChangeKind::Analysis, recent(text(card, "processed_at"))),
            (ChangeKind::Edited, recent(text(card, "refined_edited_at")) || typed_file_changed(path, kind, since)),
            (ChangeKind::Sync, recent(text(Some(meta), "syncUpdatedAt"))),
        ];
        let kinds: Vec<ChangeKind> = kinds.into_iter().filter(|(_, holds)| *holds).map(|(kind, _)| kind).collect();
        if kinds.is_empty() { vec![ChangeKind::Metadata] } else { kinds }
    }
}

/// Swift reads milliseconds and drops the digits after them.
fn moment(raw: &str) -> Option<DateTime<Utc>> {
    let date = DateTime::parse_from_rfc3339(raw).ok()?.with_timezone(&Utc);
    date.duration_trunc(TimeDelta::milliseconds(1)).ok()
}

fn typed_file_changed(path: &Path, kind: NoteKind, since: DateTime<Utc>) -> bool {
    // Without the file here `path` is the sidecar, whose time says nothing about the text.
    let is_file = !path.file_name().and_then(|name| name.to_str()).is_some_and(is_sidecar_name);
    // A link's own time, as Swift reads it.
    let modified = || fs::symlink_metadata(path).and_then(|file| file.modified()).ok();
    kind == NoteKind::Text && is_file && modified().is_some_and(|time| DateTime::<Utc>::from(time) >= since)
}

/// When pictures and document pages were read.
fn extraction_dates(meta: &Object) -> Vec<&str> {
    let mut dates = Vec::new();
    for container in [object(meta, "ocr"), object(meta, "document")].into_iter().flatten() {
        dates.extend(raw(container, "pagesExtractedAt"));
        let list = |key: &str| objects(Some(container), key);
        let mut runs: Vec<&Object> = object(container, "imageAnalysis").into_iter().collect();
        runs.extend(list("previousImageAnalyses"));
        for image in list("images") {
            runs.push(image);
            runs.extend(object(image, "lastEmptyAttempt"));
        }
        runs.extend(list("pages").into_iter().filter_map(|page| page.get("analysis").and_then(Value::as_object)));
        for run in runs {
            dates.extend(raw(run, "completedAt"));
            let earlier = objects(Some(run), "previousImageAnalyses");
            dates.extend(earlier.into_iter().filter_map(|run| raw(run, "completedAt")));
        }
    }
    dates
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Library, Store};

    /// Judged as Swift judges them; `is_alphanumeric` and `str::to_lowercase` differ on each.
    #[test]
    fn words_are_cut_where_swift_cuts_them() {
        assert_eq!(normalized("ΟΔΟΣ, за\u{301}мок"), "οδοσ за\u{301}мок");
        assert_eq!(normalized("Ⓐ क्या x² 10½"), "क्या x² 10½");
        assert_eq!(normalized(" …👍 "), "");
    }

    #[test]
    fn digits_after_the_milliseconds_are_dropped() {
        assert_eq!(moment("2026-12-01T10:00:00.500999+01:00"), moment("2026-12-01T09:00:00.500Z"));
        assert_eq!(moment("вчера"), None);
    }

    /// On a mirror the text file can come later: the sidecar's own time is no edit of the text.
    #[test]
    fn a_new_sidecar_is_no_edit_of_a_text_that_is_not_here() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let path = store.recordings_dir().join("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json");
        fs::write(path, r#"{"fileExtension":"md","document":{"text":"Купить краску"}}"#).unwrap();
        let mut library = Library::new(store);
        let notes = library.refresh().unwrap();
        assert_eq!(ChangeKind::since(&notes[0], DateTime::UNIX_EPOCH), [ChangeKind::Metadata]);
    }
}
