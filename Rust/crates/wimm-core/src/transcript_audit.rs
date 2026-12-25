//! The transcripts of the library that cannot be all that was said, or were never said. It only reports: whether to
//! listen again is the user's decision, so no sidecar is written here.
//!
//! The sound is measured by the caller, who can decode it: he first asks which files, then comes with their sounds.

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::PathBuf;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::costs::padded;
use crate::evidence::{raw, Object};
use crate::health::{self, Limits, Sound, WORDS_TO_JUDGE_BY};
use crate::letters::swift_trim;
use crate::library::{files_with_media, SnapshotError};
use crate::runs::is_audio;
use crate::store::{file_base, strip_derived_audio_suffix};
use crate::Store;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Which {
    /// Only transcripts whose model or provider contains it.
    model: Option<String>,
    limit: Option<usize>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    which: Which,
    #[serde(default)]
    limits: Limits,
    /// Words in a minute of speech. The library's own median if not given.
    baseline: Option<f64>,
    /// By the note's name; null where the file cannot be decoded. A note that is not here came after the question for
    /// files and is left out. Without any only loops and the model's doubts are looked for.
    sounds: Option<HashMap<String, Option<Sound>>>,
}

struct Stored {
    name: String,
    /// What of it is there to be heard.
    file: PathBuf,
    /// `original`, or the copy that is left of it.
    source: &'static str,
    text: String,
    model: String,
    is_marked_silent: bool,
    sent: Option<f64>,
    live: Option<usize>,
    /// The mean, and what is kept of the single words.
    confidence: Option<(f64, Option<(f64, f64)>)>,
}

#[derive(Default)]
struct Found {
    notes: Vec<Stored>,
    unreadable: usize,
}

fn is_failure(text: &str) -> bool {
    let text = text.to_lowercase();
    text.starts_with("transcription failed") || text.contains("api error") || text.contains("err:")
}

/// The recordings with a transcript, by name. One file for each: the original, else the largest copy left.
fn stored(store: &Store, which: &Which) -> Result<Found, SnapshotError> {
    let mut files: BTreeMap<String, (usize, PathBuf)> = BTreeMap::new();
    let mut paths: Vec<PathBuf> = files_with_media(store)?.into_iter().map(|(path, _)| path).filter(|path| is_audio(path)).collect();
    paths.sort();
    for path in paths {
        let base = file_base(&path);
        let rank = if base.ends_with("_micro") { 2 } else { usize::from(base.ends_with("_mini")) };
        let note = strip_derived_audio_suffix(&base).to_string();
        if files.get(&note).is_none_or(|(other, _)| rank < *other) {
            files.insert(note, (rank, path));
        }
    }
    let filter = which.model.as_ref().map(|model| model.to_lowercase());
    let mut found = Found::default();
    for (note, (rank, file)) in files {
        let Ok(bytes) = fs::read(store.recordings_dir().join(format!("{note}.meta.json"))) else { continue };
        let Ok(Value::Object(meta)) = serde_json::from_slice(&bytes) else {
            found.unreadable += usize::from(!bytes.is_empty());
            continue;
        };
        let Some(Value::Object(run)) = meta.get("transcription") else { continue };
        let Some(text) = raw(run, "transcript").map(swift_trim) else { continue };
        if text.is_empty() || text.contains("[[NO_SPEECH]]") || is_failure(text) {
            continue;
        }
        let model = raw(run, "model").or_else(|| raw(run, "provider")).unwrap_or_default();
        if filter.as_ref().is_some_and(|filter| !model.to_lowercase().contains(filter.as_str())) {
            continue;
        }
        let quality = run.get("quality").and_then(Value::as_object);
        let number = |of: Option<&Object>, key: &str| of.and_then(|of| of.get(key)).and_then(Value::as_f64);
        let mean = number(Some(run), "confidence").or_else(|| number(quality, "confidence"));
        let in_words = number(quality, "p10Confidence").zip(number(quality, "lowConfidenceWordShare"));
        found.notes.push(Stored {
            name: format!("{note}.{}", file.extension().unwrap_or_default().to_string_lossy()),
            file,
            source: ["original", "mini", "micro"][rank],
            text: text.to_string(),
            model: if model.is_empty() { "?".into() } else { model.to_string() },
            is_marked_silent: meta.get("suspectedNoSpeech") == Some(&Value::Bool(true)),
            sent: number(Some(run), "audioDurationSec"),
            live: raw(run, "localTranscript").map(|live| health::words(live).len()),
            confidence: mean.map(|mean| (f64::from((mean as f32).clamp(0.0, 1.0)), in_words)),
        });
        if which.limit == Some(found.notes.len()) {
            break;
        }
    }
    if which.limit == Some(0) {
        found.notes.clear();
    }
    Ok(found)
}

/// What is to be measured: the note's name, and the file that is there to be heard.
pub(crate) fn files(store: &Store, which: &Which) -> Result<Value, SnapshotError> {
    let found = stored(store, which)?;
    let file = |note: &Stored| json!({"name":note.name, "file":note.file.file_name().unwrap_or_default().to_string_lossy()});
    Ok(json!({"files":found.notes.iter().map(file).collect::<Vec<_>>()}))
}

const KINDS: [&str; 4] = ["LOOP", "SILENCE", "SHORT", "CONFIDENCE"];

struct Row<'a> {
    note: &'a Stored,
    source: &'static str,
    count: usize,
    share: f64,
    phrase: String,
    times: usize,
    sound: Option<&'a Sound>,
    /// Why, for each of `KINDS`.
    reasons: [Option<&'static str>; 4],
}

impl Row<'_> {
    /// Whether the text can be measured against the speech: it is neither a loop nor written over silence.
    fn is_measurable(&self) -> bool {
        self.reasons[0].is_none() && self.reasons[1].is_none()
    }

    fn kinds(&self) -> Vec<&'static str> {
        KINDS.iter().zip(self.reasons).filter_map(|(kind, reason)| reason.map(|_| *kind)).collect()
    }

    fn described(&self, usual: f64) -> String {
        let [is_loop, silence, short, unsure] = self.reasons;
        let mut parts = Vec::new();
        if let Some(sound) = self.sound {
            parts.push(format!("dur={:.1}min speech={:.1}min", sound.minutes(), sound.speech_minutes()));
        }
        parts.push(format!("words={}", self.count));
        if let Some(kind) = is_loop {
            parts.push(format!("{kind} repeated6={:.2} top={}×\"{}\"", self.share, self.times, self.phrase));
        }
        if let Some((reason, sound)) = silence.zip(self.sound) {
            let (peak, median) = (sound.peak_decibels(), sound.median_decibels());
            parts.push(format!("{reason} peak={peak:.0}dBFS median={median:.0}dBFS audible={}s", sound.audible_seconds()));
        }
        if let Some((reason, sound)) = short.zip(self.sound) {
            let rate = sound.words_a_minute(self.count);
            parts.push(format!("{reason} wpm={rate:.0} ratio={:.2} laterHalfSpeech={:.0}%", ratio(rate, usual), sound.later_share() * 100.0));
            parts.extend(self.note.sent.map(|sent| format!("sentAudio={sent:.0}s")));
            parts.extend(self.note.live.map(|live| format!("localWords={live}")));
        }
        if let Some((reason, (mean, in_words))) = unsure.zip(self.note.confidence) {
            let (tenth_part, low) = in_words.unwrap_or((mean, if mean < 0.6 { 1.0 } else { 0.0 }));
            parts.push(format!("{reason} conf={mean:.2} p10={tenth_part:.2} lowShare={low:.2}"));
        }
        if self.note.is_marked_silent {
            parts.push("suspectedNoSpeech=true".into());
        }
        if self.source != "original" {
            parts.push(format!("audio={}", self.source));
        }
        parts.join("  ")
    }

    fn cells(&self, usual: f64) -> [String; 20] {
        let heard = self.sound.filter(|_| self.reasons[0].is_none());
        let measured = self.sound.filter(|_| self.is_measurable());
        let of = |sound: Option<&Sound>, cell: &dyn Fn(&Sound) -> String| sound.map(cell).unwrap_or_default();
        let because = |reason: Option<&str>| reason.unwrap_or_default().to_string();
        [
            self.note.name.clone(), self.note.model.clone(), self.source.into(),
            of(self.sound, &|sound| format!("{:.2}", sound.minutes())),
            of(self.sound, &|sound| format!("{:.2}", sound.speech_minutes())),
            self.count.to_string(), format!("{:.3}", self.share), self.times.to_string(),
            of(heard, &|sound| format!("{:.1}", sound.peak_decibels())),
            of(heard, &|sound| format!("{:.1}", sound.median_decibels())),
            of(heard, &|sound| sound.audible_seconds().to_string()),
            because(self.reasons[1]),
            of(measured, &|sound| format!("{:.0}", sound.words_a_minute(self.count))),
            of(measured, &|sound| format!("{:.2}", ratio(sound.words_a_minute(self.count), usual))),
            of(measured, &|sound| format!("{:.2}", sound.later_share())),
            because(self.reasons[2]),
            self.note.sent.map(|sent| format!("{sent:.1}")).unwrap_or_default(),
            self.note.live.map(|live| live.to_string()).unwrap_or_default(),
            self.note.is_marked_silent.to_string(), self.kinds().join("+"),
        ]
    }
}

fn ratio(rate: f64, usual: f64) -> f64 {
    if usual > 0.0 { rate / usual } else { 0.0 }
}

/// Of the notes of one to ten minutes of speech that nothing else speaks against, and how many they were.
fn median_rate(rows: &[Row]) -> (f64, usize) {
    let usual = |row: &Row| {
        let sound = row.sound.filter(|sound| row.is_measurable() && (1.0..=10.0).contains(&sound.speech_minutes()))?;
        Some(sound.words_a_minute(row.count))
    };
    let mut rates: Vec<f64> = rows.iter().filter_map(usual).collect();
    let count = rates.len();
    rates.retain(|rate| *rate > 0.0);
    rates.sort_by(f64::total_cmp);
    (rates.get(rates.len() / 2).copied().unwrap_or_default(), count)
}

/// The report in words, and as a table. It quotes the phrases that repeat.
pub(crate) fn report(store: &Store, asked: &Asked) -> Result<Value, SnapshotError> {
    let found = stored(store, &asked.which)?;
    let mut rows = Vec::new();
    for note in &found.notes {
        let sound = match asked.sounds.as_ref().map(|sounds| sounds.get(&note.name)) {
            None => None,
            Some(Some(sound)) => Some(sound.as_ref()),
            Some(None) => continue,
        };
        let words = health::words(&note.text);
        let (share, top) = health::repeated(&words);
        let (phrase, times) = top.unwrap_or_default();
        let count = words.len();
        let is_loop = (share > asked.limits.loop_share).then(|| health::loop_kind(times));
        // A loop has more words than anybody can say, so it would always look like silence too.
        let silence = sound.flatten().filter(|_| is_loop.is_none()).and_then(|sound| sound.silence(count));
        let unsure = note.confidence.and_then(|(mean, in_words)| health::unsure(mean, in_words.filter(|_| count >= WORDS_TO_JUDGE_BY)));
        let source = if sound.is_some_and(|sound| sound.is_none()) { "unreadable" } else { note.source };
        rows.push(Row { note, source, count, share, phrase, times, sound: sound.flatten(), reasons: [is_loop, silence, None, unsure] });
    }
    let (median, sample) = median_rate(&rows);
    let usual = asked.baseline.unwrap_or(median);
    for row in rows.iter_mut().filter(|row| row.is_measurable()) {
        row.reasons[2] = row.sound.and_then(|sound| sound.short(row.count, usual, row.note.sent, row.note.live, &asked.limits));
    }
    let mut table = String::from("name,model,audio,durationMin,speechMin,words,repeated6,topCount,peakDBFS,medianDBFS,audibleSec,silenceReason,\
                                  wpm,ratio,laterHalfSpeech,shortReason,sentAudioSec,localWords,suspectedNoSpeech,kinds\n");
    for row in &rows {
        table += &row.cells(usual).map(quoted).join(",");
        table.push('\n');
    }
    let mut lines = vec![
        format!("🔎 audit-transcripts — READ-ONLY — dir {}", store.recordings_dir().display()),
        format!("   transcripts: {}{}{}", rows.len(), asked.which.model.as_ref().map(|model| format!(" (model ~ {model})")).unwrap_or_default(),
                if asked.sounds.is_none() { " — audio skipped" } else { "" }),
    ];
    lines.extend(findings(&rows, usual));
    lines.extend(summary(&rows, usual, sample, found.unreadable));
    Ok(json!({"text":lines.join("\n"), "csv":table}))
}

/// A name may hold a comma, which would move every cell after it.
fn quoted(cell: String) -> String {
    if cell.contains([',', '"', '\n']) { format!("\"{}\"", cell.replace('"', "\"\"")) } else { cell }
}

fn findings(rows: &[Row], usual: f64) -> Vec<String> {
    let mut lines = Vec::new();
    for (index, kind) in KINDS.iter().enumerate() {
        let hits: Vec<&Row> = rows.iter().filter(|row| row.reasons[index].is_some()).collect();
        if *kind == "CONFIDENCE" && hits.is_empty() {
            continue;
        }
        lines.push(format!("\n── {kind} ({}) ──", hits.len()));
        lines.extend(hits.iter().map(|row| format!("  {}  [{}]  {}", row.note.name, row.note.model, row.described(usual))));
    }
    lines
}

fn summary(rows: &[Row], usual: f64, sample: usize, unreadable: usize) -> Vec<String> {
    let mut lines = vec![
        "\n══════════ SUMMARY ══════════".to_string(),
        format!("scanned:   {}", rows.len()),
        format!("baseline:  {usual:.0} words / speech-minute (median of {sample})"),
        format!("unreadable audio: {}", rows.iter().filter(|row| row.source == "unreadable").count()),
    ];
    if unreadable > 0 {
        lines.push(format!("unreadable sidecars: {unreadable}"));
    }
    let count = |rows: &[&Row], index: usize| rows.iter().filter(|row| row.reasons[index].is_some()).count();
    let all: Vec<&Row> = rows.iter().collect();
    lines.push(format!("LOOP {}  SILENCE {}  SHORT {}  any {}", count(&all, 0), count(&all, 1), count(&all, 2),
                       rows.iter().filter(|row| !row.kinds().is_empty()).count()));
    lines.push("\nby model                         total  LOOP SILENCE SHORT".into());
    let mut models: BTreeMap<&str, Vec<&Row>> = BTreeMap::new();
    for row in rows {
        models.entry(&row.note.model).or_default().push(row);
    }
    let mut models: Vec<_> = models.into_iter().collect();
    models.sort_by_key(|(_, rows)| std::cmp::Reverse(rows.len()));
    for (model, rows) in models {
        lines.push(format!("{} {:5} {:5} {:7} {:5}", padded(model, 32), rows.len(), count(&rows, 0), count(&rows, 1), count(&rows, 2)));
    }
    lines.push("\nRead-only: no sidecar was changed.".into());
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    fn told(count: usize) -> String {
        (0..count).map(|number| format!("слово{number}")).collect::<Vec<_>>().join(" ")
    }

    fn sound(seconds: usize, loudness: f32) -> Value {
        json!({"seconds":seconds, "loudness":vec![loudness; seconds], "speech":[[0, seconds]]})
    }

    fn library() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        let write = |name: &str, meta: Value| {
            fs::write(store.recordings_dir().join(name), "").unwrap();
            let base = strip_derived_audio_suffix(&file_base(&store.recordings_dir().join(name))).to_string();
            fs::write(store.recordings_dir().join(format!("{base}.meta.json")), meta.to_string()).unwrap();
        };
        let run = |text: String| json!({"transcription":{"transcript":text, "model":"gemini-3-flash", "provider":"gemini"}});
        write("a.m4a", run("Я не помню. ".repeat(30)));
        write("b.m4a", run(told(60)));
        write("c.m4a", run(told(400)));
        let mut cut = run(told(300));
        cut["transcription"]["audioDurationSec"] = json!(100);
        cut["transcription"]["localTranscript"] = json!("раз два");
        write("d, e_micro.m4a", cut);
        write("f.m4a", json!({"suspectedNoSpeech":true, "transcription":{"transcript":told(10), "provider":"parakeet", "confidence":0.9,
                              "quality":{"p10Confidence":0.5, "lowConfidenceWordShare":0.3}}}));
        write("g.m4a", run("[[NO_SPEECH]]".into()));
        write("h.m4a", run("Transcription failed: 503".into()));
        write("i.m4a", json!({"transcription":"старая строка"}));
        write("j.m4a", json!({}));
        fs::write(store.recordings_dir().join("j.meta.json"), "{").unwrap();
        (dir, store)
    }

    fn asked(more: Value) -> Asked {
        let mut asked = json!({"which":{}, "sounds":null});
        asked.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        serde_json::from_value(asked).unwrap()
    }

    #[test]
    fn the_files_to_hear_are_the_originals_or_what_is_left() {
        let (_dir, store) = library();
        let names = |which: Value| {
            let files = files(&store, &serde_json::from_value(which).unwrap()).unwrap();
            files["files"].as_array().unwrap().iter().map(|file| file["file"].as_str().unwrap().to_string()).collect::<Vec<_>>()
        };
        assert_eq!(names(json!({})), ["a.m4a", "b.m4a", "c.m4a", "d, e_micro.m4a", "f.m4a"]);
        for copy in ["a_mini.m4a", "a_micro.m4a", "d, e_mini.m4a"] {
            fs::write(store.recordings_dir().join(copy), "").unwrap();
        }
        assert_eq!(names(json!({"limit":4})), ["a.m4a", "b.m4a", "c.m4a", "d, e_mini.m4a"]);
        assert_eq!(names(json!({"model":"PARA"})), ["f.m4a"]);
        assert!(names(json!({"limit":0})).is_empty());
    }

    #[test]
    fn a_report_says_what_is_wrong_with_which_note() {
        let (_dir, store) = library();
        let sounds = json!({"a.m4a":sound(20, 0.1), "b.m4a":sound(30, 0.001), "c.m4a":sound(240, 0.1), "d, e.m4a":sound(600, 0.1), "f.m4a":null});
        let answer = report(&store, &asked(json!({"sounds":sounds}))).unwrap();
        let expected = "\
🔎 audit-transcripts — READ-ONLY — dir DIR
   transcripts: 5

── LOOP (1) ──
  a.m4a  [gemini-3-flash]  dur=0.3min speech=0.3min  words=90  phrase repeated6=0.96 top=29×\"я не помню я не помню\"

── SILENCE (1) ──
  b.m4a  [gemini-3-flash]  dur=0.5min speech=0.5min  words=60  silent peak=-60dBFS median=-60dBFS audible=0s

── SHORT (1) ──
  d, e.m4a  [gemini-3-flash]  dur=10.0min speech=10.0min  words=300  sent_audio_shorter wpm=30 ratio=0.30 laterHalfSpeech=50%  sentAudio=100s  localWords=2  audio=micro

── CONFIDENCE (1) ──
  f.m4a  [parakeet]  words=10  low_word_confidence conf=0.90 p10=0.50 lowShare=0.30  suspectedNoSpeech=true  audio=unreadable

══════════ SUMMARY ══════════
scanned:   5
baseline:  100 words / speech-minute (median of 2)
unreadable audio: 1
unreadable sidecars: 1
LOOP 1  SILENCE 1  SHORT 1  any 4

by model                         total  LOOP SILENCE SHORT
gemini-3-flash                       4     1       1     1
parakeet                             1     0       0     0

Read-only: no sidecar was changed.";
        assert_eq!(answer["text"], expected.replace("DIR", &store.recordings_dir().display().to_string()));
        let table: Vec<&str> = answer["csv"].as_str().unwrap().lines().collect();
        assert_eq!(table.len(), 6);
        assert_eq!(table[1], "a.m4a,gemini-3-flash,original,0.33,0.33,90,0.965,29,,,,,,,,,,,false,LOOP");
        assert_eq!(table[2], "b.m4a,gemini-3-flash,original,0.50,0.50,60,0.000,1,-60.0,-60.0,0,silent,,,,,,,false,SILENCE");
        assert_eq!(table[4], "\"d, e.m4a\",gemini-3-flash,micro,10.00,10.00,300,0.000,1,-20.0,-20.0,600,,30,0.30,0.50,sent_audio_shorter,100.0,2,false,SHORT");
        assert_eq!(table[5], "f.m4a,parakeet,unreadable,,,10,0.000,0,,,,,,,,,,,true,CONFIDENCE");
    }

    #[test]
    fn limits_and_a_missing_sound_are_the_callers() {
        let (_dir, store) = library();
        let text = |more: Value| report(&store, &asked(more)).unwrap()["text"].as_str().unwrap().to_string();
        let without = text(json!({"which":{"model":"gemini"}}));
        assert!(without.contains("transcripts: 4 (model ~ gemini) — audio skipped\n\n── LOOP (1)") && without.contains("LOOP 1  SILENCE 0  SHORT 0  any 1"));
        assert!(text(json!({"limits":{"loop_share":0.97}})).contains("LOOP 0 "));
        let one = json!({"c.m4a":sound(240, 0.1)});
        assert!(text(json!({"sounds":one, "baseline":300})).contains("transcripts: 1\n") && text(json!({"sounds":one, "baseline":300})).contains("SHORT 0 "));
        let lower = json!({"sounds":one, "baseline":300, "limits":{"min_speech_minutes":4}});
        assert!(text(lower).contains("sparse wpm=100 ratio=0.33"));
    }
}
