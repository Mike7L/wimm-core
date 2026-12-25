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
pub(crate) const WORDS_TO_JUDGE_BY: usize = 8;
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

/// From where on a text is called a loop, or too short for what was said.
#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Limits {
    /// The share of phrases that were there before.
    pub(crate) loop_share: f64,
    /// The part of the usual words a minute of speech.
    pub(crate) short_ratio: f64,
    /// Short notes differ too much from each other to be judged by it.
    pub(crate) min_speech_minutes: f64,
}

impl Default for Limits {
    fn default() -> Limits {
        Limits { loop_share: 0.15, short_ratio: 0.45, min_speech_minutes: 5.0 }
    }
}

impl Sound {
    /// Of the whole recording, the pauses too.
    pub(crate) fn minutes(&self) -> f64 {
        self.seconds / 60.0
    }

    pub(crate) fn speech_minutes(&self) -> f64 {
        self.speech_seconds() / 60.0
    }

    /// How much of the speech is in the second half: what a text without its end leaves out.
    pub(crate) fn later_share(&self) -> f64 {
        let speech = self.speech_seconds();
        if speech > 0.0 { self.speech_within(self.seconds / 2.0, self.seconds) / speech } else { 0.0 }
    }

    fn peak(&self) -> f32 {
        self.loudness.iter().copied().fold(0.0, f32::max)
    }

    fn median(&self) -> f32 {
        let mut sorted = self.loudness.clone();
        sorted.sort_by(f32::total_cmp);
        sorted.get(sorted.len() / 2).copied().unwrap_or_default()
    }

    pub(crate) fn peak_decibels(&self) -> f64 {
        decibels(self.peak())
    }

    pub(crate) fn median_decibels(&self) -> f64 {
        decibels(self.median())
    }

    pub(crate) fn audible_seconds(&self) -> usize {
        self.loudness.iter().filter(|second| **second >= AUDIBLE).count()
    }

    /// Why `count` words cannot have been heard here.
    pub(crate) fn silence(&self, count: usize) -> Option<&'static str> {
        if count < 3 || self.loudness.is_empty() {
            None
        } else if self.peak() < SILENT_PEAK {
            Some("silent")
        } else if self.peak() < QUIET_PEAK && self.median() < NEAR_SILENT_MEDIAN {
            Some("near_silent")
        } else {
            // Nobody speaks more than five words a second.
            (count as f64 > 5.0 * self.speech_seconds() + 10.0).then_some("more_words_than_speech")
        }
    }

    pub(crate) fn words_a_minute(&self, count: usize) -> f64 {
        let minutes = self.speech_minutes();
        if minutes > 0.0 { count as f64 / minutes } else { 0.0 }
    }

    /// Why `count` words are too few. `usual` is how many a minute of speech holds, 0 if nobody knows.
    pub(crate) fn short(&self, count: usize, usual: f64, sent: Option<f64>, live: Option<usize>, limits: &Limits) -> Option<&'static str> {
        let speech = self.speech_seconds();
        let is_below = |part: f64| usual > 0.0 && self.words_a_minute(count) / usual < part;
        // The length alone is not enough: some notes of 2025 say a minute and hold four.
        if speech >= 60.0 && is_below(0.7) && sent.is_some_and(|sent| sent > 0.0 && sent < 0.5 * speech) {
            Some("sent_audio_shorter")
        } else if is_short_of_live(count, live) {
            Some("fewer_than_local")
        } else {
            (self.speech_minutes() >= limits.min_speech_minutes && is_below(limits.short_ratio)).then_some("sparse")
        }
    }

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

fn is_short_of_live(count: usize, live: Option<usize>) -> bool {
    live.is_some_and(|live| live >= 50 && (count as f64) < 0.5 * live as f64)
}

/// What a loop is: one phrase over and over, or a passage written twice, whose many phrases come back a few times each.
pub(crate) fn loop_kind(times: usize) -> &'static str {
    if times >= 10 { "phrase" } else { "passage" }
}

/// Why the model was not sure enough: of the whole text, or by the tenth part of its words that it was least sure
/// of (`tenth_part`) and the share of the unsure ones.
pub(crate) fn unsure(mean: f64, words: Option<(f64, f64)>) -> Option<&'static str> {
    if mean < 0.75 {
        return Some("low_confidence");
    }
    words.is_some_and(|(tenth_part, low)| tenth_part < 0.55 && low > 0.25).then_some("low_word_confidence")
}

/// The share of phrases that were there before, and the most frequent one.
pub(crate) fn repeated(words: &[String]) -> (f64, Option<(String, usize)>) {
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
    let limits = Limits::default();
    let is_loop = share > limits.loop_share;
    let mut issues: Vec<String> = Vec::new();
    let mut kept = Object::new();
    let mut checks = Object::from_iter(
        ["silence", "density", "confidence", "word_confidence", "coverage"].map(|name| (name.into(), json!("unavailable"))),
    );
    let mut check = |name: &str, state: &str| checks.insert(name.into(), json!(state));
    check("loop", "checked");
    if let Some((phrase, times)) = top.filter(|_| is_loop) {
        issues.push(format!("loop:{}", loop_kind(times)));
        kept.insert("topRepeatedPhrase".into(), json!(phrase));
        kept.insert("topRepeatedCount".into(), json!(times));
    }

    if let Some(sound) = sound {
        if is_loop {
            check("silence", "skipped_loop");
            check("density", "skipped_loop");
        } else {
            check("silence", "checked");
            kept.insert("peakDBFS".into(), tenth(sound.peak_decibels()));
            kept.insert("medianDBFS".into(), tenth(sound.median_decibels()));
            kept.insert("audibleSeconds".into(), json!(sound.audible_seconds()));
            if let Some(reason) = sound.silence(count) {
                check("density", "skipped_silence");
                issues.push(format!("silence:{reason}"));
            } else {
                check("density", "checked");
                let minutes = sound.speech_minutes();
                if minutes > 0.0 {
                    kept.insert("speechSeconds".into(), tenth(minutes * 60.0));
                    kept.insert("wordsPerSpeechMinute".into(), tenth(sound.words_a_minute(count)));
                }
                if let Some(reason) = sound.short(count, USUAL_WORDS_A_MINUTE, sent, live, &limits) {
                    issues.push(format!("short:{reason}"));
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
    } else if !is_loop && is_short_of_live(count, live) {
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
        let mut in_words = None;
        if is_enough {
            let tenth_part = f64::from(sure[((sure.len() - 1) as f64 * 0.1).floor() as usize]);
            let low = sure.iter().filter(|value| **value < LOW_WORD).count() as f64 / sure.len() as f64;
            kept.insert("p10Confidence".into(), thousandth(tenth_part));
            kept.insert("lowConfidenceWordShare".into(), thousandth(low));
            in_words = Some((tenth_part, low));
        }
        if let Some(reason) = unsure(mean, in_words) {
            issues.push(format!("confidence:{reason}"));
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

    #[test]
    fn each_limit_from_both_sides() {
        let limits = Limits::default();
        let quiet = |peak: f32, rest: f32| {
            let mut sound = sound(60, rest);
            sound.loudness[0] = peak;
            sound.silence(3)
        };
        assert_eq!([quiet(0.0017, 0.0), quiet(0.0018, 0.0002), quiet(0.0099, 0.0003), quiet(0.01, 0.0)], [Some("silent"), Some("near_silent"), None, None]);
        assert_eq!((sound(60, 0.0).silence(2), sound(10, 0.1).silence(60), sound(10, 0.1).silence(61)), (None, None, Some("more_words_than_speech")));
        let short = |seconds: usize, count: usize, sent: Option<f64>, live: Option<usize>| sound(seconds, 0.1).short(count, 100.0, sent, live, &limits);
        assert_eq!((short(300, 224, None, None), short(300, 225, None, None), short(299, 1, None, None)), (Some("sparse"), None, None));
        assert_eq!((short(60, 69, Some(29.9), None), short(60, 70, Some(29.9), None), short(60, 69, Some(30.0), None)), (Some("sent_audio_shorter"), None, None));
        assert_eq!((short(59, 60, Some(1.0), None), short(60, 60, Some(0.0), None)), (None, None));
        assert_eq!((short(60, 24, None, Some(50)), short(60, 25, None, Some(50)), short(60, 10, None, Some(49))), (Some("fewer_than_local"), None, None));
        assert_eq!(sound(600, 0.1).short(1, 0.0, Some(1.0), None, &limits), None, "nothing to compare with");
        assert_eq!((unsure(0.7499, None), unsure(0.75, None)), (Some("low_confidence"), None));
        assert_eq!((unsure(0.9, Some((0.54, 0.26))), unsure(0.9, Some((0.55, 0.26))), unsure(0.9, Some((0.54, 0.25)))), (Some("low_word_confidence"), None, None));
        assert_eq!((loop_kind(9), loop_kind(10)), ("passage", "phrase"));
    }
}
