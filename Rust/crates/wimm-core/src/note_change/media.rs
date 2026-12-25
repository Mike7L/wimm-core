//! What was read off a note's pictures and out of its document. The reading itself — Vision,
//! PDFKit, a model — is the caller's.

use std::path::Path;

use serde::Deserialize;
use serde_json::{json, Value};

use super::transcript::{self, forget_run, of, put};
use super::{object, Done, Note, Outcome};
use crate::evidence::{object as read_object, objects, raw, text, Object};
use crate::letters::swift_trim;
use crate::runs::{self, archive_extraction, earlier, is_audio};
use crate::sidecar::{same_value, Refusal, Sidecar};
use crate::store::{extension_lowercased, resolve, AUDIO_EXTENSIONS, IMAGE_EXTENSIONS};

const EARLIER_ANALYSES: &str = "previousImageAnalyses";

/// Old imports stored the recognized text alone.
fn ocr(meta: &mut Sidecar) -> Result<&mut Object, Refusal> {
    if let Some(Value::String(text)) = meta.get("ocr") {
        let text = json!({"text":text});
        meta.insert("ocr".into(), text);
    }
    object(meta, "ocr")
}

/// The text of a picture that is a note, or of the screen that a recording shows.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Picture {
    text: String,
    provider: String,
    model: String,
    started_at: String,
    elapsed_ms: i64,
    /// It is also what the note says.
    is_body: bool,
}

impl Picture {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let words = swift_trim(&self.text);
        let is_recording = is_audio(&note.file);
        let now = note.stamp();
        let ocr = ocr(meta)?;
        if words.is_empty() && text(Some(ocr), "text").is_some() {
            return Ok(Done::Kept("text"));
        }
        archive_extraction(ocr, &self.text, "provider", "model", &now)?;
        ocr.extend(fields(json!({"provider":self.provider, "model":self.model, "startedAt":self.started_at,
            "elapsedMs":self.elapsed_ms, "source":if is_recording { "screenshot" } else { "image" }, "text":self.text})));
        if is_recording || words.is_empty() {
            return Ok(Done::Changed);
        }
        let document = object(meta, "document")?;
        archive_extraction(document, words, "textProvider", "textModel", &now)?;
        document.insert("text".into(), json!(words));
        document.insert("startedAt".into(), json!(self.started_at));
        for (key, value) in [("textProvider", &self.provider), ("textModel", &self.model)] {
            if !swift_trim(value).is_empty() {
                document.insert(key.into(), json!(swift_trim(value)));
            }
        }
        if !self.is_body {
            return Ok(Done::Changed);
        }
        let seconds = (words.split_whitespace().count() as f64 / 180.0 * 60.0).clamp(10.0, 3600.0);
        let run = json!({"provider":self.provider, "model":self.model, "started_at":self.started_at,
            "elapsed_ms":self.elapsed_ms, "text":words, "is_silence":false, "audio_seconds":seconds});
        serde_json::from_value::<transcript::Run>(run).map_err(|_| Refusal::Changed)?.apply(meta, note)
    }
}

/// One picture as a batch has read it: `record` is the whole reading, `text` what it says.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Image {
    /// Where it is, if it only belongs to the note. None: it is the note.
    screenshot: Option<String>,
    record: Object,
    text: String,
    provider: String,
    model: String,
    completed_at: Option<String>,
    elapsed_ms: i64,
}

pub(super) fn images(meta: &mut Sidecar, images: Vec<Image>, note: &Note) -> Outcome {
    if images.is_empty() {
        return Ok(Done::Kept("empty"));
    }
    let mut shown = match read_object(meta, "ocr") {
        Some(ocr) => earlier(ocr, "images")?,
        None => Vec::new(),
    };
    let had_screenshots = !shown.is_empty();
    let mut own = None;
    let mut is_shown_changed = false;
    for image in images {
        match &image.screenshot {
            None => own = Some(image),
            Some(path) => {
                screenshot(&mut shown, &resolve(Path::new(path)), &image, note)?;
                is_shown_changed = true;
            }
        }
    }
    if let Some(image) = own {
        picture_note(meta, image, note)?;
    }
    if had_screenshots || is_shown_changed {
        let ocr = ocr(meta)?;
        let words = shown.iter().filter_map(|row| {
            let words = text(row.as_object(), "text")?;
            let name = Path::new(row.get("source")?.as_str()?).file_name()?.to_string_lossy();
            Some(format!("[image source: {name}]\n{words}"))
        });
        let words = words.collect::<Vec<_>>().join("\n\n");
        if !words.is_empty() || text(Some(ocr), "text").is_none() {
            archive_extraction(ocr, &words, "provider", "model", &note.stamp())?;
            let is_described = shown.iter().any(|row| row.get("caption").is_some());
            ocr.extend(fields(json!({"text":words, "provider":if is_described { "on-device" } else { "vision" },
                "model":"Vision image batch", "startedAt":note.stamp(), "source":"screenshots"})));
        }
        ocr.insert("images".into(), Value::Array(shown));
    }
    Ok(Done::Changed)
}

/// The row of a picture that was read before is replaced, and kept inside the new one.
fn screenshot(shown: &mut Vec<Value>, path: &Path, image: &Image, note: &Note) -> Result<(), Refusal> {
    let mut row = image.record.clone();
    row.insert("text".into(), json!(image.text));
    let before = shown.iter_mut().filter_map(Value::as_object_mut).find(|before| {
        let source = raw(before, "source").map(|source| source.strip_prefix("file://").unwrap_or(source));
        source.is_some_and(|source| resolve(&note.store.base_dir().join(source)) == path)
    });
    let Some(before) = before else {
        shown.push(Value::Object(row));
        return Ok(());
    };
    if swift_trim(&image.text).is_empty() && raw(before, "text").is_some_and(|text| !text.is_empty()) {
        before.insert("lastEmptyAttempt".into(), Value::Object(row));
        return Ok(());
    }
    let mut history = earlier(before, EARLIER_ANALYSES)?;
    before.remove(EARLIER_ANALYSES);
    if !same_value(&Value::Object(before.clone()), &Value::Object(row.clone())) {
        history.push(Value::Object(before.clone()));
    }
    row.insert(EARLIER_ANALYSES.into(), Value::Array(history));
    *before = row;
    Ok(())
}

fn picture_note(meta: &mut Sidecar, image: Image, note: &Note) -> Result<(), Refusal> {
    if !IMAGE_EXTENSIONS.contains(&extension_lowercased(&note.file).as_str()) {
        return Err(Refusal::Changed);
    }
    let now = note.stamp();
    let read_at = image.completed_at.clone().unwrap_or_else(|| now.clone());
    // First: an old note has its text as a bare string there.
    let source = raw(ocr(meta)?, "source").map(String::from);
    let known = [read_object(meta, "ocr"), read_object(meta, "document")]
        .map(|of| of.and_then(|of| raw(of, "text")).unwrap_or_default().to_string());
    let ocr = ocr(meta)?;
    if !image.text.is_empty() || raw(ocr, "text").unwrap_or_default().is_empty() {
        archive_extraction(ocr, &image.text, "provider", "model", &now)?;
        ocr.extend(fields(json!({"text":image.text, "provider":image.provider, "model":image.model,
            "source":source.as_deref().unwrap_or("image"), "startedAt":read_at, "elapsedMs":image.elapsed_ms})));
    }
    analysis(ocr, image.record)?;
    if image.text.is_empty() {
        return Ok(());
    }
    let document = object(meta, "document")?;
    archive_extraction(document, &image.text, "textProvider", "textModel", &now)?;
    document.extend(fields(json!({"text":image.text, "textProvider":image.provider, "textModel":image.model})));
    // A picture can be all that is left of a recording: then the words were spoken, and stay.
    let mut transcription = of(meta);
    let words = raw(&transcription, "transcript").unwrap_or_default();
    let is_of_picture = words.is_empty() || known.iter().any(|known| known == words);
    let was_recording = source.as_deref().is_some_and(|source| source.starts_with("screenshot")) || has_audio(&note.file);
    if is_of_picture && !was_recording {
        runs::archive(&mut transcription, &image.text, &now)?;
        forget_run(&mut transcription);
        transcription.extend(fields(json!({"transcript":image.text, "provider":image.provider, "model":image.model,
            "speechStatus":"speech", "startedAt":read_at})));
        put(meta, transcription);
    }
    Ok(())
}

fn has_audio(file: &Path) -> bool {
    let base = file.with_extension("").to_string_lossy().into_owned();
    let derived = ["_micro.m4a", "_mini.m4a"].map(String::from);
    derived.into_iter().chain(AUDIO_EXTENSIONS.iter().map(|ending| format!(".{ending}"))).any(|ending| Path::new(&format!("{base}{ending}")).exists())
}

/// The whole reading of a picture; a different one from before is kept once.
fn analysis(of: &mut Object, record: Object) -> Result<(), Refusal> {
    let record = Value::Object(record);
    if let Some(before) = of.get("imageAnalysis").filter(|before| before.is_object() && !same_value(before, &record)).cloned() {
        let mut history = earlier(of, EARLIER_ANALYSES)?;
        if !history.iter().any(|kept| same_value(kept, &before)) {
            history.push(before);
        }
        of.insert(EARLIER_ANALYSES.into(), Value::Array(history));
    }
    of.insert("imageAnalysis".into(), record);
    Ok(())
}

/// What a document says. Without any text its pages are kept all the same: they say why.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Document {
    text: String,
    provider: String,
    model: Option<String>,
    page_count: Option<i64>,
    source_path: Option<String>,
    pages: Option<Vec<Object>>,
    source_sha256: Option<String>,
    image: Option<Object>,
    seconds: Option<f64>,
}

impl Document {
    pub(super) fn apply(self, meta: &mut Sidecar, note: &Note) -> Outcome {
        let now = note.stamp();
        let is_empty = swift_trim(&self.text).is_empty();
        if is_empty && self.pages.is_none() && self.image.is_none() {
            return Ok(Done::Kept("empty"));
        }
        let document = object(meta, "document")?;
        if let Some(pages) = self.pages {
            let pages = Value::Array(pages.into_iter().map(Value::Object).collect());
            let before = objects(Some(document), "pages");
            if !before.is_empty() && !same_value(&document["pages"], &pages) {
                let mut history = earlier(document, "previousPageRuns")?;
                let hash = document.get("sourceSHA256").cloned().unwrap_or(Value::Null);
                history.push(json!({"pages":document["pages"], "sourceSHA256":hash, "replacedAt":now}));
                document.insert("previousPageRuns".into(), Value::Array(history));
            }
            document.extend(fields(json!({"pages":pages, "pagesSchema":1, "pagesExtractedAt":now})));
            match self.source_sha256 {
                Some(hash) => document.insert("sourceSHA256".into(), json!(hash)),
                None => document.remove("sourceSHA256"),
            };
        }
        if let Some(image) = self.image {
            analysis(document, image)?;
        }
        if is_empty {
            return Ok(Done::Changed);
        }
        archive_extraction(document, &self.text, "textProvider", "textModel", &now)?;
        document.insert("text".into(), json!(self.text));
        document.insert("textProvider".into(), json!(self.provider));
        if let Some(model) = self.model.filter(|model| !model.is_empty()) {
            document.insert("textModel".into(), json!(model));
        }
        if let Some(count) = self.page_count {
            document.insert("pageCount".into(), json!(count));
        }
        if let Some(path) = self.source_path {
            document.insert("sourcePath".into(), json!(path));
        }
        // In the same write: with the document's text alone the next look for documents without
        // one would take the note as done, while its reader still shows the old text.
        transcript::text(meta, &self.text, self.seconds, note)
    }
}

fn fields(value: Value) -> Object {
    match value {
        Value::Object(fields) => fields,
        _ => Object::new(),
    }
}
