//! Whether a transcript can be all that was said. A model may repeat one phrase over and
//! over, write text over silence, or leave out whole stretches of a long recording.
//!
//! This only reports; what to do about it is somebody else's decision. A check that had
//! nothing to go by says so: it did not pass.

use std::collections::HashMap;

use serde::Deserialize;
use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::evidence::Object;
use crate::letters::nfc;

/// As loud as a live recorder lets through (about −49 dBFS).
const AUDIBLE: f32 = 0.0035;
/// Below this peak nothing was said (−55 dBFS).
const SILENT_PEAK: f32 = 0.0018;
/// A peak this low is silence only together with the median below (−40 and about −70 dBFS).
const QUIET_PEAK: f32 = 0.01;
const NEAR_SILENT_MEDIAN: f32 = 0.0003;
/// Of the whole library, by the audit of 2026-10-24.
const USUAL_WORDS_A_MINUTE: f64 = 69.0;
const LOW_WORD: f32 = 0.6;
const WORDS_TO_JUDGE_BY: usize = 8;
const PHRASE: usize = 6;

/// A word with its place in the recording, from a model that gives one.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct TimedWord {
    pub(crate) start: f64,
    pub(crate) end: f64,
    pub(crate) confidence: Option<f32>,
}

/// What was heard, measured by whoever can decode the file.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Sound {
    seconds: f64,
    /// The loudness of each second.
    loudness: Vec<f32>,
    /// Where there was speech, in seconds.
    speech: Vec<(f64, f64)>,
}

impl Sound {
    fn speech_within(&self, start: f64, end: f64) -> f64 {
        self.speech.iter().map(|(from, to)| (end.min(*to) - start.max(*from)).max(0.0)).sum()
    }

    fn speech_seconds(&self) -> f64 {
        self.speech.iter().map(|(from, to)| (to - from).max(0.0)).sum()
    }
}

/// Lower case, with `ё` as `е`.
pub(crate) fn words(text: &str) -> Vec<String> {
    let text = nfc(&text.to_lowercase()).replace('ё', "е");
    let mut words = Vec::new();
    let mut word = String::new();
    for letter in text.graphemes(true) {
        if letter.chars().next().is_some_and(char::is_alphanumeric) {
            word.push_str(letter);
        } else if !word.is_empty() {
            words.push(std::mem::take(&mut word));
        }
    }
    if !word.is_empty() {
        words.push(word);
    }
    words
}

/// The share of phrases that were there before, and the most frequent one.
fn repeated(words: &[String]) -> (f64, Option<(String, usize)>) {
    if words.len() < 40 {
        return (0.0, None);
    }
    let mut counts: HashMap<&[String], usize> = HashMap::new();
    for phrase in words.windows(PHRASE) {
        *counts.entry(phrase).or_default() += 1;
    }
    let total = words.len() - PHRASE + 1;
    let share = 1.0 - counts.len() as f64 / total as f64;
    let top = counts.into_iter().max_by(|a, b| a.1.cmp(&b.1).then_with(|| b.0.concat().cmp(&a.0.concat())));
    (share, top.map(|(phrase, count)| (phrase.join(" "), count)))
}

/// What is kept of it beside the transcript. `sent` is how long the recording was that the
/// model got, `live` how many words were heard while recording.
pub(crate) fn report(
    text: &str, sound: Option<&Sound>, confidence: Option<f32>, timed: &[TimedWord], sent: Option<f64>,
    live: Option<usize>,
) -> Object {
    let count = words(text).len();
    let (share, top) = repeated(&words(text));
    let is_loop = share > 0.15;
    let mut issues: Vec<String> = Vec::new();
    let mut kept = Object::new();
    let mut checks = Object::from_iter(
        ["silence", "density", "confidence", "word_confidence", "coverage"].map(|name| (name.into(), json!("unavailable"))),
    );
    let mut check = |name: &str, state: &str| checks.insert(name.into(), json!(state));
    check("loop", "checked");
    if let Some((phrase, times)) = top.filter(|_| is_loop) {
        // A passage written twice has many phrases that come back a few times each.
        issues.push(format!("loop:{}", if times >= 10 { "phrase" } else { "passage" }));
        kept.insert("topRepeatedPhrase".into(), json!(phrase));
        kept.insert("topRepeatedCount".into(), json!(times));
    }
    let is_short_of_live = live.is_some_and(|live| live >= 50 && (count as f64) < 0.5 * live as f64);

    if let Some(sound) = sound {
        if is_loop {
            check("silence", "skipped_loop");
            check("density", "skipped_loop");
        } else {
            check("silence", "checked");
            let speech = sound.speech_seconds();
            let peak = sound.loudness.iter().copied().fold(0.0, f32::max);
            let mut sorted = sound.loudness.clone();
            sorted.sort_by(f32::total_cmp);
            let median = sorted.get(sorted.len() / 2).copied().unwrap_or_default();
            kept.insert("peakDBFS".into(), tenth(decibels(peak)));
            kept.insert("medianDBFS".into(), tenth(decibels(median)));
            kept.insert("audibleSeconds".into(), json!(sound.loudness.iter().filter(|second| **second >= AUDIBLE).count()));
            let silence = if count < 3 || sound.loudness.is_empty() {
                None
            } else if peak < SILENT_PEAK {
                Some("silent")
            } else if peak < QUIET_PEAK && median < NEAR_SILENT_MEDIAN {
                Some("near_silent")
            } else {
                // Nobody speaks more than five words a second.
                (count as f64 > 5.0 * speech + 10.0).then_some("more_words_than_speech")
            };
            if let Some(reason) = silence {
                check("density", "skipped_silence");
                issues.push(format!("silence:{reason}"));
            } else {
                check("density", "checked");
                let minutes = speech / 60.0;
                let rate = if minutes > 0.0 { count as f64 / minutes } else { 0.0 };
                let ratio = rate / USUAL_WORDS_A_MINUTE;
                if minutes > 0.0 {
                    kept.insert("speechSeconds".into(), tenth(minutes * 60.0));
                    kept.insert("wordsPerSpeechMinute".into(), tenth(rate));
                }
                // The length alone is not enough: some notes of 2025 say a minute and hold four.
                let is_cut = speech >= 60.0 && ratio < 0.7 && sent.is_some_and(|sent| sent > 0.0 && sent < 0.5 * speech);
                if is_cut {
                    issues.push("short:sent_audio_shorter".into());
                } else if is_short_of_live {
                    issues.push("short:fewer_than_local".into());
                } else if minutes >= 5.0 && ratio < 0.45 {
                    issues.push("short:sparse".into());
                }
            }
        }
        if !timed.is_empty() {
            check("coverage", "checked");
            let (unspoken, longest) = wordless(timed, sound);
            kept.insert("unspokenSpeechSeconds".into(), tenth(unspoken));
            kept.insert("maxUnspokenSpeechStretch".into(), tenth(longest));
            let speech = sound.speech_seconds();
            if longest >= 15.0 || (unspoken >= 10.0 && speech > 0.0 && unspoken / speech > 0.3) {
                issues.push("coverage:unspoken_speech".into());
            }
        }
    } else if !is_loop && is_short_of_live {
        check("density", "checked");
        issues.push("short:fewer_than_local".into());
    }

    if let Some(confidence) = confidence.filter(|value| value.is_finite()) {
        check("confidence", "checked");
        let mean = f64::from(confidence.clamp(0.0, 1.0));
        kept.insert("confidence".into(), thousandth(mean));
        let mut sure: Vec<f32> =
            timed.iter().filter_map(|word| word.confidence).filter(|value| value.is_finite()).map(|value| value.clamp(0.0, 1.0)).collect();
        sure.sort_by(f32::total_cmp);
        let is_enough = sure.len() >= WORDS_TO_JUDGE_BY;
        check("word_confidence", if is_enough { "checked" } else { "insufficient_data" });
        let mut is_low_in_words = false;
        if is_enough {
            let tenth_part = f64::from(sure[((sure.len() - 1) as f64 * 0.1).floor() as usize]);
            let low = sure.iter().filter(|value| **value < LOW_WORD).count() as f64 / sure.len() as f64;
            kept.insert("p10Confidence".into(), thousandth(tenth_part));
            kept.insert("lowConfidenceWordShare".into(), thousandth(low));
            is_low_in_words = tenth_part < 0.55 && low > 0.25;
        }
        if mean < 0.75 {
            issues.push("confidence:low_confidence".into());
        } else if is_low_in_words {
            issues.push("confidence:low_word_confidence".into());
        }
    }

    let is_whole = checks.values().all(|state| state == "checked");
    let status = if !issues.is_empty() { "suspect" } else if is_whole { "ok" } else { "unknown" };
    kept.insert("schema".into(), json!(2));
    kept.insert("detectorVersion".into(), json!("2026-10-27.1"));
    kept.insert("status".into(), json!(status));
    kept.insert("checks".into(), Value::Object(checks));
    kept.insert("wordCount".into(), json!(count));
    kept.insert("repeated6GramShare".into(), thousandth(share));
    kept.insert("issues".into(), json!(issues));
    kept
}

/// Seconds of speech in the longer stretches without a word, and in the longest one.
fn wordless(timed: &[TimedWord], sound: &Sound) -> (f64, f64) {
    let mut timed: Vec<&TimedWord> = timed.iter().filter(|word| word.end > word.start && word.end > 0.0).collect();
    timed.sort_by(|a, b| a.start.total_cmp(&b.start));
    let mut gaps = Vec::new();
    let mut heard = 0.0;
    for word in timed {
        let start = word.start.min(sound.seconds).max(0.0);
        if start > heard {
            gaps.push(sound.speech_within(heard, start));
        }
        heard = word.end.min(sound.seconds).max(heard);
    }
    if sound.seconds > heard {
        gaps.push(sound.speech_within(heard, sound.seconds));
    }
    (gaps.iter().filter(|gap| **gap >= 10.0).sum(), gaps.into_iter().fold(0.0, f64::max))
}

fn decibels(loudness: f32) -> f64 {
    if loudness > 0.0 { 20.0 * f64::from(loudness).log10() } else { -160.0 }
}

fn tenth(value: f64) -> Value {
    json!((value * 10.0).round() / 10.0)
}

fn thousandth(value: f64) -> Value {
    json!((value * 1000.0).round() / 1000.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sound(seconds: usize, loudness: f32) -> Sound {
        Sound { seconds: seconds as f64, loudness: vec![loudness; seconds], speech: vec![(0.0, seconds as f64)] }
    }

    fn issues(text: &str, sound: Option<&Sound>, timed: &[TimedWord]) -> (Value, Value) {
        let report = report(text, sound, None, timed, None, None);
        (report["status"].clone(), report["issues"].clone())
    }

    #[test]
    fn a_phrase_over_and_over_is_a_loop_and_a_passage_twice_is_not_one() {
        let told: String = (0..45).map(|number| format!("слово{number} ")).collect();
        assert_eq!(issues(&told, None, &[]).0, "unknown");
        assert_eq!(issues(&format!("{told}{told}"), None, &[]).1, json!(["loop:passage"]));
        let report = report(&"Я не помню. ".repeat(30), None, None, &[], None, None);
        assert_eq!((&report["issues"], &report["topRepeatedCount"]), (&json!(["loop:phrase"]), &json!(29)));
        assert_eq!(report["topRepeatedPhrase"], "я не помню я не помню");
    }

    #[test]
    fn text_over_silence_and_speech_without_text_are_seen() {
        let told: String = (0..60).map(|number| format!("слово{number} ")).collect();
        assert_eq!(issues(&told, Some(&sound(30, 0.001)), &[]).1, json!(["silence:silent"]));
        assert_eq!(issues(&told, Some(&sound(5, 0.1)), &[]).1, json!(["silence:more_words_than_speech"]));
        assert_eq!(issues(&told, Some(&sound(600, 0.1)), &[]).1, json!(["short:sparse"]));
        let timed = [TimedWord { start: 0.0, end: 40.0, confidence: None }];
        assert_eq!(issues(&told, Some(&sound(60, 0.1)), &timed).1, json!(["coverage:unspoken_speech"]));
    }
}
